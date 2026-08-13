defmodule ReactiveProxy.Proxy.Streaming.Bridge.H2ToH1Translator do
  @moduledoc """
  Translate one bridged exchange from an inbound HTTP/2 stream to an
  outbound HTTP/1.1 request and back. Preserves parsed-view fidelity,
  body bytes verbatim, trailers, and (subject to follow-up) end-to-end
  backpressure.

  ## Process model

  Each translator runs in its own process. The process checks out an
  `H1Connection` worker via `H1ConnectionPool.transaction/3` and holds
  the checkout open until the exchange completes. The owner (the
  H2HolderCodec) drives the translator by sending messages:

    * `{:feed_body, bytes, end_stream?}` — forward an inbound H2 DATA
      chunk to the outbound H1 request body. When `end_stream?` is
      true, the request body finishes (with or without trailers per
      Step 2).
    * `{:feed_trailers, h2_trailers}` — forward H2 trailing HEADERS as
      H1 chunked trailers (only when `length_signaling == :chunked`).
    * `:abort` — caller-side abort (e.g. inbound RST_STREAM).

  The translator answers the owner with response events:

    * `{:translator, ref, {:interim_response, decoded_h2_headers}}` — an
      informational 1xx response (e.g. a synthesized `100 Continue` for an
      `Expect: 100-continue` client). Forwarded as a bare HEADERS frame; the
      stream stays open for the final response.
    * `{:translator, ref, {:response_headers, decoded_h2_headers, end_stream?}}`
    * `{:translator, ref, {:response_data, bytes, end_stream?}}`
    * `{:translator, ref, {:response_trailers, decoded_h2_trailers}}`
    * `{:translator, ref, {:exchange_done, status, summary}}`
    * `{:translator, ref, {:exchange_failed, reason}}`

  The `ref` correlates response events back to the inbound stream the
  owner is multiplexing.

  Upstream-death signalling differs between the two bridge translators:
  this one is `spawn_link`ed to its `H1ConnectionPool` checkout, so a dead
  pool surfaces as a process exit / `:noproc` retry in `run_transaction`.
  The symmetric `H1ToH2Translator` instead receives holder-level
  `{:h2_holder, _, {:closed | :goaway, …}}` broadcasts and handles them in
  its `loop/1` — see that module for the message-handling contract on the
  H2-outbound side.

  See `specs/024-streaming-bridging/contracts/h2-to-h1-translator.md`.
  """

  require Logger

  alias ReactiveProxy.Proxy.StreamBudget
  alias ReactiveProxy.Proxy.Streaming.Bridge.{HeaderTranslator, TrailerTranslator}
  alias ReactiveProxy.Proxy.Streaming.{H1Connection, H1ConnectionPool}
  alias ReactiveProxy.SSL.ClientIdentityStore

  ## ── public API ─────────────────────────────────────────────────────────

  @typedoc "Handle returned by `start/4` — identifies the translator process."
  @type handle :: %{pid: pid(), ref: reference()}

  @doc """
  Start a translator for one H2→H1 bridged exchange.

  Arguments:

    * `owner_pid` — the H2HolderCodec process. Receives response events
      tagged with the returned `ref`.
    * `decoded_request_headers` — the inbound H2 decoded header list
      (pseudo-headers + regular headers).
    * `target` — `{host, port, scheme}` for the outbound H1 connection.
    * `opts` — keyword:
        * `:tenant_id`
        * `:request_end_stream?` (default false) — whether the inbound
          HEADERS frame carried END_STREAM (i.e. zero-body request)
        * `:recv_timeout_ms` (default 30_000) — H1 response head/body
          timeout
  """
  @spec start(
          pid(),
          [{String.t(), String.t()}],
          {binary(), pos_integer(), :http | :https},
          keyword()
        ) :: {:ok, handle()} | {:error, term()}
  def start(owner_pid, decoded_request_headers, {host, port, scheme}, opts) do
    ref = make_ref()

    # Feature 028: resolve the upstream client identity ONCE here and pin
    # it into `opts` — both this acquire and the child's `:noproc`
    # re-acquire must use the SAME fingerprint (re-selecting in the child
    # could land on a different pool key mid-request). Poisoned ⇒ fail
    # closed, same doctrine as H1PoolForwarder.select_client_identity/3.
    with {:ok, opts} <- pin_client_identity(opts, host, scheme) do
      do_start(owner_pid, ref, decoded_request_headers, {host, port, scheme}, opts)
    end
  end

  defp pin_client_identity(opts, _host, :http), do: {:ok, opts}

  defp pin_client_identity(opts, host, :https) do
    case ClientIdentityStore.select(Keyword.get(opts, :tenant_id), host) do
      :none ->
        {:ok, opts}

      {:ok, identity} ->
        {:ok, Keyword.put(opts, :client_identity_fp, identity.fingerprint_sha256)}

      {:error, :poisoned} ->
        Logger.error(
          "[H2ToH1Translator] refusing dial to #{host}: selected client " <>
            "certificate is poisoned (stored key unrecoverable) — fail closed"
        )

        {:error, {:client_identity_unavailable, :poisoned}}
    end
  end

  defp do_start(owner_pid, ref, decoded_request_headers, {host, port, scheme}, opts) do
    acquire_opts = acquire_opts_from(opts)

    case H1ConnectionPool.acquire(Keyword.get(opts, :tenant_id), host, port, scheme, acquire_opts) do
      {:ok, pool_pid} ->
        # Return the handle as soon as the translator process exists. We do NOT
        # wait for a `:ready` round-trip from the child: `spawn_link` already
        # yields a live pid synchronously, the child does all upstream work
        # AFTER spawn, and any `feed_body`/`abort` the owner sends in the
        # meantime simply queues in the child's mailbox. The previous
        # `receive … after 1_000` handshake blocked the H2HolderCodec's single
        # event loop for up to 1s under scheduler starvation — head-of-line
        # blocking every other multiplexed stream — while guarding nothing the
        # spawn doesn't already guarantee.
        # Carry host/port so the child can re-acquire (respawn) the pool if it
        # was torn down between this acquire and the child's checkout.
        child_opts = Keyword.merge(opts, host: host, port: port)

        pid =
          spawn_link(fn ->
            run(owner_pid, ref, pool_pid, decoded_request_headers, scheme, child_opts)
          end)

        {:ok, %{pid: pid, ref: ref}}

      {:error, reason} = err ->
        Logger.warning(
          "[H2ToH1Translator] H1ConnectionPool.acquire failed " <>
            "(#{host}:#{port} #{scheme}): #{inspect(reason)}"
        )

        err
    end
  end

  @doc "Forward an inbound H2 DATA chunk to the outbound H1 body."
  @spec feed_body(handle(), binary(), boolean()) :: :ok
  def feed_body(%{pid: pid}, bytes, end_stream?) do
    send(pid, {:feed_body, bytes, end_stream?})
    :ok
  end

  @doc "Forward H2 trailing HEADERS as H1 chunked trailers."
  @spec feed_trailers(handle(), [{String.t(), String.t()}]) :: :ok
  def feed_trailers(%{pid: pid}, h2_trailers) do
    send(pid, {:feed_trailers, h2_trailers})
    :ok
  end

  @doc "Abort the exchange (e.g. inbound RST_STREAM)."
  @spec abort(handle()) :: :ok
  def abort(%{pid: pid}) do
    send(pid, :abort)
    :ok
  end

  ## ── translator loop ────────────────────────────────────────────────────

  # Run the exchange transaction. The pool can be stopped (e.g. a tenant
  # settings save calls `stop_tenant/1`) mid-flight, surfacing as `:noproc`.
  # That can mean checkout exited BEFORE invoking `fun` (no effect, safe to
  # retry) or the pool died AFTER `fun` began sending to the upstream (a retry
  # would re-send). The two are indistinguishable, so we retry only for
  # idempotent methods; non-idempotent requests fail the exchange instead.
  defp run_transaction(pool_pid, scheme, opts, idempotent?, fun) do
    tenant_id = Keyword.get(opts, :tenant_id)

    # Honor the tenant's `http1_pool_timeout_ms` for the bridge pool checkout,
    # mirroring `H1PoolForwarder.tenant_pool_checkout_timeout_ms/1`. Without it
    # the bridge always used `H1ConnectionPool`'s hardcoded 5s default, ignoring
    # a tenant that tuned the checkout wait (the H1→H1 path already threads it).
    checkout_timeout = checkout_timeout_from(opts)

    case H1ConnectionPool.transaction(pool_pid, fun, checkout_timeout) do
      {:error, :pool_full} = err ->
        # Checkout timed out — the H1 pool is fully saturated. Use the GENTLE
        # lever (`report_outbound_pressure` → −20%), NOT the aggressive halving:
        # TLS-outbound checkouts are slow (handshake), so on the HTTPS bridge
        # they hit this timeout far more than cleartext; halving the budget on
        # every one collapses it and turns a slow pool into mass REFUSED_STREAM.
        # The gentle, debounced decrease still throttles the H2 client without the
        # cliff. Without this the bridge has NO adaptive feedback (unlike the
        # H2→H2 holder path), so the budget only ever grows and the pool stays
        # oversubscribed. (The `:pool_full` error is itself mapped to
        # REFUSED_STREAM downstream so an RFC-compliant client retries.)
        StreamBudget.report_outbound_pressure(tenant_id)
        err

      {:error, {:tls_connect_failed, :connect_gate_timeout}} = err ->
        # A TLS connect-gate shed is pool pressure one layer deeper — the
        # node is at its outbound-handshake concurrency bound — so it gets
        # the same gentle, debounced budget feedback as `:pool_full` (the
        # debounce makes any double-report from a same-window pool_full
        # harmless).
        StreamBudget.report_outbound_pressure(tenant_id)
        err

      {:error, :noproc} when idempotent? ->
        # `:noproc` can mean the pool was stopped (e.g. tenant settings save →
        # stop_tenant/1) BEFORE checkout invoked `fun` (safe to retry) OR AFTER
        # `fun` started sending to the upstream (a retry would re-send). The two
        # are indistinguishable, so we only retry for idempotent methods, where
        # a duplicate send is by definition harmless.
        Logger.warning("[H2ToH1Translator] pool gone before checkout; re-acquiring once")

        case H1ConnectionPool.acquire(
               Keyword.get(opts, :tenant_id),
               Keyword.fetch!(opts, :host),
               Keyword.fetch!(opts, :port),
               scheme,
               acquire_opts_from(opts)
             ) do
          {:ok, fresh_pool} -> H1ConnectionPool.transaction(fresh_pool, fun, checkout_timeout)
          {:error, _} = err -> err
        end

      {:error, :noproc} ->
        # Non-idempotent request (POST/PATCH/…): the exchange may have already
        # hit the upstream, so retrying risks a duplicate side-effect. Fail the
        # exchange instead — the H2 client decides whether to retry.
        Logger.warning(
          "[H2ToH1Translator] pool gone for non-idempotent request; not retrying " <>
            "(exchange state unknown)"
        )

        {:error, {:noproc, :exchange_state_unknown}}

      other ->
        other
    end
  end

  # NOTE: no proactive pool-pressure feedback here — only the `:pool_full`
  # checkout timeout above reports to StreamBudget. Two earlier proactive
  # triggers were tried and removed (2026-07-07/08): pool utilization ≥80%
  # (fires continuously at healthy saturation) and checkout wait ≥ half the
  # timeout (fires on transient cold-start TLS ramps). Both decayed the budget
  # under load it could serve fine, and under sustained demand the budget can
  # never recover (additive increase requires utilization < 80%), so queueing
  # latency degenerated into mass REFUSED_STREAM. The budget is the proxy's
  # self-protection cap; the pool's own checkout queue + timeout is the
  # upstream concurrency governor, and `:pool_full` is the real wall.

  # Single source of truth for the `H1ConnectionPool.acquire` options so the
  # initial checkout (`start/4`) and the `:noproc` re-acquire stay in lockstep
  # as new acquire options are added.
  # Per-tenant H1 pool checkout timeout (`http1_pool_timeout_ms`); 5s default —
  # matches `H1ConnectionPool`'s `@default_checkout_timeout_ms` and the H1→H1
  # `H1PoolForwarder.tenant_pool_checkout_timeout_ms/1`. Read from the same
  # `SettingsCache` map `acquire_opts_from/1` uses for the pool size.
  defp checkout_timeout_from(opts) do
    case ReactiveProxy.SettingsCache.get_settings(Keyword.get(opts, :tenant_id)) do
      %{http1_pool_timeout_ms: ms} when is_integer(ms) and ms > 0 -> ms
      _ -> 5_000
    end
  end

  defp acquire_opts_from(opts) do
    # Mirror H1PoolForwarder.pool_acquire_opts/1 so the H2->H1 bridge pool honors
    # the tenant's streaming_h1_pool_size instead of always spawning at the
    # H1ConnectionPool default size (4).
    size_opts =
      case ReactiveProxy.SettingsCache.get_settings(Keyword.get(opts, :tenant_id)) do
        %{streaming_h1_pool_size: size} when is_integer(size) and size > 0 -> [size: size]
        _ -> []
      end

    base =
      case Keyword.get(opts, :connect_timeout_ms) do
        nil -> size_opts
        ms -> [{:connect_timeout_ms, ms} | size_opts]
      end

    # Feature 026: propagate the reverse-trusted flag so the bridge's H1 pool is
    # key-isolated and skips SSRF for the site's fixed upstream, same as direct
    # H1 (H1PoolForwarder.pool_acquire_opts/1).
    base =
      case Keyword.get(opts, :reverse_trusted?) do
        nil -> base
        rt -> [{:reverse_trusted?, rt} | base]
      end

    # Feature 028: the identity fingerprint pinned by `pin_client_identity/3`
    # rides `opts` into the child (via child_opts) so the `:noproc`
    # re-acquire lands on the SAME identity-keyed pool.
    case Keyword.get(opts, :client_identity_fp) do
      nil -> base
      fp -> [{:client_identity_fp, fp} | base]
    end
  end

  # RFC 7231 §4.2.2: GET/HEAD/PUT/DELETE/OPTIONS/TRACE are idempotent and safe to
  # re-send. POST/PATCH/CONNECT — and an unknown/missing method — are treated as
  # non-idempotent (fail-safe: don't retry on `:noproc`).
  @idempotent_methods ~w(GET HEAD PUT DELETE OPTIONS TRACE)

  defp idempotent_request?(decoded_request_headers) do
    method =
      Enum.find_value(decoded_request_headers, fn
        {":method", v} -> v
        _ -> nil
      end)

    is_binary(method) and String.upcase(method) in @idempotent_methods
  end

  defp run(owner_pid, ref, pool_pid, decoded_request_headers, scheme, opts) do
    end_stream? = Keyword.get(opts, :request_end_stream?, false)
    recv_timeout = Keyword.get(opts, :recv_timeout_ms, 30_000)

    # `{ref, :ready}` was sent to the caller before we got here, so the owner
    # already holds the handle. If the transaction/exchange crashes we MUST
    # still notify the owner — otherwise it would send feed_body/abort to a
    # dead pid (silently dropped) and the inbound H2 stream would stall until
    # timeout. try/rescue converts a crash into an `:exchange_failed` so the
    # owner can RST the stream promptly.
    #
    # Validate the inbound H2 request target BEFORE checking out a pool worker.
    # RFC 7540 §8.1.2.3 requires `:method`/`:path`; a missing one, a non-token
    # method, CR/LF in the path, or CR/LF/NUL in `:authority` or any regular
    # field name/value is a malformed (or adversarial — header / request-line
    # injection that would poison the shared pooled H1 connection) request.
    # Reject it as `:exchange_failed` so the owner RSTs the inbound stream
    # instead of forging a plausible request to the H1 upstream.
    # The validate + transaction are BOTH inside the try: this process is
    # `spawn_link`'d from H2HolderCodec, so an uncaught raise here (e.g. a
    # `FunctionClauseError` from `validate_request_pseudo/1` on an unexpected
    # header shape) would land as a linked exit on the codec and tear down the
    # whole multiplexed H2 connection. Converting it to `:exchange_failed`
    # confines the failure to this one stream.
    result =
      try do
        case HeaderTranslator.validate_request_pseudo(decoded_request_headers) do
          :ok ->
            run_transaction(
              pool_pid,
              scheme,
              opts,
              idempotent_request?(decoded_request_headers),
              fn
                conn ->
                  exchange(
                    owner_pid,
                    ref,
                    conn,
                    decoded_request_headers,
                    scheme,
                    end_stream?,
                    recv_timeout
                  )
              end
            )

          {:error, reason} ->
            {:error, {:malformed_request, reason}}
        end
      rescue
        e -> {:error, {:translator_crash, Exception.message(e)}}
      catch
        kind, reason -> {:error, {:translator_crash, {kind, reason}}}
      end

    case result do
      {:ok, summary} ->
        send(owner_pid, {:translator, ref, {:exchange_done, summary.status, summary}})

      {:error, reason} ->
        Logger.error(
          "[H2ToH1Translator] exchange failed (ref #{inspect(ref)}): #{inspect(reason)}"
        )

        send(owner_pid, {:translator, ref, {:exchange_failed, reason}})
    end
  end

  # The exchange function runs inside the H1ConnectionPool transaction with
  # an H1Connection struct. Returns one of the fun_result shapes:
  #   {:ok, summary, updated_conn} → worker returns to pool
  #   {:close, summary}            → worker dropped from pool (drain failed
  #                                   or close-delimited response)
  #   {:error, reason}             → worker dropped, error surfaced
  defp exchange(owner_pid, ref, conn, decoded_request_headers, _scheme, end_stream?, recv_timeout) do
    {{method, path, _ver}, h1_headers} =
      HeaderTranslator.h2_to_h1(decoded_request_headers, authority_fallback(conn))

    # RFC 7231 §5.1.1: an inbound `Expect: 100-continue` client MAY withhold the
    # request body until it sees a `100`. On the bridge the request body is sent
    # to the H1 upstream BEFORE we read the response, so a withholding client
    # would deadlock `step_send_request_body` (no DATA → no `:feed_body`) while
    # it waits for a `100` we never forward. We act as the proxy that answers
    # `100` on the upstream's behalf: strip `Expect` from the H1 head (so the
    # upstream doesn't also stall waiting to emit its own `100`) and synthesize a
    # `100` back to the H2 client once the head is on the wire.
    {expects_continue?, h1_headers} = take_expect_continue(h1_headers)
    {framing, h1_headers} = decide_request_framing(method, h1_headers, end_stream?)
    declared_cl = declared_content_length(framing, h1_headers)
    request_line = "#{method} #{path} HTTP/1.1\r\n"
    raw_headers = serialize_headers([{"connection", "keep-alive"} | h1_headers]) <> "\r\n"

    with {:ok, conn} <- step_send_head(conn, request_line, raw_headers),
         :ok <- maybe_send_interim_continue(owner_pid, ref, expects_continue?, end_stream?),
         {:ok, conn} <-
           step_send_request_body(
             owner_pid,
             ref,
             conn,
             end_stream?,
             framing,
             declared_cl,
             recv_timeout
           ),
         {:ok, status, h1_response_headers, conn} <-
           step_recv_response_head(owner_pid, ref, conn, recv_timeout),
         conn = force_no_body_for_method(conn, method),
         no_body? = response_has_no_body?(status, conn),
         :ok <- send_response_headers(owner_pid, ref, status, h1_response_headers, conn),
         {:ok, total_resp_bytes, conn} <-
           maybe_recv_response_body(owner_pid, ref, conn, status, recv_timeout, no_body?),
         {:ok, summary, conn_result} <-
           step_finalize(owner_pid, ref, conn, status, total_resp_bytes) do
      # Return the exact `fun_result` shapes `H1ConnectionPool.transaction/3`
      # expects: `{:ok, summary, conn}` to keep the worker, or the 2-tuple
      # `{:close, summary}` to drop it (close-delimited / HTTP/1.0 responses).
      # Returning a 3-tuple `{:close, summary, conn}` here fell through to the
      # pool's `unexpected_fun_result` clause → `:exchange_failed` → the H2
      # client never saw the (perfectly valid) close-delimited response.
      case conn_result do
        :ok -> {:ok, summary, conn}
        :close -> {:close, summary}
      end
    else
      # NOTE: do NOT notify the owner here. `transaction/3` propagates this
      # `{:error, reason}` back to `run/6`, which is the single point that
      # sends `{:exchange_failed, reason}`. Sending here too produced a
      # duplicate failure notification (double RST_STREAM / stale stream-map
      # cleanup) for every error path.
      {:error, reason, _conn} ->
        {:error, reason}

      {:error, reason} ->
        {:error, reason}

      # An aborted request body (inbound H2 stream reset mid-upload) is a
      # failure, not a completed exchange. Returning `{:error, :aborted}` makes
      # `transaction/3` drop the (dirty) worker and propagate the error to
      # `run/6`, which sends `:exchange_failed` so the codec runs failure
      # cleanup (StreamBudget release, `failure?` recording row). Previously
      # this returned `{:close, %{status: 0}}`, which `transaction/3` wrapped as
      # `{:ok, _}` → the codec recorded a bogus status-0 "success".
      :aborted ->
        {:error, :aborted}
    end
  end

  # Split a leading `Expect: 100-continue` out of the H1 request headers.
  # Returns `{client_expects_continue?, headers_without_expect}`. Only touches
  # the headers when 100-continue is actually present (any other/unknown
  # expectation is left intact so the H1 upstream can 417 it per RFC 7231).
  defp take_expect_continue(h1_headers) do
    expects? =
      Enum.any?(h1_headers, fn {k, v} ->
        String.downcase(k) == "expect" and
          v |> String.downcase() |> String.contains?("100-continue")
      end)

    if expects? do
      # Strip only the Expect field(s) carrying 100-continue — leave any other
      # expectation intact so the H1 upstream can 417 it (matches the comment
      # above; the previous key-only reject dropped unrelated Expect values too).
      {true,
       Enum.reject(h1_headers, fn {k, v} ->
         String.downcase(k) == "expect" and
           v |> String.downcase() |> String.contains?("100-continue")
       end)}
    else
      {false, h1_headers}
    end
  end

  # Synthesize the interim `100 Continue` back to the H2 client so a withholding
  # `Expect: 100-continue` client releases its request body. Only when a body is
  # actually coming (`end_stream?` false) — a bodyless request can't deadlock.
  # The codec forwards this as an informational 1xx HEADERS frame and keeps the
  # stream open for the real response.
  defp maybe_send_interim_continue(owner_pid, ref, true, false) do
    send(owner_pid, {:translator, ref, {:interim_response, [{":status", "100"}]}})
    :ok
  end

  defp maybe_send_interim_continue(_owner_pid, _ref, _expects_continue?, _end_stream?), do: :ok

  defp step_send_head(conn, request_line, raw_headers) do
    case H1Connection.send_request_head(conn, request_line, raw_headers) do
      {:ok, conn} -> {:ok, conn}
      {:error, reason, conn} -> {:error, reason, conn}
    end
  end

  # Drain inbound H2 DATA frames forwarded by the codec via `:feed_body`
  # messages. Each chunk is sent to the H1 worker via `send_body_chunk/2`
  # (or eof when end_stream? is set). Returns when the request body is
  # done (or aborted).
  defp step_send_request_body(_owner_pid, _ref, conn, true, _framing, _declared_cl, _recv_timeout) do
    # Inbound HEADERS already carried END_STREAM → zero-body request.
    case H1Connection.send_body_eof(conn, nil) do
      {:ok, conn} -> {:ok, conn}
      {:error, reason, conn} -> {:error, reason, conn}
    end
  end

  defp step_send_request_body(owner_pid, ref, conn, false, framing, declared_cl, recv_timeout) do
    idle_deadline = System.monotonic_time(:millisecond) + recv_timeout
    loop_request_body(owner_pid, ref, conn, framing, declared_cl, 0, recv_timeout, idle_deadline)
  end

  # `idle_deadline` is the monotonic-ms cutoff for the NEXT progress. It advances
  # only when real body bytes are forwarded — NOT on zero-length DATA no-ops — so
  # an inbound client cannot hold the H1 pool worker open indefinitely by
  # dripping empty DATA frames (each would otherwise reset the `after` idle
  # timer; RFC-valid frames that make zero progress). The explicit
  # `remaining <= 0` check at the top fires even under a *fast* empty-frame flood
  # that keeps the mailbox non-empty — a case `receive … after` alone never
  # catches, because `after` only triggers on an empty mailbox. This bounds the
  # IDLE gap between progress, NOT total upload time: a slow-but-steady large
  # upload still succeeds. Bounding the 1-byte-per-window drip needs a throughput
  # floor (Apache mod_reqtimeout MinRate-style) — deferred, see TODO.md.
  defp loop_request_body(
         owner_pid,
         ref,
         conn,
         framing,
         declared_cl,
         sent,
         recv_timeout,
         idle_deadline
       ) do
    remaining = idle_deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :inbound_body_timeout, conn}
    else
      receive do
        {:feed_body, <<>>, true} ->
          finish_request_body_checked(conn, framing, nil, declared_cl, sent)

        {:feed_body, <<>>, false} ->
          # Zero-length DATA without END_STREAM is a valid H2 flow-control
          # no-op (RFC 7540 §6.1). Skip it — falling through to the general
          # arm would emit `encode_request_chunk(<<>>, :chunked)` =
          # "0\r\n\r\n", the chunked terminator, mid-request, truncating the
          # body and corrupting the H1 connection for the upstream. It makes NO
          # progress, so `idle_deadline` is intentionally NOT advanced.
          loop_request_body(
            owner_pid,
            ref,
            conn,
            framing,
            declared_cl,
            sent,
            recv_timeout,
            idle_deadline
          )

        {:feed_body, bytes, _end_stream?}
        when framing == :content_length and is_integer(declared_cl) and
               sent + byte_size(bytes) > declared_cl ->
          # The H2 client is streaming MORE than its declared Content-Length. We
          # already forwarded `Content-Length: declared_cl` to the H1 upstream, so
          # the overflow bytes would be read as the start of the next request on
          # the pooled keep-alive connection (request smuggling). Refuse them and
          # drop the (now-dirty) worker.
          {:error, {:content_length_overflow, declared_cl, sent + byte_size(bytes)}, conn}

        {:feed_body, bytes, end_stream?} ->
          chunk = encode_request_chunk(bytes, framing)

          case H1Connection.send_body_chunk(conn, chunk) do
            {:ok, conn} ->
              # W2 request-side backpressure: the chunk is written to the
              # (blocking) H1 upstream socket. Ack the codec so it credits the
              # inbound client's WINDOW_UPDATE only now — chaining the client's
              # send rate to the upstream's drain. `byte_size(bytes)` is the H2
              # DATA payload the codec recorded as unacked (not the chunk, which
              # carries chunked framing overhead).
              send(owner_pid, {:translator, ref, {:ack_recv, byte_size(bytes)}})
              sent = sent + byte_size(bytes)

              if end_stream? do
                finish_request_body_checked(conn, framing, nil, declared_cl, sent)
              else
                # Real progress → reset the idle window from now.
                loop_request_body(
                  owner_pid,
                  ref,
                  conn,
                  framing,
                  declared_cl,
                  sent,
                  recv_timeout,
                  System.monotonic_time(:millisecond) + recv_timeout
                )
              end

            {:error, reason, conn} ->
              {:error, reason, conn}
          end

        {:feed_trailers, h2_trailers} ->
          trailers = TrailerTranslator.h2_trailers_to_chunked(h2_trailers)

          finish_request_body_checked(
            conn,
            framing,
            serialize_trailers(trailers),
            declared_cl,
            sent
          )

        :abort ->
          Logger.debug("[H2ToH1Translator] inbound abort received (RST_STREAM mid-upload)")
          :aborted
      after
        # Idle guard: no progress within `recv_timeout` of the last real chunk
        # (tenant-configurable `recv_timeout_ms`). `remaining` shrinks across
        # zero-progress no-op frames so the drip case still expires.
        remaining ->
          {:error, :inbound_body_timeout, conn}
      end
    end
  end

  # The declared Content-Length the H1 upstream was told to expect (nil for
  # chunked / no body). Only set when `decide_request_framing/2` chose
  # `:content_length`, where the value is already a clean single integer.
  # Methods whose semantics anticipate a request body (RFC 9110 §9.3).
  defp method_anticipates_body?(method) do
    String.upcase(method) in ["POST", "PUT", "PATCH"]
  end

  defp declared_content_length(:content_length, h1_headers) do
    case Enum.find(h1_headers, fn {k, _} -> String.downcase(k) == "content-length" end) do
      {_, v} ->
        case Integer.parse(String.trim(v)) do
          {n, ""} -> n
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp declared_content_length(_framing, _h1_headers), do: nil

  # The upstream connection target, used as the H1 `Host` when the inbound H2
  # request omitted `:authority` (valid in H2 — host via SNI — but H1/1.1 needs
  # a non-empty Host). Only the scheme's own default port is elided — eliding
  # 443 on plain http (or 80 on https) would synthesize a Host that misroutes
  # on virtual-host-sensitive upstreams.
  defp authority_fallback(%H1Connection{host: host, port: port, scheme: scheme})
       when is_binary(host) and host != "" do
    default_port = if scheme == :https, do: 443, else: 80
    if is_nil(port) or port == default_port, do: host, else: "#{host}:#{port}"
  end

  defp authority_fallback(_), do: ""

  # For `:content_length` framing the upstream expects EXACTLY `declared_cl`
  # bytes. A short body (fewer than declared, then END_STREAM) leaves the
  # upstream waiting and the pooled connection half-consumed — drop it rather
  # than mark the request done. (Over-send is refused earlier, mid-stream.)
  defp finish_request_body_checked(conn, :content_length, _trailers, declared_cl, sent)
       when is_integer(declared_cl) and sent != declared_cl do
    {:error, {:content_length_underflow, declared_cl, sent}, conn}
  end

  defp finish_request_body_checked(conn, framing, trailers, _declared_cl, _sent) do
    finish_request_body(conn, framing, trailers)
  end

  # Skip reading an H1 response body for responses that have none (204/304/
  # 1xx/HEAD). `send_response_headers/5` already signalled end_stream on the
  # HEADERS event; calling step_recv_response_body here would emit a second
  # `{:response_data, <<>>, true}` — a duplicate END_STREAM the owner forwards
  # as a redundant empty DATA frame (which strict H2 clients may RST).
  #
  # Skipping the recv means `H1Connection.recv_body_to`'s `:none` clause (the
  # thing that sets `drained?: true`) never runs, so per its module contract we
  # must mark the conn drained ourselves — `send_request_head/3` set
  # `drained?: false`, and an undrained conn makes `confirm_drain/1` return
  # `{:error, :not_drained}`, which `step_finalize/5` maps to `:close`,
  # dropping a healthy keep-alive worker after every HEAD/204/304 exchange.
  #
  # 101 Switching Protocols is the exception: the upstream has left HTTP/1.1,
  # so the worker must NOT be checked back in. Leave it undrained — the
  # existing `:not_drained` → `:close` path in `step_finalize/5` retires it.
  defp maybe_recv_response_body(_owner_pid, _ref, conn, 101, _recv_timeout, true),
    do: {:ok, 0, conn}

  defp maybe_recv_response_body(_owner_pid, _ref, conn, _status, _recv_timeout, true),
    do: {:ok, 0, H1Connection.mark_response_bodyless(conn)}

  defp maybe_recv_response_body(owner_pid, ref, conn, _status, recv_timeout, false) do
    step_recv_response_body(owner_pid, ref, conn, recv_timeout)
  end

  defp encode_request_chunk(bytes, :chunked) do
    size_hex = Integer.to_string(byte_size(bytes), 16)
    [size_hex, "\r\n", bytes, "\r\n"]
  end

  defp encode_request_chunk(bytes, :content_length), do: bytes

  defp finish_request_body(conn, :chunked, trailers_iodata) do
    terminator = if trailers_iodata, do: ["0\r\n", trailers_iodata, "\r\n"], else: "0\r\n\r\n"

    case H1Connection.send_body_chunk(conn, terminator) do
      {:ok, conn} -> {:ok, %{conn | phase: :request_done}}
      {:error, reason, conn} -> {:error, reason, conn}
    end
  end

  defp finish_request_body(conn, :content_length, trailers) do
    # HTTP/1.1 content-length framing has no terminator to carry trailers, so
    # client-sent request trailers are legitimately unconveyable here — but log
    # before dropping, mirroring the sibling h1_to_h2_translator response path.
    if trailers && IO.iodata_length(trailers) > 0 do
      Logger.warning(
        "[H2ToH1Translator] dropping request trailers on content-length-framed body; " <>
          "HTTP/1.1 content-length framing cannot convey trailers"
      )
    end

    {:ok, %{conn | phase: :request_done}}
  end

  defp serialize_trailers(trailers) do
    Enum.map(trailers, fn {k, v} -> [k, ": ", v, "\r\n"] end)
  end

  # A drip-feeding upstream could emit interim 1xx responses indefinitely; cap
  # the drain so a misbehaving/malicious upstream can't drive unbounded
  # recursion (stack growth) or unbounded wall-clock. The recursion-depth cap
  # alone is not enough: 8 × `recv_timeout` (240 s at the 30 s default) would
  # let an upstream that dribbles one valid 1xx just before each per-call
  # deadline pin the translator, its NimblePool H1 checkout, and its
  # StreamBudget slot. A cumulative deadline bounds the whole interim drain to
  # a single `recv_timeout` window regardless of how many 1xx arrive.
  @max_interim_responses 8

  defp step_recv_response_head(owner_pid, ref, conn, recv_timeout) do
    deadline = System.monotonic_time(:millisecond) + recv_timeout
    step_recv_response_head(owner_pid, ref, conn, deadline, 0)
  end

  defp step_recv_response_head(_owner_pid, _ref, conn, _deadline, attempts)
       when attempts >= @max_interim_responses do
    {:error, :too_many_interim_responses, conn}
  end

  defp step_recv_response_head(owner_pid, ref, conn, deadline, attempts) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :recv_timeout, conn}
    else
      do_step_recv_response_head(owner_pid, ref, conn, deadline, remaining, attempts)
    end
  end

  defp do_step_recv_response_head(owner_pid, ref, conn, deadline, remaining, attempts) do
    case H1Connection.recv_response_head(conn, remaining) do
      # RFC 7231 §6.2: 1xx is interim — the FINAL response follows on the same
      # connection. Keep reading until status >= 200; otherwise the real
      # response stays in the socket buffer and leaks into the next request
      # that reuses this pooled H1 connection (response mixing). We still drain
      # the interim, but now also forward it to the H2 client as an
      # informational HEADERS frame (see `maybe_forward_interim/4`).
      #
      # 101 Switching Protocols is NOT drained: it's terminal (the upstream
      # switches protocols and never sends a >= 200 response), so recursing
      # would block until `recv_timeout`. The bridge doesn't support upgrades,
      # so we forward the 101 as a bodyless response (see `response_has_no_body?`).
      {:ok, status, headers, _raw, conn} when status in 100..199 and status != 101 ->
        maybe_forward_interim(owner_pid, ref, status, headers)
        step_recv_response_head(owner_pid, ref, conn, deadline, attempts + 1)

      {:ok, status, headers, _raw, conn} ->
        {:ok, status, headers, conn}

      {:error, reason, conn} ->
        {:error, reason, conn}
    end
  end

  # Forward an upstream informational 1xx (e.g. 103 Early Hints, RFC 8297) to
  # the H2 client as a bare interim HEADERS frame so preload hints survive the
  # bridge. Skip 100 Continue: we synthesize that ourselves for
  # `Expect: 100-continue` (and strip `Expect` from the H1 head), so forwarding
  # an upstream 100 would just send the client a redundant second 100.
  defp maybe_forward_interim(_owner_pid, _ref, 100, _headers), do: :ok

  defp maybe_forward_interim(owner_pid, ref, status, headers) do
    decoded = HeaderTranslator.response_h1_to_h2(status, headers)
    send(owner_pid, {:translator, ref, {:interim_response, decoded}})
    :ok
  end

  defp send_response_headers(owner_pid, ref, status, h1_headers, conn) do
    end_stream? = response_has_no_body?(status, conn)
    decoded_h2 = HeaderTranslator.response_h1_to_h2(status, h1_headers)
    send(owner_pid, {:translator, ref, {:response_headers, decoded_h2, end_stream?}})
    :ok
  end

  defp response_has_no_body?(status, _conn) when status in [204, 304], do: true
  # NOTE: 1xx is handled (drained) in step_recv_response_head/2 and never
  # reaches here — only final (>= 200) responses are passed to this function.
  defp response_has_no_body?(_status, %H1Connection{response_body_mode: :none}), do: true
  defp response_has_no_body?(_, _), do: false

  # Per RFC 7230 §3.3.3: a response to a HEAD request never includes a
  # message body even when Content-Length / Transfer-Encoding suggest one.
  # `H1Connection.recv_response_head/2` infers body mode from the response
  # headers alone (it doesn't know the request method), so we override it
  # to `:none` here. Without this the translator blocks on
  # `H1Connection.recv_body_to/3` waiting for bytes that never arrive,
  # and the inbound H2 client times out instead of seeing the response.
  # Match case-insensitively: the method comes from the inbound H2 `:method`
  # pseudo-header and may arrive un-normalised (`head`/`Head`) from an edge
  # proxy or a non-conformant client. A missed match would leave body mode
  # unset and hang `recv_response_body` until the recv timeout.
  defp force_no_body_for_method(%H1Connection{} = conn, method) when is_binary(method) do
    if String.upcase(method) == "HEAD" do
      %{conn | response_body_mode: :none}
    else
      conn
    end
  end

  defp force_no_body_for_method(conn, _method), do: conn

  defp step_recv_response_body(owner_pid, ref, conn, recv_timeout) do
    forward_fn = fn bytes ->
      send(owner_pid, {:translator, ref, {:response_data, bytes, false}})
      # W2 response-side backpressure: the sink runs synchronously inside
      # `recv_body_to`'s read loop, so blocking here stops reading the upstream
      # H1 socket → TCP backpressure throttles the upstream. When the inbound H2
      # client's stream window is exhausted the codec queues our DATA and, past
      # its high-water mark, sends `:flow_paused`; we block until `:flow_resumed`
      # (sent when the queue drains below the low-water mark). Pause/resume
      # strictly alternate (the codec's `bridge_flow_paused` set guarantees it),
      # so there is no stale resume to race.
      wait_if_flow_paused()
      :ok
    end

    case H1Connection.recv_body_to(conn, forward_fn,
           timeout_ms: recv_timeout,
           unwrap_chunked: true
         ) do
      {:ok, total, conn} ->
        # End-of-stream signalling: exactly ONE of the two events below.
        #
        # When the upstream chunked body carried trailing headers
        # (`conn.response_trailers`, captured by `recv_body_to` with
        # `unwrap_chunked: true`), emit them as a `{:response_trailers, _}`
        # event — the owner (H2HolderCodec) encodes them as a trailing
        # HEADERS frame with END_STREAM set, mirroring how the holder path
        # delivers upstream H2 trailers as its final headers event. Emitting
        # the zero-length end_stream DATA as well would be a protocol error
        # (frames after END_STREAM). Connection-specific headers are dropped
        # by `TrailerTranslator.chunked_trailers_to_h2/1` (hop-by-hop set),
        # which can leave the list empty — fall back to the plain
        # end-of-stream DATA marker in that case. Guard on `:chunked`:
        # `response_trailers` is only reset/captured by the chunked recv
        # path, so on a pooled connection a content-length response could
        # otherwise replay stale trailers from a previous exchange.
        h2_trailers =
          case conn.response_body_mode do
            :chunked -> TrailerTranslator.chunked_trailers_to_h2(conn.response_trailers)
            _ -> []
          end

        case h2_trailers do
          [] ->
            # Final end_stream marker on the response: a zero-length DATA
            # with end_stream:true.
            send(owner_pid, {:translator, ref, {:response_data, <<>>, true}})

          trailers ->
            send(owner_pid, {:translator, ref, {:response_trailers, trailers}})
        end

        {:ok, total, conn}

      {:error, reason, conn} ->
        {:error, reason, conn}
    end
  end

  defp step_finalize(_owner_pid, _ref, conn, status, total_resp_bytes) do
    summary = %{status: status, response_bytes: total_resp_bytes}

    case H1Connection.confirm_drain(conn) do
      :ok -> {:ok, summary, :ok}
      :discard -> {:ok, summary, :close}
      {:error, :not_drained} -> {:ok, summary, :close}
    end
  end

  ## ── backpressure (W2) ─────────────────────────────────────────────────
  #
  # End-to-end backpressure on both halves of the H2-in/H1-out bridge:
  #
  # * Request side (fast H2 client → slow H1 upstream): `loop_request_body`
  #   writes each chunk to the H1 socket with a blocking `send_body_chunk/2`,
  #   then acks the codec (`{:ack_recv, n}`). The codec records inbound DATA as
  #   dispatched-but-UNACKED and only emits the client's WINDOW_UPDATE on the
  #   ack — so the client's send rate is chained to the upstream's drain and the
  #   translator mailbox can't grow without bound.
  #
  # * Response side (fast H1 upstream → slow H2 client): the `recv_body_to`
  #   sink (`forward_fn`) blocks in `wait_if_flow_paused/0` when the codec has
  #   sent `:flow_paused` (its inbound send queue crossed the high-water mark),
  #   which stops reading the upstream H1 socket → TCP backpressure. It resumes
  #   on `:flow_resumed` (queue drained below the low-water mark). A slow client
  #   is throttled, not aborted.

  # Block the response-recv sink while the codec has paused us. Non-blocking
  # check first (`after 0`) so unpaused streaming pays no cost; once a
  # `:flow_paused` is seen, block for the matching `:flow_resumed`. Pause/resume
  # strictly alternate (codec-side `bridge_flow_paused` set), so a lone
  # `:flow_resumed` can never sit stale ahead of a real pause. No timeout: the
  # spawn_link to the codec tears us down if it dies, and the codec always
  # resumes on drain or RSTs (killing us) on abort — so we can't hang.
  defp wait_if_flow_paused do
    receive do
      :flow_paused -> block_until_flow_resumed()
    after
      0 -> :ok
    end
  end

  defp block_until_flow_resumed do
    receive do
      :flow_resumed -> :ok
      :flow_paused -> block_until_flow_resumed()
    end
  end

  ## ── helpers ────────────────────────────────────────────────────────────

  # Decide whether to use Content-Length or chunked for the outbound H1
  # request body. Per the contract § Step 1: if the inbound H2 client
  # provided Content-Length, preserve it; otherwise chunked.
  defp decide_request_framing(method, h1_headers, end_stream_on_headers?) do
    if end_stream_on_headers? do
      frame_zero_body_request(method, h1_headers)
    else
      frame_request_with_body(h1_headers)
    end
  end

  # Zero-body request. Match the key case-insensitively: although
  # `HeaderTranslator.h2_to_h1` lowercases, a request-header rule on
  # the bridge path can inject a mixed-case `Content-Length`. A
  # case-sensitive miss would leave it in alongside the synthesized
  # one (and below, alongside `transfer-encoding: chunked`) — an
  # RFC 7230 §3.3.3 framing conflict / request-smuggling vector.
  defp frame_zero_body_request(method, h1_headers) do
    had_cl? = content_length_values(h1_headers) != []

    cleaned =
      Enum.reject(h1_headers, fn {k, _} ->
        String.downcase(k) in ["content-length", "transfer-encoding"]
      end)

    # W8.15: only synthesize `content-length: 0` when the client sent a
    # Content-Length itself or the method's semantics anticipate a body
    # — RFC 9110 §8.6 discourages CL on bodyless GET/HEAD-family
    # requests and some origins reject them. A bodyless request without
    # CL or TE is already self-delimiting in HTTP/1.1.
    if had_cl? or method_anticipates_body?(method) do
      {:content_length, [{"content-length", "0"} | cleaned]}
    else
      {:content_length, cleaned}
    end
  end

  defp frame_request_with_body(h1_headers) do
    case content_length_values(h1_headers) do
      [single] ->
        frame_single_content_length(single, h1_headers)

      [] ->
        {:chunked, [{"transfer-encoding", "chunked"} | h1_headers]}

      _multiple ->
        # Duplicate Content-Length headers are ambiguous framing (RFC 7230
        # §3.3.3) and a smuggling vector — re-frame as chunked.
        reframe_as_chunked(h1_headers)
    end
  end

  defp frame_single_content_length(single, h1_headers) do
    case canonical_content_length(single) do
      {:ok, n} ->
        # Rewrite the surviving Content-Length to its canonical decimal so
        # the exact bytes on the wire match our own byte accounting. A
        # valid-but-non-canonical value (e.g. the Unicode-whitespace-padded
        # "\xC2\xA05", which String.trim accepts) would otherwise be
        # forwarded verbatim and desync a lenient upstream — a CL smuggling
        # vector.
        {:content_length, rewrite_content_length(h1_headers, n)}

      :error ->
        # A single but malformed Content-Length value (comma-list like
        # `5, 10`, non-numeric, or negative) passes `validate_request_pseudo/1`
        # (no CR/LF/NUL) yet desyncs a lenient H1 upstream that reads one
        # value while we stream a different byte count — a CL:CL
        # request-smuggling vector. Re-frame the body as self-delimiting
        # chunked instead (the bridge re-frames from H2 DATA anyway).
        reframe_as_chunked(h1_headers)
    end
  end

  defp rewrite_content_length(h1_headers, n) do
    Enum.map(h1_headers, fn {k, _v} = pair ->
      if String.downcase(k) == "content-length",
        do: {k, Integer.to_string(n)},
        else: pair
    end)
  end

  defp content_length_values(h1_headers) do
    for {k, v} <- h1_headers, String.downcase(k) == "content-length", do: v
  end

  # Parse a Content-Length to its canonical non-negative integer, or :error.
  # Accepts a single decimal integer with optional surrounding whitespace;
  # rejects `5, 10`, `0x10`, `-1`, `""`, trailing junk. The caller rewrites the
  # header to `Integer.to_string(n)` so non-canonical-but-parseable values (e.g.
  # Unicode-whitespace padding that `String.trim` strips) never reach the wire.
  defp canonical_content_length(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> :error
    end
  end

  defp reframe_as_chunked(h1_headers) do
    cleaned = Enum.reject(h1_headers, fn {k, _} -> String.downcase(k) == "content-length" end)
    {:chunked, [{"transfer-encoding", "chunked"} | cleaned]}
  end

  defp serialize_headers(headers) do
    headers |> HeaderTranslator.serialize() |> IO.iodata_to_binary()
  end
end

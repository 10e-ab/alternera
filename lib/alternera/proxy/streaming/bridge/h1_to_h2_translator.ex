defmodule Alternera.Proxy.Streaming.Bridge.H1ToH2Translator do
  @moduledoc """
  Translate one bridged exchange from an inbound HTTP/1.1 connection to an
  outbound HTTP/2 stream and back. Symmetric inverse of `H2ToH1Translator`.

  ## Process model

  The translator runs in its own process. The caller (H1 codec) hands over:

    * The inbound H1 socket (ownership transferred via
      `:gen_tcp.controlling_process/2` before start)
    * The parsed request line + decoded H1 headers
    * The pre-read request body (if any) — the codec already consumed it
      from the socket before deciding the route. For chunked / streaming
      requests, the caller can use `feed_request_body/3` to push more
      chunks; for the simple length-framed case the body fits in one feed.

  The translator then:

    1. Acquires an outbound H2 connection via `H2ConnectionHolder.acquire/4`
    2. Opens a stream with the translated H2 HEADERS
    3. Writes the request body as H2 DATA frames
    4. Receives `{:h2_stream, ref, event}` messages from the holder
    5. Translates them back to H1 response bytes on the inbound socket
    6. On end_stream both ways, exits cleanly

  See `specs/024-streaming-bridging/contracts/h1-to-h2-translator.md`.
  """

  require Logger

  alias Alternera.HeaderUtils
  alias Alternera.LogSafe
  alias Alternera.Proxy.DraftCall
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.Streaming.BodyRewrite.Unheld
  alias Alternera.Proxy.Streaming.Bridge.{HeaderTranslator, TrailerTranslator}
  alias Plug.Conn.Status

  alias Alternera.Proxy.Streaming.{
    BodyRewrite,
    ExchangeHeads,
    H2ConnectionHolder,
    H2HolderCodec,
    LocalAnswer,
    ResponsePipelineTransforms,
    SiteDial,
    SpyInjection,
    Termination
  }

  alias Alternera.Plugin.Body
  alias Alternera.Proxy.AuthRenewal
  alias Alternera.Proxy.BodySpool
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.ReverseHeaders
  alias Alternera.SSL.ClientIdentityStore

  # RFC 7540 §7 error code — stream no longer needed.
  @h2_cancel 0x8
  # RFC 7540 §7 error code — stream refused BEFORE any processing occurred.
  # §8.1.4: a request on a REFUSED_STREAM-reset stream "can be safely
  # retried" — this is the one upstream failure where an automatic retry is
  # provably duplicate-safe, even for non-idempotent methods.
  @h2_refused_stream 0x7

  # Components of the `start/5` init backstop: the child's
  # `H2ConnectionHolder.open_stream/4` is a GenServer.call with an EXPLICIT
  # timeout (`H2ConnectionHolder.call_timeout_ms/0`, 30 s — not the OTP 5s
  # default; read at run time, an attribute would make the dependency a
  # compile-time one), plus slack so a slow-but-progressing start under a
  # loaded holder isn't killed spuriously.
  @start_backstop_slack_ms 2_000

  # Request bytes cast to the holder and not yet reported written: the owner
  # is paused at the HIGH mark and resumed at the LOW one (see
  # `sync_owner_pause/1`). Same marks as `H2HolderCodec`'s bridge pause, and
  # the gap absorbs the chunks the owner reads before it sees the pause. The
  # high mark is a quarter of the holder's per-stream send queue when that
  # is lowered (`upload_marks/0`), so what waits for the window stays under it.
  @upload_in_flight_high 1 * 1024 * 1024

  ## ── public API ─────────────────────────────────────────────────────────

  @type request_line :: {method :: String.t(), target :: String.t(), version :: String.t()}

  @type handle :: %{pid: pid(), ref: reference()}

  @doc """
  Start a translator for one H1→H2 bridged exchange.

  Arguments:
    * `inbound_socket` — already-owned-by-caller H1 socket (`:gen_tcp` or `:ssl`)
    * `request_line` — `{method, target, version}` parsed from the H1 request
    * `h1_request_headers` — the H1 header list (with `Host`)
    * `target` — `{host, port, scheme}` for the upstream H2 connection
    * `opts`:
        * `:tenant_id`
        * `:owner_pid` — pid that owns the inbound socket; receives translator
          completion notifications (default: caller)
        * `:request_body` — pre-read body bytes if already consumed (default `<<>>`)
        * `:request_end_stream?` — whether request is complete after request_body
        * `:transport` — `:tcp` (default) or `:tls` — controls socket write
        * `:spy_info` — `%{}` (or `nil`) of spy match info from
          `H1PoolForwarder.maybe_serve_url_header_mock/2`. When set, the
          translator evaluates assertions against the upstream response
          headers at H2 `:headers` time and appends `alternera-test-*`
          result lines onto the H1 response head before serializing.
          Returned via `:exchange_done` summary as `:spy_result` so the
          owner can persist `test_executions` (T098 parity with H1→H1).
          MVP scope: response-body assertions evaluate against `<<>>` — full
          body buffering on the bridge is a future task; spies with body
          assertions on H1→H2 are best-effort today.
        * `:request_seq` — `ALTERNERA-TEST-SEQ` request header value;
          echoed on the spy response when present (parity with the H1→H1
          path's `request_test_seq/1`).
        * `:applied_pipelines` — list of applied pipelines (the subset
          of `parsed.metadata.pipelines` that carry
          `response_transformations`). Mirrors the H1→H1 path's
          `maybe_apply_response_transformations/4`: header mutations
          are applied to the final H1 response header list before the
          head is serialized and emitted; an interim (1xx) head is
          forwarded untouched. Summary carries the transformed list
          back to the owner as `:response_h1_headers` so the recording
          reflects what the inbound client saw (FR-020 parity).
  """
  @spec start(
          inbound_socket :: term(),
          request_line(),
          [{String.t(), String.t()}],
          {String.t(), pos_integer(), :http | :https},
          keyword()
        ) :: {:ok, handle()} | {:error, term()}
  def start(inbound_socket, request_line, h1_request_headers, {host, port, scheme}, opts) do
    tenant_id = Keyword.get(opts, :tenant_id)
    owner_pid = Keyword.get(opts, :owner_pid, self())
    request_body = Keyword.get(opts, :request_body, <<>>)
    request_end_stream? = Keyword.get(opts, :request_end_stream?, true)
    transport = Keyword.get(opts, :transport, :tcp)
    spy_info = Keyword.get(opts, :spy_info)
    request_seq = Keyword.get(opts, :request_seq)
    applied_pipelines = Keyword.get(opts, :applied_pipelines, [])
    exchange = Keyword.get(opts, :exchange) || PipelineHook.exchange(nil)
    # Where a response body the steps hold spools (`Proxy.BodySpool`):
    # the exchange id, threshold, tenant and URL the owner resolved; nil
    # keeps the held body in memory.
    spool_opts = Keyword.get(opts, :spool)
    # Feature 026: skip the client-SSRF guard on a reverse site's fixed upstream
    # (key-isolated in H2ConnectionHolder). false on the forward path. With it,
    # the site the owner names: the holder is the site's own, at most its
    # `upstream_http2_connections` (resolved per acquire by the holder).
    holder_trust = holder_trust(opts)
    # The directive of the Authorize step whose token the request carries
    # (`Proxy.AuthRenewal`), when a 401 to it is to be renewed for; nil
    # otherwise.
    auth_renewal = Keyword.get(opts, :auth_renewal)
    trace_id = Keyword.get(opts, :trace_id)
    # A reverse site's `Server-Timing` (`Proxy.ReverseHeaders`):
    # `%{started_mono:, pipeline_us:}` from the owner, nil when the site
    # does not send it.
    server_timing = Keyword.get(opts, :server_timing)
    # A caller's RateLimit fields (`Proxy.ClientLimits`), for the final
    # response head; [] when the site does not send them.
    answer_fields = Keyword.get(opts, :answer_fields, [])
    # Idle timeout for the response loop. Mirrors `H2ToH1Translator`'s
    # per-tenant `recv_timeout_ms` so a tenant can tune the bridged H1→H2
    # path the same way; defaults to 60s to preserve prior behavior.
    recv_timeout_ms = Keyword.get(opts, :recv_timeout_ms, 60_000)
    # Must match `H2ConnectionHolder.acquire`'s own connect timeout so the
    # parent's `after` guard below always outlives a cold TCP+TLS+H2 handshake;
    # a shorter guard would kill the translator mid-connect and force a
    # spurious `:translator_start_timeout` → H1 fallback. Resolve the per-tenant
    # `upstream_connect_timeout_ms` (default 10s) unless a caller pinned it.
    connect_timeout =
      Keyword.get(opts, :connect_timeout_ms) ||
        Alternera.Settings.get_pool_setting(tenant_id, :upstream_connect_timeout_ms)

    # A Request step's call (`Proxy.ForwardCall`): when its forward side must
    # be done (`System.monotonic_time(:millisecond)`), nil on a client's
    # connection. Past it the caller stops the owner, and an exchange still
    # waiting here is never recorded, so the start and every wait of the
    # loop end there at the latest (`deadline_wait/2`).
    deadline = Keyword.get(opts, :deadline)

    # `:authority` fallback for requests with no usable Host header
    # (absolute-form HTTP/1.0, or a Host dropped by the translator's
    # poisoned-value guard): the upstream target is already resolved, so use
    # it rather than sending an H2 request with neither :authority nor host.
    # Scheme's own default port elided, matching `H2ToH1Translator`'s
    # `authority_fallback/1`.
    decoded_h2_headers =
      HeaderTranslator.h1_to_h2(
        request_line,
        h1_request_headers,
        scheme,
        authority_fallback(host, port, scheme)
      )

    end_stream_on_headers? = request_end_stream? and byte_size(request_body) == 0

    parent = self()
    init_ref = make_ref()

    # A bare `spawn` drops `$callers`; carry the owner's over. `$callers`
    # hand-off for tests: a no-op outside the test build (see
    # `Alternera.ScopedEnv`).
    callers = Alternera.ScopedEnv.caller_chain()

    # Spawn FIRST so that acquire/open_stream run inside the translator
    # process — H2ConnectionHolder dispatches `{:h2_stream, ref, _}` events
    # to whichever pid called open_stream, so it must be the loop owner.
    #
    # `spawn` (NOT `spawn_link`): the owner is `H1PoolForwarder`, which does not
    # trap exits and coordinates the translator purely via the init handshake +
    # `:exchange_done`/`abort` messages. A `spawn_link` would propagate ANY
    # translator crash (init OR loop) straight into the forwarder, tearing down
    # the inbound connection as a TCP RST. With plain `spawn`: an init crash
    # dies silently and the owner falls back via the start guard below; a loop
    # crash is caught by `run/1`'s try/rescue and finalized as a clean 502.
    pid =
      spawn(fn ->
        Alternera.ScopedEnv.adopt_callers(callers)

        # The init phase must ALWAYS answer the parent's handshake: an
        # exception raised inside acquire/open_stream (as opposed to a
        # returned `{:error, _}`) would otherwise kill this unlinked process
        # silently, leaving the parent blocking in the `receive` below for
        # the full backstop (~42s at defaults) while holding the inbound
        # socket and a StreamBudget slot. `run/3` has its own try/rescue
        # once the handshake has succeeded.
        init =
          guarded_init(fn ->
            acquire_and_open_stream(
              tenant_id,
              host,
              port,
              scheme,
              connect_timeout,
              decoded_h2_headers,
              end_stream_on_headers?,
              holder_trust,
              deadline
            )
          end)

        case init do
          {:error, _} = err ->
            send(parent, {init_ref, err})

          {:ok, stream_handle} ->
            send(parent, {init_ref, {:ok, %{pid: self(), ref: stream_handle.ref}}})

            state = %{
              # Owner-facing ref, FROZEN for the translator's lifetime: the
              # owner (H1PoolForwarder) matches `:exchange_done` /
              # `:flow_paused` / `:flow_resumed` on the handle ref from the
              # init handshake. A refused-stream retry swaps `stream_handle`
              # (whose `.ref` is what `{:h2_stream, ref, _}` events are
              # matched against), never this.
              ref: stream_handle.ref,
              owner_pid: owner_pid,
              inbound_socket: inbound_socket,
              transport: transport,
              stream_handle: stream_handle,
              # Upstream coordinates + request head, retained so a stream the
              # upstream provably never processed (GOAWAY / REFUSED_STREAM)
              # can be retried once on a fresh holder.
              host: host,
              port: port,
              scheme: scheme,
              connect_timeout: connect_timeout,
              holder_trust: holder_trust,
              decoded_h2_headers: decoded_h2_headers,
              end_stream_on_headers?: end_stream_on_headers?,
              # True once ANY request-DATA left for the upstream (async cast
              # or successful sync send). Sent bytes are not retained, so a
              # retry is only safe while this is false.
              request_data_sent?: false,
              # Upload backpressure towards the owner (see
              # `track_upload_in_flight/2`): request bytes cast to the holder
              # that it has not reported written, whether that count holds the
              # owner paused, whether the holder's send window does, and what
              # the owner was last told.
              upload_in_flight: 0,
              upload_marks: upload_marks(),
              in_flight_paused?: false,
              holder_paused?: false,
              owner_paused?: false,
              # One refused-stream retry per exchange — a second refusal
              # finalizes like today (best-effort 502).
              refused_stream_retried?: false,
              # A 401 to an Authorize step's token (`hold_for_renewal/2`):
              # the step's directive, the request body as sent (kept while
              # the directive is there, up to `AuthRenewal.body_bytes/0`;
              # `:unreplayable` past it or once trailers went), the 401's
              # events while the token is renewed, and what became of it.
              auth_renewal: auth_renewal,
              trace_id: trace_id,
              renewal_body: if(auth_renewal, do: {0, []}, else: :unreplayable),
              renewal_hold: nil,
              auth_renewal_outcome: nil,
              request_line: request_line,
              h1_request_headers: h1_request_headers,
              response_framing: :unset,
              # The headers written on the head in place of what the
              # translated list declares (a chunked re-framing in
              # `emit_response_head_immediately/4`, the framing and
              # `Connection` of `spy_flush_send/5` and `answer_in_place/4`),
              # for the recording; nil when the list already says it all.
              response_sent_headers: nil,
              # Declared response Content-Length (integer) when framing is
              # :content_length; nil otherwise. Enforced against the actual
              # forwarded body byte count at end-of-stream so an upstream that
              # over/under-delivers vs its Content-Length can't desync the
              # reused inbound H1 connection (response smuggling).
              response_content_length: nil,
              response_status: nil,
              recv_timeout_ms: recv_timeout_ms,
              deadline: deadline,
              # Captured upstream response info, signaled back to the
              # owner via `:exchange_done` so the forwarder can emit
              # an `http_exchanges` row with the correct
              # `upstream_protocol = HTTP/2` plus response headers and
              # body size. Without this the bridge produces a working
              # response on the wire but leaves no recorder row.
              response_h2_headers: [],
              response_h2_trailers: [],
              response_body_size: 0,
              response_done?: false,
              request_done?: end_stream_on_headers?,
              # Optional spy state (T103 bridge spy injection). When
              # `spy_info` is set, the headers-emit handler appends
              # `alternera-test-*` result lines onto the H1 head
              # before serializing, and stashes `spy_result` so it
              # rides home on the `:exchange_done` summary for
              # `test_executions` persistence in the owner.
              spy_info: spy_info,
              request_seq: request_seq,
              spy_result: nil,
              # The upstream's wait runs from the stream's open, just done;
              # its response head stamps `head_mono`.
              server_timing: server_timing_sent(server_timing),
              answer_fields: answer_fields,
              tenant_id: tenant_id,
              applied_pipelines: applied_pipelines,
              # What the response phases share with the request's
              # (`Pipelines.Runner.exchange/1`), and the header writes of
              # the response body steps waiting to go on the head.
              exchange: exchange,
              spool_opts: spool_opts,
              # The response side's hold once the claim is taken
              # (`claim_response_hold/3`), with its spool options.
              response_hold: nil,
              response_head_changes: [],
              # Set on the `{:headers, ...}` event when
              # `applied_pipelines` carries response transformations;
              # ridden back to the owner via `:exchange_done` so the
              # recording reflects the transformed headers
              # (`emit_bridge_recording` prefers `response_h1_headers`
              # over `response_h2_headers` when present).
              response_h1_headers: nil,
              # Bounded in-memory capture of the response body bytes
              # for the recording side (FR-020 parity with the H1→H1
              # `response_body_tee` path). Cap = per-tenant
              # `body_inspect_max_bytes`. Bytes beyond the cap are
              # forwarded to inbound but not captured — exchange row
              # then stores the prefix with `response_body_size`
              # set to the full upstream count (the forwarder bumps
              # `tee.total_size` for the un-captured remainder).
              recording_buffer: %{
                bytes: [],
                size: 0,
                cap: SpyInjection.body_cap(tenant_id)
              },
              # A response cache's copy of the upstream's body
              # (`Pipelines.Store.ResponseFill`, spec 062 S4): opened at the
              # response head, fed where the recording is
              # (`capture_for_recording/2`), stored when the exchange
              # finalizes `:complete` and given up on any other end.
              cache_fill: nil,
              # Bridge body-assertion buffering (T103 post-T095 follow-up).
              # `nil` when not buffering; a `%{buf, size, cap, status,
              # h1_headers, head_sent?}` map while a
              # spy with `response_body`/`response_binary_body`
              # assertions is held pending its full upstream body.
              # Mirrors `H1PoolForwarder.recv_spy_buffered_body/6`'s
              # under-cap / over-cap legs.
              spy_buffer: nil,
              # The response body transformations of the rules that fired,
              # when this response is rewritten (`response_body_rewrite/3`);
              # the buffered legs above then hold its body even without a
              # spy. What became of them rides home on the summary as
              # `response_body_rewrite` for the pipeline executions.
              response_rewrite: [],
              # The held-bytes budget's claim for the response body the
              # steps hold (`BodyRewrite.claim_hold/2`), nil when none.
              response_held_claim: nil,
              response_rewrite_outcome: nil,
              # The response steps' outcomes, keyed by pipeline
              # (`Pipelines.StepOutcomes`), for the owner's executions.
              response_step_outcomes: %{},
              # The upstream's headers when a response step changed them
              # (`Proxy.OriginalResponse`), for the owner's recording.
              response_original_h1_headers: nil,
              # The rewritten response body, decoded, with its content type,
              # for the owner's recording (`response_rewritten_body`).
              response_rewritten_body: nil,
              # Set true once an inbound write returns `{:error, _}` (client
              # closed the socket mid-exchange). We then stop forwarding,
              # RST the upstream stream, and drive to finalize with a
              # non-`:complete` reason instead of burying the failure and
              # recording the exchange as a success.
              inbound_closed?: false,
              # Drives the terminal `finalize/2` reason from the loop guard.
              # `nil` → `:complete`; set to `{:send_error, _}`,
              # `{:inbound_closed, _}`, etc. by the error paths so the
              # owner's recording reflects the real outcome.
              finalize_reason: nil,
              # A response step's answer or failure that replaced the
              # upstream's response (`Streaming.LocalAnswer`), with the
              # upstream's status, for the owner's recording.
              pipeline_stop: nil,
              # The stop of an On error that ran on an upstream failure and
              # did not answer, for the owner's recording.
              on_error_stop: nil,
              upstream_status: nil
            }

            run(state, request_body, request_end_stream?)
        end
      end)

    # Must outlive a cold acquire (`connect_timeout`) PLUS the holder's
    # `open_stream` GenServer.call (30s default) — a shorter guard would kill
    # a slow-but-progressing start under a loaded holder and force a spurious
    # `:translator_start_timeout` → H1 fallback. A call's deadline ends it
    # sooner: `:call_deadline`, which the owner answers 504 and never falls
    # back on. `spawn` (not linked), so the kill can't touch the caller; a
    # stream it opened is reset by the holder's caller-down monitor.
    {start_wait_ms, deadline_cut?} =
      deadline_wait(
        connect_timeout + H2ConnectionHolder.call_timeout_ms() + @start_backstop_slack_ms,
        deadline
      )

    await_start(pid, init_ref, start_wait_ms, deadline_cut?)
  end

  # The `:authority` a request with no usable Host header gets: the resolved
  # upstream, its scheme's default port elided.
  defp authority_fallback(host, port, scheme) do
    default_port = if scheme == :https, do: 443, else: 80
    if port == default_port, do: host, else: "#{host}:#{port}"
  end

  # Runs the init phase so that it ALWAYS answers: an exception raised inside
  # acquire/open_stream (as opposed to a returned `{:error, _}`) becomes an
  # `{:error, {:translator_init_crash, _}}`.
  defp guarded_init(init) do
    init.()
  rescue
    e ->
      # Log with the stacktrace while it's still in scope — by the time
      # this surfaces in H2HolderCodec only Exception.message survives,
      # making init crashes hard to diagnose (mirrors run/3's rescue).
      Logger.error(
        "[H1ToH2Translator] init crash: " <> Exception.format(:error, e, __STACKTRACE__)
      )

      {:error, {:translator_init_crash, Exception.message(e)}}
  catch
    kind, reason ->
      Logger.error("[H1ToH2Translator] init crash: #{inspect({kind, reason})}")
      {:error, {:translator_init_crash, {kind, reason}}}
  end

  # The parent's side of the init handshake: the translator's answer, or past
  # `start_wait_ms` a kill and `:call_deadline` (when the call's deadline cut
  # the wait) or `:translator_start_timeout`.
  defp await_start(pid, init_ref, start_wait_ms, deadline_cut?) do
    receive do
      {^init_ref, {:ok, handle}} -> {:ok, handle}
      {^init_ref, {:error, _} = err} -> err
    after
      start_wait_ms ->
        Process.exit(pid, :kill)

        # `Process.exit/2` is async — the child may have already enqueued its
        # `{init_ref, _}` reply before the kill lands. Drain it (non-blocking) so
        # the orphan doesn't sit unmatched in the caller's mailbox forever, one
        # leaked message per timeout race.
        receive do
          {^init_ref, _} -> :ok
        after
          0 -> :ok
        end

        if deadline_cut?,
          do: {:error, :call_deadline},
          else: {:error, :translator_start_timeout}
    end
  end

  # A synchronous `send_data` waits the holder's default
  # (`H2ConnectionHolder.call_timeout_ms/0`), or the time left to a call's
  # deadline when that is less.
  defp send_timeout(deadline),
    do: within_deadline(H2ConnectionHolder.call_timeout_ms(), deadline)

  # How long a wait of `wait_ms` may last before `deadline` (a call's,
  # `System.monotonic_time(:millisecond)`, or nil), and whether the deadline
  # is what ends it.
  defp deadline_wait(wait_ms, nil), do: {wait_ms, false}

  defp deadline_wait(wait_ms, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)
    if left < wait_ms, do: {left, true}, else: {wait_ms, false}
  end

  # Acquire the pooled H2 holder, logging + tagging its failure so the caller's
  # `with` can stay `else`-free.
  # The trust options of the holder acquire (`SiteDial.opts/2`):
  # `reverse_trusted?`, and the site when the dial is to the site's own
  # upstream, which `H2ConnectionHolder` keys and caps on. Kept in the state,
  # so a refused-stream retry and a renewal acquire the same way. Public for
  # its tests.
  @doc false
  @spec holder_trust(keyword()) :: keyword()
  def holder_trust(opts),
    do:
      SiteDial.opts(
        Keyword.get(opts, :reverse_trusted?, false),
        Keyword.get(opts, :reverse_site_id)
      )

  # With a call's `deadline`, the dial and the wait for the acquire
  # coordinator end at it (`deadline_opts/2`).
  defp acquire_holder(tenant_id, host, port, scheme, connect_timeout, holder_trust, deadline) do
    with {:ok, identity_opts} <- bridge_client_identity_opts(tenant_id, host, scheme),
         {:ok, holder} <-
           H2ConnectionHolder.acquire(
             tenant_id,
             host,
             port,
             scheme,
             deadline_opts(connect_timeout, deadline) ++ holder_trust ++ identity_opts
           ) do
      {:ok, holder}
    else
      {:error, reason} ->
        log_acquire_failure(host, port, reason)

        {:error, {:holder_acquire_failed, reason}}
    end
  end

  # Failing to start or hand off our own holder is our fault. An upstream that
  # refuses, closes, or speaks no h2 — and a dial the SSRF guard refused — is
  # not, and logging those at :error buried the error log under every load test
  # and conformance run.
  @our_fault_acquire_failures [:supervisor_start_failed, :socket_handoff_failed]

  defp log_acquire_failure(_host, _port, {:client_identity_unavailable, _} = reason) do
    # ClientIdentityStore already logged the poisoned identity at :error.
    Logger.debug("[H1ToH2Translator] holder acquire refused: #{inspect(reason)}")
  end

  defp log_acquire_failure(host, port, {:alpn_no_h2_cached, cached_reason}) do
    # Not a failure: H1PoolForwarder falls back to the H1 pool and the request
    # completes (it logs its own :info line). H2AlpnCache serves this answer
    # from ETS, so anything above debug repeats per request to an H1-only
    # upstream — the very noise the cache exists to prevent. Same call as
    # H2HolderCodec makes on the opposite direction.
    Logger.debug(
      "[H1ToH2Translator] upstream known no-h2 (cached #{inspect(cached_reason)}) " <>
        "for #{host}:#{port}; caller falls back to H1"
    )
  end

  # F14: a cleartext origin that answered the h2c preface with HTTP/1.x.
  # Not a failure either: H1PoolForwarder falls back to the H1 pool when
  # the tenant allows HTTP/1.1 and logs that at :info, and H2AlpnCache
  # spares the next requests the attempt.
  defp log_acquire_failure(host, port, :h2c_answered_http1) do
    Logger.debug(
      "[H1ToH2Translator] #{host}:#{port} answered the h2c preface with HTTP/1.x; " <>
        "caller falls back to H1"
    )
  end

  defp log_acquire_failure(host, port, {tag, _} = reason)
       when tag in @our_fault_acquire_failures do
    Logger.error(
      "[H1ToH2Translator] failed to start H2 holder for #{host}:#{port}: #{inspect(reason)}"
    )
  end

  defp log_acquire_failure(host, port, reason) do
    Logger.warning(
      "[H1ToH2Translator] failed to acquire H2 holder for #{host}:#{port}: #{inspect(reason)}"
    )
  end

  # Feature 028: fold the upstream client identity's fingerprint into the
  # holder key (FR-010). Pure ETS read; :https only. Poisoned ⇒ fail
  # closed (FR-011) — same doctrine as H1PoolForwarder / H2HolderCodec.
  defp bridge_client_identity_opts(tenant_id, host, scheme) do
    ClientIdentityStore.acquire_opts(tenant_id, host, scheme, [], "H1ToH2Translator")
  end

  defp deadline_opts(connect_timeout, nil), do: [connect_timeout_ms: connect_timeout]

  defp deadline_opts(connect_timeout, deadline),
    do: [connect_timeout_ms: within_deadline(connect_timeout, deadline), deadline: deadline]

  # The least of `wait_ms` and the time left to a call's deadline (nil: no
  # call), for a call into the holder that cannot fire the loop's `after`.
  # 0 once the deadline has passed, on purpose: the call then times out at
  # once and its caller answers the deadline; a late reply is dropped (reply
  # aliases, OTP 24+).
  defp within_deadline(wait_ms, deadline), do: elem(deadline_wait(wait_ms, deadline), 0)

  # Open the outbound H2 stream on an acquired holder, logging + tagging failure.
  defp open_stream(holder, decoded_h2_headers, end_stream_on_headers?, host, port, deadline) do
    # `ack_sends` — the holder reports request DATA as written; see
    # `track_upload_in_flight/2`.
    case H2ConnectionHolder.open_stream(holder, decoded_h2_headers, end_stream_on_headers?,
           ack_sends: true,
           timeout: within_deadline(H2ConnectionHolder.call_timeout_ms(), deadline)
         ) do
      {:ok, stream_handle} ->
        {:ok, stream_handle}

      {:error, reason} ->
        Logger.error(
          "[H1ToH2Translator] failed to open H2 stream to #{host}:#{port}: #{inspect(reason)}"
        )

        {:error, {:open_stream_failed, reason}}
    end
  end

  # The full acquire→open pipeline, shared by init and the refused-stream
  # retry so the two call sites cannot drift. Each step logs + tags its own
  # failure, so the `with` needs no `else`: a non-`{:ok, _}` short-circuits
  # to the already-normalised `{:error, {…_failed, reason}}` tuple.
  defp acquire_and_open_stream(
         tenant_id,
         host,
         port,
         scheme,
         connect_timeout,
         decoded_h2_headers,
         end_stream_on_headers?,
         holder_trust,
         deadline
       ) do
    with {:ok, holder} <-
           acquire_holder(tenant_id, host, port, scheme, connect_timeout, holder_trust, deadline) do
      open_stream(holder, decoded_h2_headers, end_stream_on_headers?, host, port, deadline)
    end
  end

  # One-shot retry for a stream the upstream REFUSED before processing
  # (GOAWAY last_stream_id below ours, or RST_STREAM(REFUSED_STREAM)) — the
  # reuse race every idle-closing h2 upstream produces: the holder hands out
  # a connection, the upstream's GOAWAY lands right after our stream opened
  # on it, and the request provably never ran (RFC 7540 §8.1.4: safe to
  # retry). After a GOAWAY the refused holder is draining, so the re-acquire
  # lands on a fresh (or different live) holder. A GENUINE upstream
  # RST_STREAM(REFUSED_STREAM) does NOT drain the holder, so the re-acquire
  # may return the same connection — still worth one shot (the refused
  # stream's slot was freed and REFUSED_STREAM is usually transient
  # concurrency shedding), but that is the known limit of this mechanism.
  #
  # Only retries while the FULL request is still in hand: no response head
  # written (interim 1xx included), no request DATA sent (sent chunks are
  # not retained), not trailer-terminated (trailers are not retained),
  # inbound still open, and at most once per exchange. `pending_final_body`
  # carries the final DATA frame when the refusal surfaced as
  # `:no_such_stream` on the terminal `send_data` — that frame is the entire
  # unsent body (the `request_data_sent?` guard excludes multi-chunk sends).
  #
  # Returns `{:ok, state}` with the swapped stream handle/ref, or
  # `:not_retryable` — the caller then fails exactly as it did before this
  # retry existed.
  defp try_refused_stream_retry(state, pending_final_body \\ nil) do
    # `response_status` alone is not enough: interim 1xx heads keep it
    # nil by design, yet a 1xx already written to the inbound client
    # proves the upstream DID begin processing (and a retry would emit a
    # second head sequence). `response_framing` flips off `:unset` on
    # EVERY forwarded head, interim or final.
    # Trailer-terminated requests are excluded: trailers are not
    # retained, so a replayed stream (HEADERS without END_STREAM) could
    # never be completed — it would sit half-open until the idle
    # timeout, worse than failing now. `request_done?` while
    # `end_stream_on_headers?` is false (and no DATA sent) can only mean
    # `forward_request_trailers/2` ended the request half.
    retryable? =
      not state.refused_stream_retried? and
        is_nil(state.response_status) and
        state.response_framing == :unset and
        not state.request_data_sent? and
        (state.end_stream_on_headers? or not state.request_done?) and
        not state.inbound_closed?

    if retryable? do
      do_refused_stream_retry(state, pending_final_body)
    else
      :not_retryable
    end
  end

  defp do_refused_stream_retry(state, pending_final_body) do
    # Warning, not info: the logging guidelines put "a retried connection"
    # at warning level — a REFUSED_STREAM-flapping upstream must stay
    # visible even when every retry succeeds.
    Logger.warning(
      "[H1ToH2Translator] upstream refused stream " <>
        "#{state.stream_handle.upstream_stream_id} before processing; " <>
        "retrying once (#{state.host}:#{state.port})"
    )

    case acquire_and_open_stream(
           state.tenant_id,
           state.host,
           state.port,
           state.scheme,
           state.connect_timeout,
           state.decoded_h2_headers,
           state.end_stream_on_headers?,
           state.holder_trust,
           state.deadline
         ) do
      {:ok, handle} ->
        do_refused_stream_retry_send(state, handle, pending_final_body)

      {:error, reason} ->
        Logger.warning(
          "[H1ToH2Translator] refused-stream retry could not reopen: #{inspect(reason)}"
        )

        :not_retryable
    end
  end

  defp do_refused_stream_retry_send(state, handle, pending_final_body) do
    state = %{
      state
      | stream_handle: handle,
        refused_stream_retried?: true
    }

    case pending_final_body do
      nil ->
        {:ok, state}

      bytes ->
        case H2ConnectionHolder.send_data(handle, bytes, true, send_timeout(state.deadline)) do
          :ok ->
            {:ok, %{state | request_done?: true, request_data_sent?: true}}

          {:error, reason} ->
            Logger.warning(
              "[H1ToH2Translator] refused-stream retry body send failed: #{inspect(reason)}"
            )

            # Release the fresh stream we just opened; the caller finalizes
            # on its pre-retry state exactly as without the retry.
            _ = H2ConnectionHolder.reset_stream(handle, @h2_cancel)
            :not_retryable
        end
    end
  end

  @doc "Push an additional H1 request body chunk to the outbound H2 DATA."
  @spec feed_body(handle(), binary(), boolean()) :: :ok
  def feed_body(%{pid: pid}, bytes, end_stream?) do
    send(pid, {:feed_body, bytes, end_stream?})
    :ok
  end

  @doc """
  Wait until the translator has taken every body piece fed before this call.
  A `:flow_paused` those pieces raised reaches the owner before the answer
  (messages between two processes keep their order), so an owner that feeds
  from memory or a file, faster than the translator casts, cannot run more
  than one piece past the pause. Returns `:ok`, `{:down, reason}` when the
  translator is gone, or `:timeout`.
  """
  @spec barrier(handle(), timeout()) :: :ok | {:down, term()} | :timeout
  def barrier(%{pid: pid}, timeout_ms) do
    mon = Process.monitor(pid)
    tag = make_ref()
    send(pid, {:barrier, self(), tag})

    result =
      receive do
        {^tag, :barrier} -> :ok
        {:DOWN, ^mon, :process, _pid, reason} -> {:down, reason}
      after
        timeout_ms -> :timeout
      end

    Process.demonitor(mon, [:flush])
    result
  end

  @doc "Push H1 chunked trailers to the outbound H2 trailing HEADERS."
  @spec feed_trailers(handle(), [{String.t(), String.t()}]) :: :ok
  def feed_trailers(%{pid: pid}, h1_trailers) do
    send(pid, {:feed_trailers, h1_trailers})
    :ok
  end

  @doc "Abort the bridged exchange (e.g. inbound socket closed mid-stream)."
  @spec abort(handle(), term()) :: :ok
  def abort(%{pid: pid}, reason) do
    send(pid, {:abort, reason})
    :ok
  end

  ## ── translator loop ────────────────────────────────────────────────────

  # Feed any pre-read body, then run the loop — all under the function-level
  # rescue/catch so an unhandled crash becomes a well-formed 502 (via
  # finalize/2) instead of a bare TCP RST. The process is unlinked (`spawn`),
  # so a crash here can't touch H1PoolForwarder regardless; finalize notifies
  # the owner so it can record the exchange and the inbound client gets an
  # actual response.
  defp run(state, request_body, request_end_stream?) do
    state =
      if byte_size(request_body) > 0 do
        forward_request_body(state, request_body, request_end_stream?)
      else
        state
      end

    loop(state)
  rescue
    e ->
      Logger.error("[H1ToH2Translator] crash: " <> Exception.format(:error, e, __STACKTRACE__))

      finalize(state, {:crash, Exception.message(e)})
  catch
    kind, reason ->
      Logger.error("[H1ToH2Translator] crash: #{inspect({kind, reason})}")
      finalize(state, {:crash, {kind, reason}})
  end

  defp loop(%{response_done?: true, request_done?: true} = state) do
    finalize(state, state.finalize_reason || :complete)
  end

  defp loop(state) do
    # The recursive `loop/1` call MUST stay here, outside `step/1`'s try, so a
    # large streaming response (many `{:h2_stream, …}` events) doesn't grow the
    # stack per chunk.
    case step(state) do
      {:cont, state} -> loop(state)
      {:done, result} -> result
    end
  end

  # One receive+dispatch cycle, wrapped in try/catch. A handler crash
  # (`handle_outbound_event` mid-response, etc.) is finalized here with the LIVE
  # `state` — `run/3`'s outer rescue would see the pre-loop binding (Elixir
  # doesn't expose try-rebound vars to rescue/catch), and `finalize/2` keys its
  # best-effort 502 on `response_status`: a stale `nil` would inject a spurious
  # 502 on top of an already-started response and record the wrong status.
  defp step(state) do
    {wait_ms, deadline_cut?} = deadline_wait(state.recv_timeout_ms, state.deadline)

    receive do
      {:feed_body, bytes, end_stream?} ->
        {:cont, forward_request_body(state, bytes, end_stream?)}

      {:feed_trailers, h1_trailers} ->
        {:cont, forward_request_trailers(state, h1_trailers)}

      # `barrier/2`: every body piece sent before it has been handed to the
      # holder, and any `:flow_paused` it raised is already on its way.
      {:barrier, from, tag} ->
        send(from, {tag, :barrier})
        {:cont, state}

      {:h2_stream, ref, event} when ref == state.stream_handle.ref ->
        {:cont, outbound_event(state, event)}

      # Events for a PREVIOUS stream (a refused-stream retry swapped
      # `stream_handle`) — e.g. the old holder's synthetic
      # `{:rst_stream, REFUSED_STREAM}` when the goaway broadcast was
      # processed first. Without this clause they'd sit unmatched in the
      # mailbox for the translator's lifetime. Only silent AFTER a retry —
      # before one, `ref == stream_handle.ref` always holds, so a mismatch
      # can only be a holder mis-dispatch bug and must not vanish traceless
      # (no-silent-errors rule).
      {:h2_stream, stale_ref, stale_event} ->
        unless state.refused_stream_retried? or state.auth_renewal_outcome == :renewed do
          Logger.warning(
            "[H1ToH2Translator] dropping stream event with unknown ref " <>
              "#{inspect(stale_ref)} (no retry occurred — possible holder " <>
              "mis-dispatch): #{inspect(stale_event)}"
          )
        end

        {:cont, state}

      # Holder-level broadcasts (`H2ConnectionHolder.broadcast_close/2` /
      # `broadcast_goaway/3`). Without these clauses the messages sit
      # unmatched in the mailbox and a dead upstream stalls the translator
      # for the full `recv_timeout_ms`, holding the inbound socket and a
      # StreamBudget slot. Finalize immediately instead — `finalize/2`
      # writes a best-effort 502 when no response head went out yet.
      # The `holder_pid` guard drops broadcasts from a PREVIOUS holder
      # after a refused-stream retry — the old (draining) holder's close
      # must not tear down the exchange now riding a fresh holder.
      {:h2_holder, holder_pid, {:closed, reason}} ->
        if holder_pid == state.stream_handle.holder do
          Logger.warning("[H1ToH2Translator] holder closed mid-exchange: #{inspect(reason)}")
          {:done, finalize(state, {:upstream_closed, reason})}
        else
          {:cont, state}
        end

      {:h2_holder, holder_pid, {:goaway, last_id, code}} ->
        # GOAWAY is a broadcast to ALL of the holder's callers, but per
        # RFC 7540 §6.8 the upstream still completes streams with id <=
        # last_stream_id — only streams ABOVE it were refused. The holder
        # mirrors that: it keeps serving streams <= last_id and delivers a
        # synthetic `{:rst_stream, REFUSED_STREAM}` to streams > last_id.
        # Finalizing indiscriminately here turned every in-flight bridged
        # exchange into a 502 (pre-headers) or a truncated body (mid-body)
        # the moment the upstream began a graceful drain.
        cond do
          # A stale broadcast from a previous holder after a refused-stream
          # retry — its stream ids say nothing about our current stream.
          holder_pid != state.stream_handle.holder ->
            {:cont, state}

          state.stream_handle.upstream_stream_id <= last_id ->
            Logger.debug(
              "[H1ToH2Translator] holder GOAWAY (last_id=#{last_id}, " <>
                "code=0x#{Integer.to_string(code, 16)}) does not refuse our stream " <>
                "#{state.stream_handle.upstream_stream_id}; continuing"
            )

            {:cont, state}

          true ->
            Logger.warning(
              "[H1ToH2Translator] holder GOAWAY refused our stream " <>
                "#{state.stream_handle.upstream_stream_id} (last_id=#{last_id}, " <>
                "code=0x#{Integer.to_string(code, 16)})"
            )

            # Our stream id > last_id: the upstream provably never processed
            # the request (RFC 7540 §8.1.4 — safe to retry, even POST). Try
            # once on a fresh holder; only when that's not possible finalize
            # with the REFUSED-style reason. The old holder's synthetic
            # `{:rst_stream, REFUSED_STREAM}` for this stream is consumed by
            # the stale-stream clause above (after a retry) or dropped
            # with the mailbox (after finalize).
            case try_refused_stream_retry(state) do
              {:ok, state} -> {:cont, state}
              :not_retryable -> {:done, finalize(state, {:goaway_refused, code})}
            end
        end

      {:h2_holder, _holder_pid, {:settings_changed, _diff}} ->
        # Informational — the holder already applied the new peer settings.
        {:cont, state}

      {:abort, reason} ->
        {:done, finalize(state, {:aborted, reason})}
    after
      wait_ms ->
        if deadline_cut? do
          Logger.warning(
            "[H1ToH2Translator] #{call_deadline_message(state.host, state.port, state.response_status)} " <>
              "(tenant=#{state.tenant_id}, request_done?=#{state.request_done?})"
          )

          {:done, finalize(state, :call_deadline)}
        else
          Logger.warning(
            "[H1ToH2Translator] idle_timeout response_done?=#{state.response_done?} " <>
              "request_done?=#{state.request_done?}"
          )

          {:done, finalize(state, :idle_timeout)}
        end
    end
  rescue
    e ->
      Logger.error("[H1ToH2Translator] crash: " <> Exception.format(:error, e, __STACKTRACE__))
      {:done, finalize(state, {:crash, Exception.message(e)})}
  catch
    kind, reason ->
      Logger.error("[H1ToH2Translator] crash: #{inspect({kind, reason})}")
      {:done, finalize(state, {:crash, {kind, reason}})}
  end

  defp forward_request_body(%{request_done?: true} = state, _bytes, _end?), do: state

  defp forward_request_body(state, bytes, false = _end_stream?) do
    state = keep_for_renewal(state, bytes)
    # Non-final chunks ride the async cast: the sync call buys nothing — the
    # holder never blocks it either (window-blocked bytes buffer into
    # `pending`, bounded by its `@max_pending_send_per_stream`, identically
    # for both variants), so the round-trip only head-of-line blocks this
    # loop. Failures surface on the event channel as
    # `{:h2_stream, ref, {:send_error, reason}}` — handled in
    # `handle_outbound_event/2` with the same RST-and-finalize semantics as
    # the sync error leg below. Backpressure signaling is unchanged:
    # `:flow_paused` / `:flow_resumed` already arrive as holder events, never
    # via the sync reply.
    H2ConnectionHolder.send_data_async(state.stream_handle, bytes, false)
    # The cast is fire-and-forget: these bytes may reach the wire and are not
    # retained, so from here on a refused-stream retry is no longer safe.
    track_upload_in_flight(%{state | request_data_sent?: true}, IO.iodata_length(bytes))
  end

  defp forward_request_body(state, bytes, true = _end_stream?) do
    state = keep_for_renewal(state, bytes)
    # The FINAL frame stays on the synchronous call: the holder has no
    # request-side completion event, so the sync `:ok` is the only positive
    # confirmation END_STREAM was accepted before `request_done?` flips —
    # and its error return is the only immediate signal when the stream
    # vanished before the body completed. Ordering with the async chunks
    # above is safe: casts and calls from one process to one GenServer are
    # delivered in order.
    case H2ConnectionHolder.send_data(
           state.stream_handle,
           bytes,
           true,
           send_timeout(state.deadline)
         ) do
      :ok ->
        %{state | request_done?: true, request_data_sent?: true}

      {:error, :no_such_stream} = err ->
        final_send_without_stream(state, bytes, err)

      {:error, _} = err ->
        fail_final_body_send(state, err)
    end
  end

  # The stream vanished between open and the final send. Two causes are
  # benign; anything else takes the plain failure path.
  #
  # If the holder released the stream as goaway-refused, its synthetic
  # `{:rst_stream, REFUSED_STREAM}` was dispatched to us BEFORE the send
  # was answered, so it is already in the mailbox — consume it as proof the
  # upstream never processed the request (RFC 7540 §8.1.4: safe to retry).
  # The final frame IS the whole unsent body (the retry guard requires no
  # earlier chunk left), so replay it on a fresh holder.
  #
  # Or the upstream answered in full before the request body ended (RFC
  # 9113 §8.1 — a server may send a complete response before the whole
  # request arrives; a 303 to a POST whose body it does not read, say). The
  # holder dispatched that response to us and released the stream. Either
  # the loop already handled the whole response, or its head is still
  # queued ahead of the send's reply. In both cases the request half is
  # over — the upstream has no stream left to receive it on — and the
  # exchange completes normally, not as a send failure.
  defp final_send_without_stream(state, bytes, err) do
    cond do
      consume_refused_stream_evidence(state) ->
        case try_refused_stream_retry(state, bytes) do
          {:ok, state} -> state
          :not_retryable -> fail_final_body_send(state, err)
        end

      state.response_done? ->
        request_ended_by_early_response(state)

      true ->
        # Hand the queued head to the event loop now; the rest of the
        # response follows from the mailbox in order.
        case consume_early_response(state) do
          {:ok, headers_event} ->
            state
            |> request_ended_by_early_response()
            |> handle_outbound_event(headers_event)

          :none ->
            fail_final_body_send(state, err)
        end
    end
  end

  defp request_ended_by_early_response(state) do
    Logger.debug(
      "[H1ToH2Translator] upstream answered before the request body ended; " <>
        "dropping the unsent final frame"
    )

    %{state | request_done?: true, request_data_sent?: true}
  end

  defp fail_final_body_send(state, {:error, reason}) do
    # An earlier async chunk that failed (the holder's per-stream send queue
    # overflowed, say) released the stream, and its `{:send_error, _}` event
    # is still queued behind the body messages: that is the cause, the final
    # send's `:no_such_stream` only its echo.
    reason = consume_async_send_error(state) || reason

    # The client gets the fallback 502 when no response head went out yet;
    # after one, the request side merely ended early.
    if is_nil(state.response_status) do
      Logger.error(
        "[H1ToH2Translator] outbound send_data failed before a response: " <>
          "#{inspect(reason)}; answering 502"
      )
    else
      Logger.warning("[H1ToH2Translator] outbound send_data failed: #{inspect(reason)}")
    end

    # We can't complete the request body, so the upstream stream must
    # not be left half-open waiting for DATA that will never arrive
    # (it would hold a holder stream slot until the idle timer fires).
    # RST_STREAM(CANCEL) releases it immediately. Mirrors the holder's
    # own caller-down / send-failure teardown.
    _ = H2ConnectionHolder.reset_stream(state.stream_handle, @h2_cancel)

    # Drive to finalize NOW. Previously only `request_done?` was set, so
    # the loop fell back to waiting for `{:h2_stream, ref, _}` events that
    # never arrive (the holder drops the stream after RST), stalling the
    # translator — and the inbound socket + a StreamBudget slot — until
    # `recv_timeout_ms` (default 60s) fired.
    %{
      state
      | request_done?: true,
        response_done?: true,
        finalize_reason: {:send_error, reason}
    }
  end

  # Non-blocking scan for the holder's synthetic REFUSED_STREAM reset of the
  # CURRENT stream (dispatched when a GOAWAY refused it before processing).
  # Consumes the message so the event loop doesn't see it again after a retry.
  defp consume_refused_stream_evidence(state) do
    stream_ref = state.stream_handle.ref

    receive do
      {:h2_stream, ^stream_ref, {:rst_stream, @h2_refused_stream}} -> true
    after
      0 -> false
    end
  end

  # Non-blocking scan for a response head the holder dispatched for the
  # CURRENT stream before releasing it (a complete response ahead of the
  # request body). Consumed so the loop handles it exactly once, in order.
  defp consume_early_response(state) do
    stream_ref = state.stream_handle.ref

    receive do
      {:h2_stream, ^stream_ref, {:headers, _decoded, _end_stream?} = event} -> {:ok, event}
    after
      0 -> :none
    end
  end

  defp consume_async_send_error(state) do
    stream_ref = state.stream_handle.ref

    receive do
      {:h2_stream, ^stream_ref, {:send_error, reason}} -> reason
    after
      0 -> nil
    end
  end

  defp forward_request_trailers(state, h1_trailers) do
    h2_trailers = TrailerTranslator.chunked_trailers_to_h2(h1_trailers)
    # Trailers are not kept: a request that sent them cannot go out again.
    state = %{state | renewal_body: :unreplayable}

    case H2ConnectionHolder.send_trailers(state.stream_handle, h2_trailers) do
      :ok ->
        %{state | request_done?: true}

      {:error, reason} ->
        Logger.warning("[H1ToH2Translator] outbound send_trailers failed: #{inspect(reason)}")

        # Symmetric with the send_data failure path: the upstream stream is
        # half-open (it never saw END_STREAM), so RST it and finalize now
        # instead of holding the holder slot + inbound socket until the idle
        # timeout fires.
        _ = H2ConnectionHolder.reset_stream(state.stream_handle, @h2_cancel)

        %{
          state
          | request_done?: true,
            response_done?: true,
            finalize_reason: {:send_error, reason}
        }
    end
  end

  ## ── handle outbound H2 events → write H1 to inbound socket ───────────

  # The upstream's events for the stream, with a 401 to an Authorize
  # step's token held back: the token is renewed and the request sent once
  # more on a new stream, or, when that fails, the 401's events go on as
  # they came (`hold_for_renewal/2`).
  defp outbound_event(%{renewal_hold: %{}} = state, event), do: hold_event(state, event)

  defp outbound_event(state, {:headers, decoded_h2_headers, end_stream?} = event) do
    cond do
      renewal_candidate?(state, decoded_h2_headers) ->
        hold_for_renewal(state, event, end_stream?)

      # A final head that is not held ends the chance of a renewal: the
      # kept request body goes. A 401 to the token is passed on and said
      # to be `:unrenewable`.
      final_head?(decoded_h2_headers) ->
        state
        |> note_unrenewable(decoded_h2_headers)
        |> Map.put(:renewal_body, :unreplayable)
        |> handle_outbound_event(event)

      true ->
        handle_outbound_event(state, event)
    end
  end

  defp outbound_event(state, event), do: handle_outbound_event(state, event)

  # Once per exchange, only before anything went to the client, and only a
  # request that is whole in hand: it ended, without trailers, and its body
  # was kept.
  defp renewal_candidate?(state, decoded_h2_headers) do
    is_map(state.auth_renewal) and is_nil(state.auth_renewal_outcome) and
      state.response_framing == :unset and state.request_done? and
      state.renewal_body != :unreplayable and not state.inbound_closed? and
      response_status(decoded_h2_headers) == 401 and
      AuthRenewal.renewable(
        %{AuthRenewal.key() => state.auth_renewal},
        state.decoded_h2_headers,
        401
      ) != :none
  end

  # A 401 to the Authorize step's token that `renewal_candidate?/2` turned
  # down because the request is not whole in hand.
  defp note_unrenewable(state, decoded_h2_headers) do
    if is_map(state.auth_renewal) and is_nil(state.auth_renewal_outcome) and
         response_status(decoded_h2_headers) == 401 and
         AuthRenewal.renewable(
           %{AuthRenewal.key() => state.auth_renewal},
           state.decoded_h2_headers,
           401
         ) != :none do
      AuthRenewal.unrenewable(state.tenant_id, state.auth_renewal, unrenewable_reason(state))
      %{state | auth_renewal_outcome: :unrenewable}
    else
      state
    end
  end

  defp unrenewable_reason(state) do
    cond do
      not state.request_done? ->
        "its body was still arriving"

      state.renewal_body == :unreplayable ->
        "its body was over #{AuthRenewal.body_bytes()} bytes or ended with trailers"

      state.inbound_closed? ->
        "the client closed its side"

      true ->
        "a response to it had already begun"
    end
  end

  defp final_head?(decoded_h2_headers) do
    case response_status(decoded_h2_headers) do
      status when is_integer(status) -> status >= 200
      nil -> false
    end
  end

  defp response_status(decoded_h2_headers) do
    case List.keyfind(decoded_h2_headers, ":status", 0) do
      {_, status} -> String.to_integer(status)
      nil -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp keep_for_renewal(%{renewal_body: {size, parts}} = state, bytes) do
    size = size + IO.iodata_length(bytes)

    if size > AuthRenewal.body_bytes(),
      do: %{state | renewal_body: :unreplayable},
      else: %{state | renewal_body: {size, [parts | bytes]}}
  end

  defp keep_for_renewal(state, _bytes), do: state

  defp hold_for_renewal(state, event, end_stream?) do
    state = %{state | renewal_hold: %{events: [event], size: 0}}
    if end_stream?, do: renew_held(state), else: state
  end

  defp hold_event(state, {:data, bytes, end_stream?} = event) do
    hold = state.renewal_hold
    size = hold.size + IO.iodata_length(bytes)

    cond do
      size > AuthRenewal.hold_bytes() ->
        state |> renewal_hold_exceeded() |> handle_outbound_event(event)

      end_stream? ->
        renew_held(%{state | renewal_hold: %{hold | events: [event | hold.events], size: size}})

      true ->
        %{state | renewal_hold: %{hold | events: [event | hold.events], size: size}}
    end
  end

  defp hold_event(state, {:trailers, _trailers} = event) do
    hold = state.renewal_hold
    renew_held(%{state | renewal_hold: %{hold | events: [event | hold.events]}})
  end

  # Flow control and send acknowledgements are the request side's.
  defp hold_event(state, event) when event in [:flow_paused, :flow_resumed],
    do: handle_outbound_event(state, event)

  defp hold_event(state, {:data_sent, _nbytes} = event), do: handle_outbound_event(state, event)

  # The stream ended otherwise (a reset, a send error): the 401's events go
  # on as they came, then this one.
  defp hold_event(state, event) do
    state
    |> release_held()
    |> handle_outbound_event(event)
  end

  # The 401 is larger than a hold: it goes on as it came, without a
  # renewal.
  defp renewal_hold_exceeded(state) do
    AuthRenewal.not_resent(
      state.tenant_id,
      state.auth_renewal,
      "its body is over #{AuthRenewal.hold_bytes()} bytes; the client gets the 401 unrenewed"
    )

    release_held(%{state | auth_renewal_outcome: :failed})
  end

  # The whole 401 is in hand: renew the token and send the request again on
  # a new stream, or pass the 401 on.
  defp renew_held(state) do
    trace_id = state.trace_id

    with {:ok, headers, directive} <-
           AuthRenewal.renew(state.tenant_id, state.auth_renewal, state.decoded_h2_headers,
             trace_id: trace_id
           ),
         {:ok, state} <- resend_renewed(state, headers, directive) do
      state
    else
      _failed -> release_held(%{state | auth_renewal_outcome: :failed})
    end
  end

  defp resend_renewed(state, headers, directive) do
    {_size, parts} = state.renewal_body
    body = IO.iodata_to_binary(parts)
    end_stream_on_headers? = body == <<>>

    with {:ok, handle} <-
           acquire_and_open_stream(
             state.tenant_id,
             state.host,
             state.port,
             state.scheme,
             state.connect_timeout,
             headers,
             end_stream_on_headers?,
             state.holder_trust,
             state.deadline
           ),
         :ok <- send_renewed_body(handle, body, state.deadline) do
      AuthRenewal.resent(state.tenant_id, state.auth_renewal)

      {:ok,
       %{
         state
         | stream_handle: handle,
           decoded_h2_headers: headers,
           end_stream_on_headers?: end_stream_on_headers?,
           auth_renewal: Map.get(directive, AuthRenewal.key()),
           renewal_hold: nil,
           auth_renewal_outcome: :renewed
       }}
    else
      {:error, reason} = error ->
        AuthRenewal.not_resent(
          state.tenant_id,
          state.auth_renewal,
          "the request could not be sent again with the renewed token (#{inspect(reason)}); " <>
            "the client gets the 401"
        )

        error
    end
  end

  defp send_renewed_body(_handle, <<>>, _deadline), do: :ok

  defp send_renewed_body(handle, body, deadline) do
    case H2ConnectionHolder.send_data(handle, body, true, send_timeout(deadline)) do
      :ok ->
        :ok

      {:error, _reason} = error ->
        _ = H2ConnectionHolder.reset_stream(handle, @h2_cancel)
        error
    end
  end

  # The held events go through as if they had just arrived.
  defp release_held(%{renewal_hold: %{events: events}} = state) do
    events
    |> Enum.reverse()
    |> Enum.reduce(%{state | renewal_hold: nil}, &handle_outbound_event(&2, &1))
  end

  # The holder delivers the upstream's trailers as an end-of-stream HEADERS
  # without `:status` after the head: they are the trailers, not a second
  # head (which would write a new status line into the body).
  defp handle_outbound_event(%{response_h2_headers: [_ | _]} = state, {:headers, decoded, true})
       when is_list(decoded) do
    if List.keymember?(decoded, ":status", 0),
      do: handle_response_head_event(state, decoded, true),
      else: handle_outbound_event(state, {:trailers, decoded})
  end

  defp handle_outbound_event(state, {:headers, decoded_h2_headers, end_stream?}),
    do: handle_response_head_event(state, decoded_h2_headers, end_stream?)

  defp handle_outbound_event(%{spy_buffer: %{}} = state, {:data, bytes, end_stream?}) do
    handle_spy_buffer_data(state, bytes, end_stream?)
  end

  defp handle_outbound_event(state, {:data, bytes, end_stream?}) do
    case compute_data_send_result(state, bytes) do
      {:error, reason} ->
        # Client closed mid-download: stop forwarding the rest of the body and
        # finalize now rather than streaming megabytes into a dead socket. No
        # ack — abort_inbound_closed RSTs the stream and the holder folds the
        # unacked bytes into its connection accounting on release.
        abort_inbound_closed(state, reason)

      {:protocol_violation, reason} ->
        # Do NOT ack: the bytes were never delivered to the inbound client.
        do_abort_stream(state, {:protocol_violation, reason})

      _ok ->
        ack_and_advance_outbound_data(state, bytes, end_stream?)
    end
  end

  defp handle_outbound_event(%{spy_buffer: %{}} = state, {:trailers, decoded_trailers}) do
    # Upstream sent trailers (a trailing HEADERS frame) while a body-assertion
    # spy is still buffering the response head + body. Without this guard the
    # head sits unsent in `spy_buffer` forever and the inbound H1 client hangs.
    # Treat the trailers as end-of-body: flush the buffered response (head +
    # body + spy headers + chunked terminator) via the existing end_stream leg.
    # H1 chunked trailers from the buffered path are dropped — consistent with
    # the non-chunked trailer-drop below; the re-framed chunked body already
    # carries its own terminator.
    state = handle_spy_buffer_data(state, <<>>, true)
    %{state | response_h2_trailers: decoded_trailers}
  end

  defp handle_outbound_event(state, {:trailers, decoded_trailers}) do
    state = %{state | response_h2_trailers: decoded_trailers}

    case state.response_framing do
      :chunked ->
        h1_trailers = TrailerTranslator.h2_trailers_to_chunked(decoded_trailers)
        # Route the terminator+trailers write result through finalize_after_
        # terminator/2 so a failed write (client closed mid-stream) records the
        # exchange as inbound-closed rather than a clean completion — same as
        # the {:data} end-stream path.
        finalize_after_terminator(state, maybe_send_chunked_terminator(state, h1_trailers))

      :close ->
        # Close-delimited for an HTTP/1.0 client, which has no trailers
        # (`http10_client?/1`): dropped from the wire, kept for the recording.
        finalize_after_terminator(state, :ok)

      _ ->
        # The response head is already on the wire framed as content-length/
        # no-body, so we can't retroactively switch to chunked to carry these.
        # They survive in `response_h2_trailers` for the recording, but the H1
        # client never sees them — warn so a missing `grpc-status`/`grpc-message`
        # (or other semantic trailer) is diagnosable rather than silent.
        Logger.warning(
          "[H1ToH2Translator] H2 response trailers received but framing is " <>
            "#{inspect(state.response_framing)}; trailers dropped (HTTP/1.1 " <>
            "cannot convey trailers without chunked encoding)"
        )

        # A trailing HEADERS frame can terminate a content-length response with
        # no END_STREAM DATA frame. The length check only runs on the {:data,
        # end_stream} path, so without this a SHORT content-length body would be
        # marked complete and the inbound H1 connection kept alive for reuse —
        # a response-smuggling desync. Verify + force-close on mismatch (a no-op
        # `:ok` for :no_body framing, which has nothing to check).
        complete_or_close_content_length(state, maybe_send_chunked_terminator(state, nil))
    end
  end

  defp handle_outbound_event(state, {:rst_stream, @h2_refused_stream = code}) do
    # REFUSED_STREAM — either the holder's synthetic reset for a stream a
    # GOAWAY refused, or a genuine upstream RST_STREAM(REFUSED_STREAM). Both
    # mean the request was refused BEFORE any processing (RFC 7540 §8.1.4:
    # safe to retry, even for non-idempotent methods). Retry once on a fresh
    # holder when the full request is still in hand; otherwise fall through
    # to the plain abort handling.
    case try_refused_stream_retry(state) do
      {:ok, state} ->
        state

      :not_retryable ->
        handle_rst_stream_abort(state, code)
    end
  end

  defp handle_outbound_event(state, {:rst_stream, code}) do
    handle_rst_stream_abort(state, code)
  end

  # Async request-DATA send failure (`send_data_async/3` in
  # `forward_request_body/3`). The holder has ALREADY sent RST_STREAM and
  # released the stream slot before emitting this event (see its
  # `send_data_async` doc), so no `reset_stream/2` here — otherwise mirror
  # the sync error leg: log and drive both directions to finalize so the
  # failure surfaces now. Without this clause the catch-all below would
  # swallow the event and the failure would degrade to a `recv_timeout_ms`
  # (default 60s) idle timeout while holding the inbound socket.
  defp handle_outbound_event(state, {:send_error, reason}) do
    Logger.error("[H1ToH2Translator] outbound async send_data failed: #{inspect(reason)}")

    %{
      state
      | request_done?: true,
        response_done?: true,
        finalize_reason: state.finalize_reason || {:send_error, reason}
    }
  end

  # T045: upload backpressure. The inbound-side owner (the H1PoolForwarder)
  # suspends its reads of the client socket on `:flow_paused` and takes them
  # up again on `:flow_resumed`. Two conditions pause it, and it is told only
  # when the combination changes:
  #
  #   * the holder's send window for this stream ran out (`:flow_paused` /
  #     `:flow_resumed` from the holder) — an upstream throttling with H2
  #     flow control;
  #   * more than `@upload_in_flight_high` bytes are cast to the holder and
  #     not yet reported written (`{:data_sent, n}`) — an upstream that leaves
  #     its H2 windows open but does not read its TCP socket. The holder then
  #     blocks in `send` and never raises `:flow_paused`, and the casts wait
  #     in its mailbox, which none of its own caps can see.
  defp handle_outbound_event(state, :flow_paused),
    do: sync_owner_pause(%{state | holder_paused?: true})

  defp handle_outbound_event(state, :flow_resumed),
    do: sync_owner_pause(%{state | holder_paused?: false})

  # Clamped at zero: the final chunk goes out on the synchronous `send_data`
  # and is reported written without ever having been counted.
  defp handle_outbound_event(state, {:data_sent, nbytes}) do
    in_flight = max(state.upload_in_flight - nbytes, 0)
    resumed? = state.in_flight_paused? and in_flight <= state.upload_marks.low

    sync_owner_pause(%{
      state
      | upload_in_flight: in_flight,
        in_flight_paused?: state.in_flight_paused? and not resumed?
    })
  end

  defp handle_outbound_event(state, _other), do: state

  defp handle_response_head_event(state, decoded_h2_headers, end_stream?) do
    {status, h1_headers} = HeaderTranslator.response_h2_to_h1(decoded_h2_headers)

    if status in 100..199 and end_stream? do
      # RFC 9113 §8.1: an interim (1xx) HEADERS frame must not carry
      # END_STREAM. Falling through would write the 1xx head, leave
      # `response_status` nil, and finalize as `:complete` — skipping the
      # keep-alive veto while the forwarder waits for a next request the
      # client (told `Connection: close` by the fallback 502) never sends.
      Logger.warning(
        "[H1ToH2Translator] interim #{status} HEADERS with END_STREAM; aborting stream"
      )

      do_abort_stream(state, {:protocol_violation, :interim_response_with_end_stream})
    else
      do_handle_response_headers(state, decoded_h2_headers, status, h1_headers, end_stream?)
    end
  end

  defp track_upload_in_flight(state, nbytes) do
    in_flight = state.upload_in_flight + nbytes

    sync_owner_pause(%{
      state
      | upload_in_flight: in_flight,
        in_flight_paused?: state.in_flight_paused? or in_flight >= state.upload_marks.high
    })
  end

  # The holder reads the same `:h2_max_pending_send_per_stream` setting.
  defp upload_marks do
    high = min(@upload_in_flight_high, div(H2HolderCodec.max_pending_send_per_stream(), 4))
    %{high: high, low: div(high, 4)}
  end

  defp sync_owner_pause(state) do
    paused? = state.holder_paused? or state.in_flight_paused?

    if paused? == state.owner_paused? do
      state
    else
      event = if paused?, do: :flow_paused, else: :flow_resumed
      send(state.owner_pid, {:h1_to_h2_translator, state.ref, event})
      %{state | owner_paused?: paused?}
    end
  end

  defp handle_rst_stream_abort(state, code) do
    # Log the upstream RST_STREAM code — without it, abort patterns
    # (ENHANCE_YOUR_CALM rate-limiting, CANCEL, INTERNAL_ERROR) are invisible
    # when diagnosing truncated/empty bridged responses.
    Logger.warning(
      "[H1ToH2Translator] upstream RST_STREAM received: 0x#{Integer.to_string(code, 16)}"
    )

    # Carry the RST code into the finalize reason — otherwise the loop guard
    # falls back to `:complete` and the recorded exchange shows a clean
    # completion for what was actually an upstream abort.
    %{
      state
      | response_done?: true,
        request_done?: true,
        finalize_reason: state.finalize_reason || {:rst_stream, code}
    }
  end

  # Frame + write one outbound DATA chunk according to the decided response
  # framing. Returns the raw `inbound_send/2` result, `:ok` (nothing to write),
  # or a `{:protocol_violation, _}` tuple the caller turns into a stream abort.
  defp compute_data_send_result(state, bytes) do
    case state.response_framing do
      :chunked when byte_size(bytes) > 0 ->
        size_hex = Integer.to_string(byte_size(bytes), 16)
        inbound_send(state, [size_hex, "\r\n", bytes, "\r\n"])

      :close when byte_size(bytes) > 0 ->
        inbound_send(state, bytes)

      :content_length when byte_size(bytes) > 0 ->
        # Running-total bound, mirroring the request-side check in
        # `H2ToH1Translator.loop_request_body/8`: once the upstream exceeds
        # its own declared Content-Length, refuse the whole chunk instead
        # of forwarding bytes the client would read as the next response's
        # head (client-side response smuggling). The end-of-stream
        # `verify_response_content_length/1` can only veto reuse — it
        # cannot recall bytes already delivered.
        expected = state.response_content_length
        total = state.response_body_size + byte_size(bytes)

        if is_integer(expected) and total > expected do
          Logger.warning(
            "[H1ToH2Translator] response DATA exceeds declared content-length " <>
              "(#{total} > #{expected}); aborting stream"
          )

          {:protocol_violation, {:response_content_length_overflow, expected, total}}
        else
          inbound_send(state, bytes)
        end

      :unset when byte_size(bytes) > 0 ->
        # DATA before HEADERS — an upstream H2 protocol violation. The bytes
        # cannot be framed (no response head decided yet), so they can never
        # reach the inbound client. Abort the stream rather than dropping the
        # bytes and crediting flow control for them: acking undeliverable
        # bytes inflates the shared holder's connection window, letting the
        # upstream outrun the inbound drain across all streams on the holder.
        Logger.warning(
          "[H1ToH2Translator] DATA before HEADERS; aborting stream " <>
            "(#{byte_size(bytes)} bytes undeliverable)"
        )

        {:protocol_violation, :data_before_headers}

      :no_body when byte_size(bytes) > 0 ->
        # DATA on a stream we framed as bodyless (HEAD / 204 / 304 / 1xx). A
        # conformant upstream sets END_STREAM on such HEADERS; a non-conformant
        # one sending DATA here would otherwise hit the `_ -> :ok` ack path,
        # crediting flow control for bytes never written to the inbound socket
        # (same window-inflation pathology as the `:unset` leg).
        Logger.warning(
          "[H1ToH2Translator] DATA on :no_body stream; aborting " <>
            "(#{byte_size(bytes)} bytes undeliverable)"
        )

        {:protocol_violation, :data_on_no_body_stream}

      _ ->
        :ok
    end
  end

  # Chunk delivered (or deliberately dropped): ack so the holder's
  # WINDOW_UPDATE crediting advances — the synchronous send above ties the
  # upstream send rate to the inbound drain rate — then advance recording and
  # finalize on END_STREAM.
  defp ack_and_advance_outbound_data(state, bytes, end_stream?) do
    ack_upstream_recv(state, byte_size(bytes))

    state =
      state
      |> capture_for_recording(bytes)
      |> Map.update!(:response_body_size, &(&1 + byte_size(bytes)))

    if end_stream? do
      complete_or_close_content_length(state, maybe_send_chunked_terminator(state, nil))
    else
      state
    end
  end

  defp do_handle_response_headers(state, decoded_h2_headers, status, h1_headers, end_stream?) do
    upstream_h1_headers = h1_headers
    upstream_status = status
    {h1_headers, state} = maybe_apply_response_transformations(state, status, h1_headers)
    status = written_status(state, status)
    state = %{state | response_h2_headers: decoded_h2_headers}
    state = stamp_server_timing_head(state)
    state = open_cache_fill(state, upstream_status, upstream_h1_headers)

    case PipelineHook.stop(state.exchange) do
      nil ->
        handle_transformed_response_headers(state, status, h1_headers, end_stream?)

      stop ->
        answer_in_place(state, upstream_status, upstream_h1_headers, stop)
    end
  end

  # The status a response step wrote (`response_status` location), when
  # the body the upstream announced can still follow it: a write that
  # would turn a response with a body into one without (a 1xx, 204 or
  # 304), or the reverse, keeps the upstream's.
  defp written_status(state, status) do
    written = ResponsePipelineTransforms.status(state.exchange, status)

    cond do
      written == status ->
        status

      bodiless_status?(written) == bodiless_status?(status) ->
        written

      true ->
        Logger.warning(
          "[H1ToH2Translator] a pipeline step set status #{written} on a #{status} " <>
            "response; kept #{status}: the body framing cannot change"
        )

        status
    end
  end

  defp bodiless_status?(status), do: status in 100..199 or status in [204, 304]

  # A response step (head phase) or a response body step answered or
  # failed before the head went to the client: the answer goes out in
  # place of the upstream's response, the upstream stream is cancelled,
  # and the inbound connection closes after it (the request side may still
  # hold body bytes). The summary carries the stop and the upstream's
  # status for the owner's recording.
  defp answer_in_place(state, upstream_status, upstream_h1_headers, stop) do
    {_kind, answer} = LocalAnswer.for_stop(stop)
    {method, _target, _version} = state.request_line

    body =
      if String.upcase(method) == "HEAD" or answer.status in 100..199 or
           answer.status in [204, 304],
         do: <<>>,
         else: answer.body

    headers =
      answer.headers
      |> Enum.map(fn {k, v} -> {HeaderUtils.entering_name(to_string(k)), to_string(v)} end)
      |> Enum.reject(fn {k, _v} -> k in ["content-length", "transfer-encoding", "connection"] end)

    # The spy the request carries is scored on the answer, not on the
    # upstream's response it replaces; the recording keeps the answer's head.
    spy_body =
      if SpyInjection.assertions_touch_body?(state.spy_info) and
           byte_size(body) <= SpyInjection.body_cap(state.tenant_id),
         do: body,
         else: <<>>

    {wire_headers, state} =
      evaluate_buffered_spy(
        state,
        %{status: answer.status, h1_headers: headers},
        headers,
        spy_body
      )

    sent_headers =
      put_answer_fields(wire_headers, state, answer.status) ++
        [{"content-length", Integer.to_string(byte_size(body))}, {"connection", "close"}]

    if state.stream_handle, do: H2ConnectionHolder.reset_stream(state.stream_handle, @h2_cancel)

    payload = [
      "HTTP/1.1 #{answer.status} #{reason_phrase(answer.status)}\r\n",
      serialize_h1_headers(sent_headers),
      "\r\n",
      body
    ]

    state = %{
      state
      | response_status: answer.status,
        response_h1_headers: headers,
        response_sent_headers: [
          {"content-length", Integer.to_string(byte_size(body))},
          {"connection", "close"}
        ],
        response_original_h1_headers: state.response_original_h1_headers || upstream_h1_headers,
        response_body_size: byte_size(body),
        recording_buffer: %{state.recording_buffer | bytes: [body], size: byte_size(body)},
        spy_buffer: nil,
        response_done?: true,
        request_done?: true,
        pipeline_stop: stop,
        upstream_status: upstream_status
    }

    case log_inbound_send(state, IO.iodata_to_binary(payload), "pipeline answer") do
      :ok ->
        state

      {:error, reason} ->
        %{state | inbound_closed?: true, finalize_reason: {:inbound_closed, reason}}
    end
  end

  defp handle_transformed_response_headers(state, status, h1_headers, end_stream?) do
    state = response_body_rewrite(state, status, h1_headers, end_stream?)

    case PipelineHook.stop(state.exchange) do
      nil -> hold_or_emit_response_head(state, status, h1_headers, end_stream?)
      # A step that requires the body failed because it could not be held.
      stop -> answer_in_place(state, status, h1_headers, stop)
    end
  end

  defp response_hold(%{response_hold: %{} = hold}), do: hold

  defp response_hold(state),
    do:
      BodyRewrite.hold_cap(
        state.response_rewrite,
        :response,
        SpyInjection.body_cap(state.tenant_id)
      )

  defp hold_or_emit_response_head(state, status, h1_headers, end_stream?) do
    if state.response_rewrite != [] or spy_needs_body_buffering?(state, status, end_stream?) do
      # Body-assertion spy on a body-bearing response: hold the head, accumulate
      # DATA up to the per-tenant cap, then emit head + buffered body + spy
      # headers in one write (or fall back to overflow-passthrough). Mirrors
      # `H1PoolForwarder.recv_spy_buffered_body/6`. `response_status` is set
      # now so the `:exchange_done` summary still carries the real status even
      # if the response aborts before the body completes. The cap is the
      # tenant's, raised to the largest body limit of the response-body
      # pipelines (`BodyRewrite.hold_cap/3`); the spy shares the buffer.
      hold = response_hold(state)

      %{
        state
        | spy_buffer: %{
            buf: [],
            size: 0,
            # Unlimited only when it spools (`BodyRewrite.cap_bytes/1`).
            cap: BodyRewrite.cap_bytes(hold),
            hold: hold,
            status: status,
            h1_headers: h1_headers,
            head_sent?: false,
            # A body the pipelines hold spools (`Proxy.BodySpool`); `buf`
            # is then unused.
            spool: response_spool(state, hold),
            skip_reason: nil
          },
          response_status: status
      }
    else
      emit_response_head_immediately(state, status, h1_headers, end_stream?)
    end
  end

  # Direct-emit path (URL/header-only spies and the no-spy case). Builds
  # framing per the current rules and appends `alternera-test-*` lines
  # when a spy matched but body assertions aren't present (or the response
  # has no body to assert on, e.g. 204/304/HEAD).
  defp emit_response_head_immediately(state, status, h1_headers, end_stream?) do
    {method, _target, _version} = state.request_line
    # Upcase to match `spy_needs_body_buffering?/3`'s HEAD check — keep the two
    # HEAD gates consistent so a lowercase `head` can't buffer-exclude on one
    # path while framing as chunked on the other. `decide_response_framing`
    # also returns a sanitized header list (duplicate/malformed Content-Length
    # deduped/re-framed) so those never reach the H1 client's wire.
    {framing, h1_headers} =
      decide_response_framing(status, String.upcase(method), h1_headers, end_stream?)

    {framing, h1_headers} = close_delimited_for_http10(state, framing, h1_headers)

    response_line = "HTTP/1.1 #{status} #{reason_phrase(status)}\r\n"

    # A chunked framing the list did not declare is written on the head
    # and kept for the recording (`response_sent_headers`); a declared
    # one, or a Content-Length, is in the list already.
    {h1_headers_out, sent_headers} =
      case framing do
        :no_body ->
          {h1_headers, nil}

        :content_length ->
          {h1_headers, nil}

        :close ->
          added = {"connection", "close"}
          {h1_headers ++ [added], [added]}

        :chunked ->
          if Enum.any?(h1_headers, fn {k, _} -> HeaderUtils.lower?(k, "transfer-encoding") end) do
            {h1_headers, nil}
          else
            added = {"transfer-encoding", "chunked"}
            {h1_headers ++ [added], [added]}
          end
      end

    {h1_headers_out, state} =
      maybe_inject_bridge_spy_headers(state, status, h1_headers_out)

    h1_headers_out =
      state |> put_server_timing(status, h1_headers_out) |> put_answer_fields(state, status)

    head_iodata = [response_line, serialize_h1_headers(h1_headers_out), "\r\n"]

    # `inbound_send/2` → `:gen_tcp.send/2` / `:ssl.send/2` accept iodata
    # natively; flattening to a binary here would copy the whole head for no
    # reason (cf. the chunked-data path which sends iodata directly).
    case inbound_send(state, head_iodata) do
      {:error, reason} ->
        # Client closed before we could deliver the response head — it
        # received nothing. Abort instead of forwarding body bytes into a
        # dead socket and recording the exchange as a success. We leave
        # `response_status` unset so `finalize/2` records the conventional
        # 502 (same as other pre-response aborts).
        abort_inbound_closed(state, reason)

      _ok ->
        # 1xx interim responses keep `response_status` nil: a head was sent,
        # but not the FINAL one. If the upstream drops between the 1xx and
        # the real response, `finalize/2`'s `is_nil(response_status)` guard
        # must still fire so the client gets a `502` after its
        # `100 Continue` instead of a bare FIN, and the recorded exchange
        # shows 502 rather than a misleading interim 100.
        final_status = if status in 100..199, do: state.response_status, else: status

        state = %{
          state
          | response_framing: framing,
            response_sent_headers: sent_headers,
            response_status: final_status,
            response_content_length: declared_content_length(framing, h1_headers)
        }

        if end_stream? do
          complete_or_close_content_length(state, maybe_send_chunked_terminator(state, nil))
        else
          state
        end
    end
  end

  # RFC 9112 §6.1: a server MUST NOT send Transfer-Encoding in a response to
  # an HTTP/1.0 request; such a client cannot parse chunked (§7.1). A body
  # whose length the head does not declare goes to one close-delimited
  # (§6.3 rule 8, framing `:close`): no framing header, `Connection: close`,
  # the DATA written as it comes, no terminator, trailers dropped (§7.1.2;
  # the recording keeps them), and the connection closed after the last byte
  # (`finalize/2`). A body in hand goes with its Content-Length. D-11
  # (CONFORMANCE_FINDINGS F38); `H1PoolForwarder.http10_client?/1` is the
  # same rule on the H1 upstream path.
  defp http10_client?(%{request_line: {_method, _target, "HTTP/1.0"}}), do: true
  defp http10_client?(_state), do: false

  defp close_delimited_for_http10(state, :chunked, h1_headers) do
    if http10_client?(state) do
      {:close,
       Enum.reject(h1_headers, fn {k, _} ->
         HeaderUtils.lower_in?(k, ["transfer-encoding", "connection", "keep-alive"])
       end)}
    else
      {:chunked, h1_headers}
    end
  end

  defp close_delimited_for_http10(_state, framing, h1_headers), do: {framing, h1_headers}

  # Content-Length framing only: the last transfer-coding is self-delimiting for
  # :chunked, so only :content_length needs the actual body byte count checked
  # against the upstream's declared length. A mismatch (over- or under-delivery)
  # means the inbound H1 connection is now framed wrong; force it closed so the
  # client never reads the next response's bytes as this body's tail.
  defp complete_or_close_content_length(state, terminator_result) do
    case verify_response_content_length(state) do
      :ok ->
        finalize_after_terminator(state, terminator_result)

      {:error, reason} ->
        Logger.warning("[H1ToH2Translator] response #{inspect(reason)}; forcing inbound close")

        %{state | response_done?: true, request_done?: true, finalize_reason: reason}
    end
  end

  defp verify_response_content_length(%{
         response_framing: :content_length,
         response_content_length: expected,
         response_body_size: actual
       })
       when is_integer(expected) and actual != expected do
    {:error, {:response_content_length_mismatch, expected, actual}}
  end

  defp verify_response_content_length(_state), do: :ok

  defp declared_content_length(:content_length, h1_headers) do
    case Enum.find(h1_headers, fn {k, _} -> HeaderUtils.lower?(k, "content-length") end) do
      {_k, v} ->
        case Integer.parse(String.trim(v)) do
          {n, ""} when n >= 0 -> n
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp declared_content_length(_framing, _h1_headers), do: nil

  # Inbound socket closed mid-exchange: stop forwarding, release the upstream
  # H2 stream, and drive the loop to finalize with a non-`:complete` reason so
  # the failure is never buried as a recorded success.
  defp abort_inbound_closed(state, reason) do
    Logger.warning(
      "[H1ToH2Translator] inbound send failed (#{inspect(reason)}); aborting exchange"
    )

    do_abort_stream(state, {:inbound_closed, reason})
  end

  # Reset the outbound H2 stream and drive the loop to a non-`:complete`
  # finalize. Shared by the inbound-closed and protocol-violation abort paths.
  defp do_abort_stream(state, finalize_reason) do
    _ = H2ConnectionHolder.reset_stream(state.stream_handle, @h2_cancel)

    %{
      state
      | inbound_closed?: true,
        response_done?: true,
        request_done?: true,
        spy_buffer: nil,
        finalize_reason: finalize_reason
    }
  end

  # Returns `:ok` or `{:error, reason}` so the caller can mark the exchange as
  # inbound-closed rather than recording a clean `:complete` when the final
  # terminator write fails (client closed after the body but before the 0-chunk).
  defp maybe_send_chunked_terminator(%{response_framing: :chunked} = state, nil) do
    log_inbound_send(state, "0\r\n\r\n", "chunked terminator")
  end

  defp maybe_send_chunked_terminator(%{response_framing: :chunked} = state, h1_trailers)
       when is_list(h1_trailers) do
    iodata = ["0\r\n", serialize_h1_headers(h1_trailers), "\r\n"]
    log_inbound_send(state, IO.iodata_to_binary(iodata), "chunked trailers terminator")
  end

  defp maybe_send_chunked_terminator(_state, _), do: :ok

  # Finalize after a terminator send: if the write failed the client closed, so
  # record the exchange as inbound-closed instead of a clean completion.
  defp finalize_after_terminator(state, :ok), do: %{state | response_done?: true}

  defp finalize_after_terminator(state, {:error, reason}) do
    %{
      state
      | response_done?: true,
        request_done?: true,
        inbound_closed?: true,
        finalize_reason: {:inbound_closed, reason}
    }
  end

  ## ── response-header rule transformations (FR-020 bridge parity) ───────

  # When the request's matched rules carry response-side transformations,
  # apply them to the decoded H1 header list BEFORE framing / spy
  # injection / serialization. Mirrors
  # `H1PoolForwarder.maybe_apply_response_transformations/4`. The
  # transformed list is also stashed on state for `finalize/2` to
  # forward to the recording.
  defp maybe_apply_response_transformations(%{applied_pipelines: []} = state, _status, h1_headers) do
    {h1_headers, state}
  end

  # An interim (1xx) head goes out as the upstream sent it, as the H1
  # forwarder and the holder codec forward one: the steps transform the
  # final response, and running them here would put the interim head's
  # headers on record as the original response.
  defp maybe_apply_response_transformations(state, status, h1_headers)
       when status in 100..199 do
    {h1_headers, state}
  end

  defp maybe_apply_response_transformations(state, status, h1_headers) do
    # Duplicate- and casing-preserving application lives in
    # `ResponsePipelineTransforms` (extracted from here) so the H1→H1 path
    # and the holder codec share the exact same semantics — see that
    # module for the first-wins map + adopt-only-changed-keys rationale
    # (`Set-Cookie` is the victim of a naive list→map→list collapse). It
    # also keeps the response head for the exchange when a step uses one.
    # The upstream connection's key exchange, for a `key_exchange` condition
    # on the upstream in the response phases (the holder's, on the handle).
    exchange =
      ResponsePipelineTransforms.with_upstream_key_exchange(
        state.exchange,
        upstream_key_exchange(state.stream_handle)
      )

    {new_headers, outcomes, exchange} =
      ResponsePipelineTransforms.apply_recorded(
        h1_headers,
        state.applied_pipelines,
        exchange,
        status
      )

    state = %{state | exchange: exchange}

    if PipelineHook.needs_phase?(state.applied_pipelines, :response) do
      state = %{state | response_h1_headers: new_headers, response_step_outcomes: outcomes}

      # The upstream's headers ride home for the recording when a step
      # changed them (`Proxy.OriginalResponse`).
      state =
        if new_headers == h1_headers,
          do: state,
          else: %{state | response_original_h1_headers: h1_headers}

      {new_headers, state}
    else
      {h1_headers, state}
    end
  end

  ## ── spy injection (T103 bridge parity with H1→H1) ──────────────────────

  # Direct-emit injection path (URL/header-only assertions). Body assertions
  # are routed to the buffering path BEFORE this is called, so reaching this
  # function with a body-touching spy means the response has no body to
  # assert on (HEAD / 204 / 304 / end_stream-on-headers); eval against `<<>>`
  # is correct in that case.
  #
  # The spy evaluates the head the client receives: the pipelines' response
  # steps have already run on `h1_headers_out`.
  defp maybe_inject_bridge_spy_headers(%{spy_info: nil} = state, _status, h1_headers_out) do
    {h1_headers_out, state}
  end

  defp maybe_inject_bridge_spy_headers(state, status, h1_headers_out) do
    spy_info = state.spy_info

    {spy_status, assertion_results} =
      SpyInjection.evaluate(spy_info, headers_for_eval(h1_headers_out, status), 0, <<>>)

    emit_evaluated_telemetry(state, spy_info)

    {SpyInjection.finalize_response_headers(
       h1_headers_out,
       spy_info,
       spy_status,
       assertion_results,
       state.request_seq
     ), stash_spy_result(state, spy_info, spy_status, assertion_results)}
  end

  defp server_timing_sent(nil), do: nil

  defp server_timing_sent(timing),
    do: Map.put(timing, :sent_mono, System.monotonic_time(:microsecond))

  defp stamp_server_timing_head(%{server_timing: %{} = timing} = state) do
    if Map.has_key?(timing, :head_mono),
      do: state,
      else: %{
        state
        | server_timing: Map.put(timing, :head_mono, System.monotonic_time(:microsecond))
      }
  end

  defp stamp_server_timing_head(state), do: state

  # A reverse site's `Server-Timing` on a final response head, after any the
  # upstream sent; wire only, like the spy headers.
  defp put_server_timing(%{server_timing: %{} = timing}, status, headers)
       when is_integer(status) and status >= 200 do
    now = System.monotonic_time(:microsecond)

    value =
      ReverseHeaders.server_timing(%{
        total_us: timing[:started_mono] && now - timing.started_mono,
        pipeline_us: timing[:pipeline_us],
        upstream_us: timing[:sent_mono] && (timing[:head_mono] || now) - timing.sent_mono
      })

    if value, do: headers ++ [{"server-timing", value}], else: headers
  end

  defp put_server_timing(_state, _status, headers), do: headers

  # What the proxy writes on a final head in place of the upstream's own:
  # the client's RateLimit fields and a draft call's
  # (`DraftCall.answer_fields/1`). The translation dropped an upstream's own
  # `Alternera-Ran` already (`HeaderTranslator`).
  defp put_answer_fields(headers, %{answer_fields: [_ | _] = fields}, status)
       when status >= 200 do
    names = DraftCall.replaced(fields)
    Enum.reject(headers, &HeaderUtils.lower_in?(elem(&1, 0), names)) ++ fields
  end

  defp put_answer_fields(headers, _state, _status), do: headers

  # True when the spy needs the response body buffered before evaluation:
  # body assertion(s) present AND the response actually carries a body.
  # Mirrors `H1PoolForwarder.spy_needs_response_body?/4`.
  defp spy_needs_body_buffering?(%{spy_info: nil}, _status, _end?), do: false

  defp spy_needs_body_buffering?(_state, _status, true), do: false

  # 1xx interim responses (e.g. 103 Early Hints) carry no body and arrive with
  # end_stream?: false. Without this guard a spy with body assertions would
  # buffer the 1xx head instead of emitting it — silently swallowing the interim
  # response. They flow straight to `emit_response_head_immediately/5`, which
  # already forwards 1xx correctly and keeps `response_status` nil.
  defp spy_needs_body_buffering?(_state, status, _end?) when status in 100..199, do: false

  defp spy_needs_body_buffering?(_state, status, _end?) when status in [204, 304], do: false

  defp spy_needs_body_buffering?(state, _status, _end?) do
    {method, _target, _version} = state.request_line
    String.upcase(method) != "HEAD" and SpyInjection.assertions_touch_body?(state.spy_info)
  end

  # Per-DATA-frame handler while `state.spy_buffer` holds an unfinished body
  # eval. Three legs, matching `H1PoolForwarder.spy_collect_chunk/8`:
  #
  #   * `head_sent?: true` — already overflowed and emitted head + spy lines;
  #     stream the tail as chunks (and terminate on `end_stream?`).
  #   * over-cap — evaluate against `<<>>`, emit `:body_truncated` telemetry,
  #     send chunked head + buffered + current bytes, switch to passthrough.
  #   * under-cap — accumulate. On `end_stream?` evaluate against the full
  #     buffered body and send head + chunked body + terminator in one write.
  # A buffered-head/body flush is a single multi-part write; if any part
  # fails because the client closed, the inner legs `throw` and we abort
  # the whole exchange rather than leaving a half-written response.
  defp handle_spy_buffer_data(state, bytes, end_stream?) do
    do_handle_spy_buffer_data(state, bytes, end_stream?)
  catch
    # The thrower passes the state to abort with: each throwing send is fed an
    # already-enriched state (evaluated spy_result + framing + size), so an
    # inbound close mid-flush still records the spy execution and framing
    # rather than the pre-flush snapshot the outer binding would carry.
    {:inbound_closed, reason, st} -> abort_inbound_closed(st, reason)
  end

  # Send the final chunked terminator; on a write failure the client closed
  # mid-response, so `throw` to the `handle_spy_buffer_data` catch which routes
  # to `abort_inbound_closed/2` (matches the head-send failure handling).
  defp send_terminator_or_abort(%{response_framing: :close}), do: :ok

  defp send_terminator_or_abort(state) do
    case inbound_send(state, "0\r\n\r\n") do
      {:error, reason} -> throw({:inbound_closed, reason, state})
      _ok -> :ok
    end
  end

  defp response_spool(%{response_rewrite: [_ | _]}, %{spool: opts}) when is_list(opts),
    do: BodySpool.open(opts)

  defp response_spool(_state, _hold), do: nil

  defp do_handle_spy_buffer_data(state, bytes, end_stream?) do
    sb = state.spy_buffer
    new_size = sb.size + byte_size(bytes)

    cond do
      sb.head_sent? ->
        spy_stream_after_head(state, bytes, end_stream?, sb, new_size)

      new_size > sb.cap ->
        spy_flush_over_cap(state, bytes, end_stream?, sb, new_size)

      sb.spool != nil ->
        spool_spy_chunk(state, bytes, end_stream?, sb, new_size)

      end_stream? ->
        spy_flush_final(state, bytes, sb)

      true ->
        # Under-cap accumulation: mirror the chunk into `recording_buffer`
        # so the recording side captures it too. Without this, the
        # final-chunk leg (and the spy_buffer-overflow leg) would have to
        # re-walk `sb.buf` for recording — adds duplication, and overflow
        # bytes that arrived during buffering would be lost since `sb.buf`
        # is reset to `[]` on overflow.
        #
        # Ack on accumulation: the chunk is consumed into a buffer bounded
        # by `sb.cap`, so withholding credit buys no backpressure — and a
        # tenant `body_inspect_max_bytes` at or above the holder's 4 MiB
        # advertised windows would stall the upstream before the buffer
        # could ever fill/flush. Memory stays bounded by the cap.
        ack_upstream_recv(state, byte_size(bytes))
        state = capture_for_recording(state, bytes)
        %{state | spy_buffer: %{sb | buf: [bytes | sb.buf], size: new_size}}
    end
  end

  # A held body spooling: the chunk goes into the spool (and the recording,
  # as below), the final one closes it for the flush. A spool that fails at
  # the spill hands back every byte fed: they go out as they came, the
  # steps bypassed ("spool failed"); one that lost bytes ends the exchange
  # (the owner answers 502).
  defp spool_spy_chunk(state, bytes, end_stream?, sb, new_size) do
    case BodySpool.feed(sb.spool, bytes) do
      {:ok, spool} when end_stream? ->
        case BodySpool.to_body(spool) do
          {:ok, body} -> spy_flush_final(state, bytes, %{sb | spool: nil}, body)
          {:error, :spool_failed} -> exit({:shutdown, :spool_failed})
        end

      {:ok, spool} ->
        ack_upstream_recv(state, byte_size(bytes))
        state = capture_for_recording(state, bytes)
        %{state | spy_buffer: %{sb | spool: spool, size: new_size}}

      {:error, cause, recovered} when is_binary(recovered) ->
        held = byte_size(recovered) - byte_size(bytes)
        <<prefix::binary-size(^held), _::binary>> = recovered
        sb = %{sb | spool: nil, buf: [prefix], skip_reason: Unheld.spool(cause)}
        spy_flush_over_cap(state, bytes, end_stream?, sb, new_size)

      {:error, _cause, nil} ->
        exit({:shutdown, :spool_failed})
    end
  end

  # Head already sent: stream this chunk straight through as chunked body.
  defp spy_stream_after_head(state, bytes, end_stream?, sb, new_size) do
    send_chunk_or_abort(state, bytes)
    # Written to the inbound socket — ack so the holder keeps crediting.
    ack_upstream_recv(state, byte_size(bytes))

    state =
      state
      |> capture_for_recording(bytes)
      |> Map.update!(:response_body_size, &(&1 + byte_size(bytes)))

    if end_stream? do
      send_terminator_or_abort(state)
      %{state | response_done?: true, spy_buffer: nil}
    else
      %{state | spy_buffer: %{sb | size: new_size}}
    end
  end

  # Buffer overflowed the inspection cap (or its spool failed,
  # `sb.skip_reason`): evaluate the spy on the truncated body, flush head +
  # buffered prefix + current chunk, then switch to streaming for the rest
  # of the response.
  # The response steps run without the body first (`response_past_hold/2`);
  # a stop they leave (a refusal, a Validate step that fails, On error's
  # answer) is answered in place, the upstream stream reset
  # (`answer_in_place/4`); nothing was sent yet.
  defp spy_flush_over_cap(%{response_rewrite: [_ | _]} = state, bytes, end_stream?, sb, new_size) do
    state = response_past_hold(state, sb)

    case PipelineHook.stop(state.exchange) do
      nil ->
        bypass_over_cap(state, bytes, end_stream?, sb, new_size)

      stop ->
        if sb.spool, do: BodySpool.discard(sb.spool)

        state
        |> release_response_hold()
        |> answer_in_place(sb.status, sb.h1_headers, stop)
    end
  end

  defp spy_flush_over_cap(state, bytes, end_stream?, sb, new_size),
    do: bypass_over_cap(state, bytes, end_stream?, sb, new_size)

  # The response steps of a body past its hold: refused over a refusing
  # hold (`BodyRewrite.refused/5`), otherwise run without the body, where a
  # step that requires it (Validate) fails (`BodyRewrite.unheld/5`).
  defp response_past_hold(state, sb) do
    hold = Map.get(sb, :hold)

    case Map.get(sb, :skip_reason) do
      nil when is_map(hold) and hold.over_limit == :refuse ->
        refused_response(state, state.response_rewrite, hold, sb.h1_headers)

      skip_reason ->
        unheld = skip_reason || Unheld.over_hold(hold || sb.cap, :response)
        Logger.info("[H1ToH2Translator] response body not held: #{unheld.reason}")

        response_without_body(
          state,
          state.response_rewrite,
          unheld,
          sb.h1_headers,
          &BodyRewrite.unheld/5
        )
    end
  end

  defp bypass_over_cap(state, bytes, end_stream?, sb, new_size) do
    state = release_response_hold(state)
    if state.spy_info, do: emit_body_truncated_telemetry(state, new_size)

    {head_headers, state} = evaluate_buffered_spy(state, sb, sb.h1_headers, <<>>)
    framing = if http10_client?(state), do: :close, else: :chunked
    head = build_buffered_response_head(sb.status, head_headers, framing: framing)

    # Enrich BEFORE the multi-part flush so an inbound close mid-write aborts
    # with the evaluated spy result + chunked framing + the size we are
    # flushing — not the pre-flush snapshot. Each throwing send below is fed
    # this enriched `state`, so the `:inbound_closed` throw carries it to the
    # catch. `response_body_size` is set to `new_size` here (the bytes being
    # flushed); during buffering it stayed 0 with totals in `sb.size`.
    state =
      state
      |> Map.put(:response_framing, framing)
      |> Map.put(:response_body_size, new_size)

    case inbound_send(state, head) do
      {:error, reason} ->
        throw({:inbound_closed, reason, state})

      _ok ->
        send_buffered_prefix(state, sb)
        send_chunk_or_abort(state, bytes)
    end

    # The buffered prefix was acked chunk-by-chunk as it accumulated;
    # only the current chunk (consumed directly by this leg) is
    # outstanding.
    ack_upstream_recv(state, byte_size(bytes))

    # Capture the current chunk for recording — `recording_buffer` already
    # holds the prior `sb.buf` content because the under-cap accumulate leg
    # mirrored each chunk as it arrived. (Skipped on an abort throw above:
    # the client never received this chunk.)
    state = capture_for_recording(state, bytes)

    sb = %{sb | size: new_size, head_sent?: true, buf: []}

    if end_stream? do
      send_terminator_or_abort(state)
      %{state | response_done?: true, spy_buffer: nil}
    else
      %{state | spy_buffer: sb}
    end
  end

  # What was held before the overflow goes out first: the spool's bytes
  # read from its file a chunk at a time (never whole into memory; the hold
  # may be large), or the in-memory buffer. The file is removed after, also
  # when the client went away mid-write.
  defp send_buffered_prefix(state, %{spool: %BodySpool{} = spool}) do
    case BodySpool.to_body(spool) do
      {:ok, body} ->
        try do
          body |> Body.stream() |> Enum.each(&send_chunk_or_abort(state, &1))
        after
          BodySpool.release_body(body)
        end

      {:error, :spool_failed} ->
        :ok
    end
  end

  defp send_buffered_prefix(state, sb),
    do: send_chunk_or_abort(state, sb.buf |> Enum.reverse() |> IO.iodata_to_binary())

  # Stream ended while still under the cap: evaluate the spy on the full
  # buffered body and flush head + body + terminator in one write. `held`,
  # when the body spooled, is its `Plugin.Body` (`spool_spy_chunk/5`);
  # the files go once the response is out.
  defp spy_flush_final(state, bytes, sb, held \\ nil) do
    body = held || [bytes | sb.buf] |> Enum.reverse() |> IO.iodata_to_binary()

    # A pipeline's response body transformation runs before the spy: the
    # client gets the rewritten body, framed by its length, and the spy
    # evaluates exactly that; the recording keeps the upstream's. A body the
    # rewrite skips reaches the client, and the spy, as it came.
    {state, rewritten} =
      case rewrite_buffered_body(state, sb.h1_headers, body) do
        {:rewritten, state, new_body, new_type} -> {state, {:rewritten, new_body, new_type}}
        {:as_is, state} -> {state, :as_is}
      end

    {state, sb} = apply_response_head_changes(state, sb)

    result =
      case PipelineHook.stop(state.exchange) do
        nil -> spy_flush_send(state, bytes, sb, body, rewritten)
        stop -> answer_in_place(state, sb.status, sb.h1_headers, stop)
      end

    release_held(body, rewritten)
    result
  end

  defp release_held(body, rewritten) do
    sent = with {:rewritten, new_body, _type} <- rewritten, do: new_body
    Enum.each([body, sent], &release_if_file/1)
  end

  defp release_if_file({:file, _path, _size} = body), do: BodySpool.release_body(body)
  defp release_if_file(_body), do: :ok

  defp body_bytes(body) when is_binary(body), do: byte_size(body)
  defp body_bytes(body), do: Body.size(body)

  # What a spy evaluates of a held body: a binary as it is, a spooled one's
  # first `threshold` bytes, the most the exchange keeps in memory.
  defp spy_view(_sb, body) when is_binary(body), do: body
  defp spy_view(_sb, {:inline, body}), do: body

  defp spy_view(%{hold: %{spool: opts}}, {:file, _path, _size} = body),
    do: Body.read_prefix(body, Keyword.fetch!(opts, :threshold))

  # The flush write: one binary, or the head and then a spooled body's file
  # 64 KiB at a time (chunk-framed when it goes as it came).
  defp flush_parts(head, {:file, _path, _size} = body, :content_length),
    do: Stream.concat([head], Body.stream(body))

  defp flush_parts(head, {:file, _path, _size} = body, :chunked),
    do:
      Stream.concat([[head], body |> Body.stream() |> Stream.map(&chunk_frame/1), ["0\r\n\r\n"]])

  defp flush_parts(head, {:inline, body}, framing), do: flush_parts(head, body, framing)
  defp flush_parts(head, body, :content_length), do: [head, body]

  defp flush_parts(head, body, :chunked),
    do: [head] ++ if(byte_size(body) > 0, do: [chunk_frame(body)], else: []) ++ ["0\r\n\r\n"]

  defp spy_flush_send(state, bytes, sb, body, rewritten) do
    {eval_headers, eval_body} =
      case rewritten do
        {:rewritten, new_body, new_type} ->
          headers = BodyRewrite.put_content_type(sb.h1_headers, new_type)
          {SpyInjection.with_content_length(headers, body_bytes(new_body)), new_body}

        :as_is ->
          {sb.h1_headers, body}
      end

    {head_headers, state} =
      evaluate_buffered_spy(state, sb, eval_headers, spy_view(sb, eval_body))

    head_headers =
      state
      |> put_server_timing(sb.status, head_headers)
      |> put_answer_fields(state, sb.status)

    {payload, framing, sent_headers, sent_size} =
      case rewritten do
        {:rewritten, new_body, _new_type} ->
          size = body_bytes(new_body)
          head = build_buffered_response_head(sb.status, head_headers, content_length: size)

          {flush_parts(head, new_body, :content_length), :content_length,
           [{"Content-Length", Integer.to_string(size)}], size}

        # Its length is known, so an HTTP/1.0 client gets it with one
        # (`http10_client?/1`).
        :as_is ->
          if http10_client?(state) do
            size = body_bytes(body)
            head = build_buffered_response_head(sb.status, head_headers, content_length: size)

            {flush_parts(head, body, :content_length), :content_length,
             [{"Content-Length", Integer.to_string(size)}], size}
          else
            head = build_buffered_response_head(sb.status, head_headers)

            {flush_parts(head, body, :chunked), :chunked, [{"Transfer-Encoding", "chunked"}],
             body_bytes(body)}
          end
      end

    # Enrich BEFORE the single flush write so an inbound close aborts with
    # the evaluated spy result + framing + size (the throw carries this
    # `state` to the catch), not the pre-flush snapshot. The sent headers
    # are the framing `build_buffered_response_head/3` wrote (it writes no
    # `Connection`), for the recording.
    state =
      state
      |> Map.put(:response_framing, framing)
      |> Map.put(:response_sent_headers, sent_headers)
      |> Map.put(:response_body_size, sent_size)

    send_payload_or_abort(state, payload)

    # Prior `sb.buf` chunks were acked as they accumulated; only the
    # final chunk is outstanding. Usually a holder-side no-op anyway —
    # END_STREAM already released the upstream stream and folded its
    # unacked bytes into the connection accounting — but harmless
    # (acks are clamped) and correct if the release raced us.
    ack_upstream_recv(state, byte_size(bytes))

    # Capture the current chunk for recording — `recording_buffer` already
    # mirrors the prior `sb.buf` chunks via the under-cap accumulate leg.
    # (Skipped on an abort throw above: the client never received it.)
    state
    |> capture_for_recording(bytes)
    |> Map.put(:response_done?, true)
    |> Map.put(:spy_buffer, nil)
  end

  # Rebuild an HTTP/1.1 response head re-framed as chunked, with the spy
  # result headers appended. Mirrors
  # `H1PoolForwarder.build_buffered_response_head/4`. Strips upstream
  # framing/connection/pseudo headers — we own the framing now.
  # `h1_headers` already carries the spy lines (`SpyInjection.finalize_response_headers/5`).
  ## ── response body phase (pipeline steps) ────────────────────────

  # Decide whether the rules' response body transformations apply to this
  # response, and note on state the transformations or why not (the setting
  # is off; no body; a 206; an event stream).
  defp response_body_rewrite(state, status, h1_headers, end_stream?) do
    case BodyRewrite.pipelines_for(state.applied_pipelines, :response) do
      [] ->
        state

      transformations ->
        case response_rewrite_skip(state, status, h1_headers, end_stream?) do
          nil ->
            claim_response_hold(state, transformations, h1_headers)

          :interim ->
            state

          # Nothing to check; only a Respond or Fail after a body step runs.
          %Unheld{kind: :absent} = unheld ->
            response_without_body(
              state,
              transformations,
              unheld,
              h1_headers,
              &BodyRewrite.bodiless/5
            )

          unheld ->
            response_without_body(
              state,
              transformations,
              unheld,
              h1_headers,
              &BodyRewrite.unheld/5
            )
        end
    end
  end

  # The response body is held for the steps only when the instance's
  # held-bytes budget takes the claim. It is released when the buffer is
  # dropped (`rewrite_buffered_body/3`, `spy_flush_over_cap/5`), and with
  # this process at the end of the exchange.
  defp claim_response_hold(state, transformations, h1_headers) do
    hold =
      transformations
      |> BodyRewrite.hold_cap(:response, SpyInjection.body_cap(state.tenant_id))
      |> with_spool(state.spool_opts, h1_headers)

    declared = BodyRewrite.declared_length(h1_headers)

    case BodyRewrite.claim_hold(hold, declared) do
      # A declared length over a refusing hold: refused before the body is
      # read; `handle_transformed_response_headers/4` answers the stop.
      {:ok, claim, hold}
      when hold.over_limit == :refuse and is_integer(declared) and declared > hold.cap ->
        HeldBytesBudget.release(claim)
        refused_response(state, transformations, hold, h1_headers)

      {:ok, claim, hold} ->
        %{
          state
          | response_rewrite: transformations,
            response_held_claim: claim,
            response_hold: hold
        }

      {:error, :budget_exhausted} ->
        response_without_body(
          state,
          transformations,
          Unheld.budget(),
          h1_headers,
          &BodyRewrite.unheld/5
        )
    end
  end

  defp with_spool(hold, nil, _h1_headers), do: hold

  defp with_spool(hold, opts, h1_headers) do
    content_type =
      Enum.find_value(h1_headers, fn {k, v} ->
        if HeaderUtils.lower?(to_string(k), "content-type"), do: to_string(v)
      end)

    spool =
      opts
      |> Keyword.put(:side, :response)
      |> Keyword.put(:content_type, content_type)
      |> Keyword.put(:declared, BodyRewrite.declared_length(h1_headers))

    Map.put(hold, :spool, spool)
  end

  # The response steps for a body over a refusing hold
  # (`BodyRewrite.refused/5`): the stop they leave (On error's answer, or the
  # refusal's 502) is answered in place; none leaves the body to go on.
  defp refused_response(state, pipelines, hold, h1_headers) do
    content_type =
      Enum.find_value(h1_headers, fn {k, v} ->
        if HeaderUtils.lower?(to_string(k), "content-type"), do: to_string(v)
      end)

    {:unchanged, outcomes, exchange} =
      BodyRewrite.refused(pipelines, :response, hold, content_type, state.exchange)

    %{state | response_rewrite_outcome: {:unchanged, outcomes}, exchange: exchange}
  end

  defp release_response_hold(state) do
    HeldBytesBudget.release(Map.get(state, :response_held_claim))
    Map.put(state, :response_held_claim, nil)
  end

  # A response body not held for the steps: a step that requires it
  # (Validate) fails instead of being skipped, a Respond or Fail after a body
  # step answers or fails (`BodyRewrite.unheld/5`, `bodiless/5` for a
  # response without a body), and `handle_transformed_response_headers/4`
  # answers from the stop.
  defp response_without_body(state, pipelines, reason, h1_headers, run) do
    content_type =
      Enum.find_value(h1_headers, fn {k, v} -> if HeaderUtils.lower?(k, "content-type"), do: v end)

    case run.(pipelines, :response, reason, content_type, state.exchange) do
      {:skip, reason} ->
        %{state | response_rewrite_outcome: {:skipped, reason}}

      {:unchanged, outcomes, exchange} ->
        %{state | response_rewrite_outcome: {:unchanged, outcomes}, exchange: exchange}
    end
  end

  # Why a response is not rewritten (`BodyRewrite.Unheld`), `:interim` for
  # a 1xx head (the final response follows and decides), or nil. A response
  # without a body comes before the setting: it has nothing to hold and is
  # never refused.
  defp response_rewrite_skip(state, status, h1_headers, end_stream?) do
    {method, _target, _version} = state.request_line

    cond do
      status in 100..199 ->
        :interim

      end_stream? or String.upcase(method) == "HEAD" or status in [204, 304] ->
        Unheld.no_body(:response)

      not Alternera.Settings.body_transformations_enabled?(state.tenant_id) ->
        Unheld.transformations_off()

      status == 206 ->
        Unheld.partial()

      event_stream?(h1_headers) ->
        Unheld.event_stream(
          Enum.find_value(h1_headers, fn {k, v} ->
            if HeaderUtils.lower?(to_string(k), "content-type"), do: to_string(v)
          end)
        )

      true ->
        nil
    end
  end

  defp event_stream?(h1_headers) do
    Enum.any?(h1_headers, fn {k, v} ->
      HeaderUtils.lower?(to_string(k), "content-type") and
        v |> to_string() |> HeaderUtils.lower_value() |> String.starts_with?("text/event-stream")
    end)
  end

  defp rewrite_buffered_body(%{response_rewrite: []} = state, _h1_headers, _body),
    do: {:as_is, state}

  defp rewrite_buffered_body(state, h1_headers, body) do
    case do_rewrite_buffered_body(state, h1_headers, body) do
      {:rewritten, state, new_body, new_type} ->
        {:rewritten, release_response_hold(state), new_body, new_type}

      {:as_is, state} ->
        {:as_is, release_response_hold(state)}
    end
  end

  defp do_rewrite_buffered_body(state, h1_headers, body) do
    encoding =
      Enum.find_value(h1_headers, fn {k, v} ->
        if HeaderUtils.lower?(to_string(k), "content-encoding"), do: v
      end)

    content_type =
      Enum.find_value(h1_headers, fn {k, v} ->
        if HeaderUtils.lower?(to_string(k), "content-type"), do: to_string(v)
      end)

    case BodyRewrite.rewrite(
           body,
           encoding,
           response_hold(state),
           state.response_rewrite,
           :response,
           content_type,
           state.exchange
         ) do
      {:ok, new_body, rewritten, skipped, new_type, new_exchange} ->
        state = %{
          state
          | response_rewrite_outcome: {:applied, skipped},
            response_rewritten_body:
              recorded_rewritten(rewritten, new_body, new_type || content_type)
        }

        state =
          state
          |> record_content_type(h1_headers, new_type)
          |> put_exchange_after_body(new_exchange)

        {:rewritten, state, new_body, new_type}

      {:unchanged, skipped, new_exchange} ->
        state = %{state | response_rewrite_outcome: {:unchanged, skipped}}
        {:as_is, put_exchange_after_body(state, new_exchange)}

      {:skip, reason} ->
        {:as_is, skip_response_rewrite(state, reason)}
    end
  end

  # The rewritten body, decoded, for the owner's recording. One held in a
  # file (a step changed only the content type of a spooled body) gets a
  # name of its own for the owner (`Body.link/1`), which records it or
  # releases it; this process's file goes now unless it is the body sent.
  defp recorded_rewritten({:file, path, _size} = rewritten, sent, content_type) do
    linked =
      case Body.link(rewritten) do
        {:ok, link} ->
          %{body: link, content_type: content_type}

        {:error, reason} ->
          Logger.error(
            "[H1ToH2Translator] rewritten body #{path} cannot be kept: #{inspect(reason)}"
          )

          nil
      end

    if rewritten != sent, do: Body.release(rewritten)
    linked
  end

  defp recorded_rewritten({:inline, bytes}, _sent, content_type),
    do: %{body: bytes, content_type: content_type}

  defp recorded_rewritten(bytes, _sent, content_type),
    do: %{body: bytes, content_type: content_type}

  # The exchange after the response body steps, and the response headers
  # they wrote (`Plugin.Location`), for `apply_response_head_changes/2`.
  defp put_exchange_after_body(state, new_exchange) do
    changes =
      case {state.exchange.response, new_exchange.response} do
        {%{} = before, %{} = after_phase} ->
          ExchangeHeads.changes(Map.get(before, :headers), Map.get(after_phase, :headers))

        _ ->
          []
      end

    %{state | exchange: new_exchange, response_head_changes: changes}
  end

  # The header writes of the response body steps go on the head the client
  # gets and on the recorded headers; the ones before are kept as the
  # original unless a step already kept the upstream's.
  defp apply_response_head_changes(%{response_head_changes: []} = state, sb), do: {state, sb}

  defp apply_response_head_changes(%{response_head_changes: changes} = state, sb) do
    recorded = state.response_h1_headers || sb.h1_headers

    state = %{
      state
      | response_head_changes: [],
        response_h1_headers: ExchangeHeads.apply(recorded, changes),
        response_original_h1_headers: state.response_original_h1_headers || sb.h1_headers
    }

    {state, %{sb | h1_headers: ExchangeHeads.apply(sb.h1_headers, changes)}}
  end

  # A body step that set the content type: the headers the client gets go
  # to the recording, and the ones before it as the original unless a
  # response step already kept the upstream's (`Proxy.OriginalResponse`).
  defp record_content_type(state, _h1_headers, nil), do: state

  defp record_content_type(state, h1_headers, new_type) do
    %{
      state
      | response_h1_headers: BodyRewrite.put_content_type(h1_headers, new_type),
        response_original_h1_headers: state.response_original_h1_headers || h1_headers
    }
  end

  defp skip_response_rewrite(state, reason) do
    {method, target, _version} = state.request_line

    Logger.info(
      "[H1ToH2Translator] response body transformation skipped " <>
        "(#{method} #{LogSafe.url(target)}): #{reason}"
    )

    %{state | response_rewrite_outcome: {:skipped, reason}}
  end

  # Evaluate the matched spy, if any, against a buffered body and the
  # headers that go with it (the pipelines' response steps already applied):
  # the head's headers (with the spy lines when one ran) and the state with
  # its result.
  defp evaluate_buffered_spy(%{spy_info: nil} = state, sb, _eval_headers, _body),
    do: {sb.h1_headers, state}

  defp evaluate_buffered_spy(state, sb, eval_headers, body) do
    {spy_status, results} =
      SpyInjection.evaluate(
        state.spy_info,
        headers_for_eval(eval_headers, sb.status),
        0,
        body
      )

    emit_evaluated_telemetry(state, state.spy_info)

    headers =
      SpyInjection.finalize_response_headers(
        sb.h1_headers,
        state.spy_info,
        spy_status,
        results,
        state.request_seq
      )

    {headers, stash_spy_result(state, state.spy_info, spy_status, results)}
  end

  defp build_buffered_response_head(status, h1_headers, opts \\ []) do
    # We re-own framing (chunked, below), so drop the upstream's framing +
    # hop-by-hop headers. `compute_hop_set/1` is the single source of truth for
    # the hop-by-hop set (transfer-encoding, connection, the Connection
    # value-list, …); content-length is framing, not hop-by-hop, so add it.
    hop_set = HeaderTranslator.compute_hop_set(h1_headers)

    filtered =
      Enum.reject(h1_headers, fn {k, _} ->
        k = to_string(k)

        HeaderUtils.lower?(k, "content-length") or HeaderUtils.lower_in?(k, hop_set) or
          String.starts_with?(k, ":")
      end)

    # `serialize/1` already returns iodata; let the single outer
    # `IO.iodata_to_binary/1` flatten the whole nested structure once rather
    # than flattening the header block separately first.
    IO.iodata_to_binary([
      "HTTP/1.1 ",
      Integer.to_string(status),
      " ",
      reason_phrase(status),
      "\r\n",
      case {Keyword.fetch(opts, :content_length), Keyword.get(opts, :framing, :chunked)} do
        {{:ok, length}, _} -> "Content-Length: #{length}\r\n"
        # Close-delimited (`http10_client?/1`).
        {:error, :close} -> "Connection: close\r\n"
        {:error, :chunked} -> "Transfer-Encoding: chunked\r\n"
      end,
      HeaderTranslator.serialize(filtered),
      "\r\n"
    ])
  end

  defp chunk_frame(bytes) do
    [Integer.to_string(byte_size(bytes), 16), "\r\n", bytes, "\r\n"]
  end

  defp send_payload_or_abort(state, payload) when is_list(payload) do
    case inbound_send(state, payload) do
      {:error, reason} -> throw({:inbound_closed, reason, state})
      _ok -> :ok
    end
  end

  defp send_payload_or_abort(state, parts) do
    Enum.each(parts, fn part ->
      case inbound_send(state, part) do
        {:error, reason} -> throw({:inbound_closed, reason, state})
        _ok -> :ok
      end
    end)
  end

  # Send a chunked body frame; a write failure means the inbound client
  # closed mid-response, so `throw` to the `handle_spy_buffer_data` catch
  # which routes to `abort_inbound_closed/2` — matching the head-send and
  # terminator failure handling. Silently discarding the error here would
  # keep writing into a dead socket and record the exchange as `:complete`.
  # No-op for empty chunks (an empty chunk frame would be the terminator).
  defp send_chunk_or_abort(_state, <<>>), do: :ok

  defp send_chunk_or_abort(state, bytes) do
    framed = if state.response_framing == :close, do: bytes, else: chunk_frame(bytes)

    case inbound_send(state, framed) do
      {:error, reason} -> throw({:inbound_closed, reason, state})
      _ok -> :ok
    end
  end

  # Append `bytes` into `recording_buffer` up to the per-tenant cap.
  # Truncates without complaint when the cap is reached — the forwarder
  # uses the captured prefix as the recording body and bumps
  # `tee.total_size` for the un-captured remainder, so the http_exchange
  # row carries the full upstream size with a possibly-truncated body
  # (FR-020 parity with H1→H1's BodyTee threshold behavior).
  defp capture_for_recording(state, <<>>), do: state

  defp capture_for_recording(state, bytes) do
    state = %{state | cache_fill: PipelineHook.feed_fill(state.cache_fill, bytes)}
    rb = state.recording_buffer

    cond do
      rb.size >= rb.cap ->
        state

      rb.size + byte_size(bytes) <= rb.cap ->
        %{
          state
          | recording_buffer: %{rb | bytes: [bytes | rb.bytes], size: rb.size + byte_size(bytes)}
        }

      true ->
        take = rb.cap - rb.size
        # `:binary.copy/1` so the cap-sized prefix doesn't retain the whole
        # parent DATA frame (a sub-binary from `binary_part/3` keeps its parent
        # alive) for the stream's lifetime when `take` is small but the frame
        # is large.
        prefix = :binary.copy(binary_part(bytes, 0, take))
        %{state | recording_buffer: %{rb | bytes: [prefix | rb.bytes], size: rb.cap}}
    end
  end

  defp headers_for_eval(headers, status) do
    # The H1 head carries no `:status`; prepend it the way the H1→H1
    # `status_pseudo/1` does.
    case Enum.any?(headers, fn {k, _} -> to_string(k) == ":status" end) do
      true -> headers
      false -> [{":status", Integer.to_string(status)} | headers]
    end
  end

  defp stash_spy_result(state, spy_info, spy_status, results) do
    duration =
      if is_map(results), do: Map.get(results, :evaluation_duration_us, 0), else: 0

    %{
      state
      | spy_result: %{
          spy_info: spy_info,
          status: spy_status,
          assertion_results: results,
          evaluation_duration_us: duration
        }
    }
  end

  defp emit_evaluated_telemetry(state, spy_info) do
    :telemetry.execute(
      [:alternera, :streaming, :bridge, :spy, :evaluated],
      %{system_time: System.system_time()},
      %{tenant_id: state.tenant_id, test_id: Map.get(spy_info, :test_id)}
    )
  end

  defp emit_body_truncated_telemetry(state, buffered_bytes) do
    {_method, target, _version} = state.request_line

    SpyInjection.emit_body_truncated(
      state.tenant_id,
      target,
      buffered_bytes,
      SpyInjection.body_cap(state.tenant_id)
    )
  end

  ## ── helpers ────────────────────────────────────────────────────────────

  # 204/304 carry no body by definition (RFC 7230 §3.3.1-2). This must NOT
  # depend on `end_stream?`: a conformant H2 upstream may send the 204/304
  # HEADERS without END_STREAM (the END_STREAM rides a trailing empty DATA),
  # in which case keying on `end_stream? == true` would fall through to the
  # catch-all and frame a bodyless response as chunked — corrupting the H1
  # wire (spurious Transfer-Encoding + a 0-chunk the client waits on).
  # A response to HEAD never carries a message body (RFC 7231 §4.3.2),
  # whatever the status or any Content-Length the upstream advertises. Checked
  # before the chunked/content-length default: otherwise a HEAD response with
  # no Content-Length would be framed chunked, emitting a spurious
  # `Transfer-Encoding: chunked` + `0\r\n\r\n` that strict clients reject.
  defp decide_response_framing(_status, "HEAD", h1_headers, _end?), do: {:no_body, h1_headers}

  defp decide_response_framing(status, _method, h1_headers, _end?) when status in [204, 304],
    do: {:no_body, h1_headers}

  # 1xx informational responses are interim and carry no body. They normally
  # arrive with `end_stream? == false` (the final response follows), so this
  # must NOT depend on `end_stream?` — otherwise a 1xx falls through to the
  # catch-all and gets framed as chunked/content-length, corrupting the head.
  defp decide_response_framing(status, _method, h1_headers, _end?) when status in 100..199,
    do: {:no_body, h1_headers}

  # Mirrors the request direction (`H2ToH1Translator.decide_request_framing/3`):
  # duplicate or malformed `content-length` on an H2 upstream response is
  # ambiguous framing (RFC 7230 §3.3.3) and a response-splitting/desync vector,
  # so re-frame as self-delimiting chunked rather than forwarding the raw
  # header(s) to the H1 client. A single valid value is rewritten to its
  # canonical decimal so a lenient client can't read a different byte count than
  # our own accounting expects.
  defp decide_response_framing(_status, _method, h1_headers, _end?) do
    case content_length_values(h1_headers) do
      [] ->
        {:chunked, h1_headers}

      [single] ->
        case canonical_content_length(single) do
          {:ok, n} ->
            rewritten =
              Enum.map(h1_headers, fn {k, _v} = pair ->
                if HeaderUtils.lower?(k, "content-length"),
                  do: {k, Integer.to_string(n)},
                  else: pair
              end)

            {:content_length, rewritten}

          :error ->
            reframe_response_as_chunked(h1_headers)
        end

      _multiple ->
        reframe_response_as_chunked(h1_headers)
    end
  end

  defp content_length_values(h1_headers) do
    for {k, v} <- h1_headers, HeaderUtils.lower?(k, "content-length"), do: v
  end

  # Parse a Content-Length to its canonical non-negative integer, or :error.
  # Rejects comma-lists (`5, 10`), `0x10`, negatives, empty, trailing junk.
  defp canonical_content_length(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> :error
    end
  end

  # Strip Content-Length and fall back to chunked; `emit_response_head_immediately`
  # adds the `transfer-encoding: chunked` header for the :chunked framing.
  defp reframe_response_as_chunked(h1_headers) do
    cleaned = Enum.reject(h1_headers, fn {k, _} -> HeaderUtils.lower?(k, "content-length") end)
    {:chunked, cleaned}
  end

  defp inbound_send(%{inbound_socket: socket, transport: :tls}, bytes),
    do: :ssl.send(socket, bytes)

  defp inbound_send(%{inbound_socket: socket}, bytes), do: :gen_tcp.send(socket, bytes)

  # Receive-side backpressure ack (see `H2ConnectionHolder.ack_recv/2`):
  # confirm that dispatched response DATA bytes were actually written to the
  # inbound socket so the holder's WINDOW_UPDATE crediting advances. The
  # holder no longer credits on receipt — without these acks a slow inbound
  # client would stall the upstream at the advertised windows; WITH them, the
  # upstream's send rate is chained to our synchronous inbound writes.
  defp ack_upstream_recv(_state, 0), do: :ok

  defp ack_upstream_recv(state, nbytes) when is_integer(nbytes) and nbytes > 0 do
    H2ConnectionHolder.ack_recv(state.stream_handle, nbytes)
  end

  # Like inbound_send/2 but logs a send failure instead of silently dropping
  # it — a failed terminator leaves the inbound client with a truncated body,
  # which operators need to see when diagnosing half-closed connections.
  defp log_inbound_send(state, bytes, what) do
    case inbound_send(state, bytes) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("[H1ToH2Translator] #{what} send failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp serialize_h1_headers(headers), do: HeaderTranslator.serialize(headers)

  # The response a response cache waits for, kept as the upstream sent it
  # (before the response steps). The final head only: an interim one is
  # not the response.
  defp open_cache_fill(state, status, _headers) when status in 100..199, do: state

  defp open_cache_fill(state, status, headers) do
    case PipelineHook.response_fills(state.exchange) do
      [] ->
        state

      fills ->
        PipelineHook.discard_fill(state.cache_fill, "aborted")
        %{state | cache_fill: PipelineHook.open_fill(fills, %{status: status, headers: headers})}
    end
  end

  # A clean end stores the copy, with the upstream's trailers; an answer
  # in place of the response, or any other end, gives it up.
  defp settle_cache_fill(%{cache_fill: nil} = state, _reason), do: state

  defp settle_cache_fill(state, :complete) when is_nil(state.pipeline_stop) do
    trailers =
      for {name, value} <- state.response_h2_trailers || [],
          not String.starts_with?(to_string(name), ":"),
          do: {name, value}

    _ = state.cache_fill |> PipelineHook.fill_trailers(trailers) |> PipelineHook.finalize_fill()
    %{state | cache_fill: nil}
  end

  defp settle_cache_fill(state, _reason) do
    PipelineHook.discard_fill(state.cache_fill, "aborted")
    %{state | cache_fill: nil}
  end

  defp finalize(state, reason) do
    reason = past_deadline_reason(state, reason)
    {state, reason, summary_extra} = fail_unflushed_spy_buffer(state, reason)
    state = settle_cache_fill(state, reason)
    state = answer_upstream_failure(state, reason)

    # If we're finalizing before any response head reached the wire (upstream
    # RST_STREAM before HEADERS, idle timeout, send error, or a crash), the
    # inbound H1 client has received zero bytes — a bare FIN reads as
    # ERR_EMPTY_RESPONSE. Write a best-effort 502 so the client gets an actual
    # HTTP response. No-op when a head was already sent (`response_status` set)
    # or the socket is already closed (the send just errors harmlessly). A
    # call's deadline gets a 504 that says so instead (`fallback_response/2`).
    wrote_fallback_502? = is_nil(state.response_status) and not state.inbound_closed?
    {fallback_status, fallback_bytes} = fallback_response(state, reason)

    if wrote_fallback_502? do
      _ = inbound_send(state, fallback_bytes)
    end

    # Connection reuse safety: only a clean `:complete` leaves the inbound H1
    # connection in a well-framed state. Any failure reason means either (a) we
    # wrote the best-effort 502 with `Connection: close` (no head yet), or (b) a
    # response head was sent but the body was truncated / left unterminated
    # (upstream RST/close/idle mid-body, CL mismatch). In both cases the owner
    # MUST close the inbound connection: reusing it would let the client read
    # the next response's bytes as the previous body's tail (response smuggling)
    # or hang waiting for a chunked terminator that never comes. Only `:complete`
    # defers to the request-side keep-alive — and even then, never after the
    # fallback 502 announced `Connection: close` (a `:complete` with no real
    # response head is by definition wire-inconsistent).
    # A close-delimited body (`http10_client?/1`) ends with the connection.
    keep_alive_override =
      if reason == :complete and not wrote_fallback_502? and state.response_framing != :close,
        do: %{},
        else: %{keep_alive?: false}

    summary = %{
      # `response_status` is nil until upstream HEADERS are processed. If the
      # exchange aborts first and we wrote the best-effort 502 above, that IS
      # the status the client received; if the client was already gone,
      # nothing was sent and the status stays nil (feature 038, FR-004).
      status: state.response_status || if(wrote_fallback_502?, do: fallback_status),
      response_h2_headers: state.response_h2_headers,
      response_h2_trailers: state.response_h2_trailers,
      response_body_size: state.response_body_size,
      reason: reason,
      # A call cut off at its deadline: what its error says (`H1PoolForwarder`
      # reports it to the call), nil otherwise.
      call_deadline_message:
        if(reason == :call_deadline,
          do: call_deadline_message(state.host, state.port, state.response_status)
        ),
      # T103 bridge spy: forward the evaluated spy result so the owner
      # (`H1PoolForwarder.emit_bridge_recording/4`) can persist a
      # `test_executions` row via `spy_test_info` (T098 parity). `nil` when
      # no spy matched or when the response never reached the headers-emit
      # handler (e.g. translator aborted before upstream replied).
      spy_result: state.spy_result,
      # `:renewed` or `:failed` when the upstream answered the request's
      # Authorize token with a 401 (`hold_for_renewal/2`), nil otherwise.
      auth_renewal: state.auth_renewal_outcome,
      # `nil`, or what became of the rules' response body transformations
      # (`BodyRewrite.outcome()`), for the owner's pipeline executions.
      response_body_rewrite: state.response_rewrite_outcome,
      response_step_outcomes: state.response_step_outcomes,
      response_original_h1_headers: state.response_original_h1_headers,
      response_rewritten_body: state.response_rewritten_body,
      # FR-020 bridge parity: when response-side rule transformations
      # ran, this list is the post-transformation H1 header list (what
      # the inbound client actually saw). `nil` when no transformations
      # applied — `emit_bridge_recording` falls back to
      # `response_h2_headers`.
      response_h1_headers: state.response_h1_headers,
      # The headers the translator wrote on the head in place of what
      # `response_h1_headers` declares (a chunked re-framing, an answer's
      # length and `Connection`, a rewritten body's length), nil when the
      # list says it all.
      response_sent_headers: state.response_sent_headers,
      # FR-020 bridge parity: bounded in-memory capture of the response
      # body bytes for the recording side. May be a strict prefix of the
      # full upstream body (`< response_body_size`) when the body
      # exceeded `body_inspect_max_bytes`; the forwarder bumps
      # `tee.total_size` for the remainder so the http_exchange row
      # shows the full upstream count with a truncated body content.
      response_body_recorded:
        state.recording_buffer.bytes |> Enum.reverse() |> IO.iodata_to_binary(),
      # A pipeline's answer or failure in place of the upstream's response
      # (`answer_in_place/4`), and the upstream's status; nil otherwise.
      pipeline_stop: state.pipeline_stop,
      on_error_stop: state.on_error_stop,
      upstream_status: state.upstream_status,
      # The parts the response steps left a stamped secret reference in
      # (`ExchangeMetadata`'s `secrets`), which ran here and not in the owner.
      response_secrets: Map.get(state.exchange, :secrets, []),
      # What the phases run here cost (`Pipelines.Runner.charge_phase/3`),
      # with the request body's, which the exchange brought along.
      pipeline_phase_us: Map.get(state.exchange, :phase_us)
    }

    keep_alive_override =
      if state.pipeline_stop, do: %{keep_alive?: false}, else: keep_alive_override

    send(
      state.owner_pid,
      {:h1_to_h2_translator, state.ref,
       {:exchange_done, summary |> Map.merge(keep_alive_override) |> Map.merge(summary_extra)}}
    )

    :ok
  end

  # FR-097: the upstream failed before any response head reached the
  # client (its connection died, it reset the stream, it sent no head
  # within the read timeout). A matched pipeline's On error answers in
  # place of the best-effort 502 (`answer_in_place/4`, which sets
  # `response_status`, so finalize writes no 502). The stop carries the
  # failure as `upstream_termination`; the owner records `reason` as the
  # row's termination either way.
  defp answer_upstream_failure(state, reason) do
    applied = state.applied_pipelines

    with true <- is_nil(state.response_status) and not state.inbound_closed?,
         [_ | _] <- applied,
         {:upstream_aborted, kind} <- upstream_failure_kind(reason),
         {type, status} = upstream_failure_type(kind),
         {:respond, _answer, handled} <-
           PipelineHook.upstream_failure(
             applied,
             type,
             upstream_failure_message(kind),
             status,
             state.exchange
           ) do
      Logger.info(
        "[H1ToH2Translator] upstream #{kind} before the response head; On error answers"
      )

      stop =
        handled.summary
        |> Map.put(:upstream_failure, true)
        |> Map.put(:upstream_termination, reason)

      state
      |> Map.update!(:response_step_outcomes, &Map.merge(&1, handler_outcomes(applied, handled)))
      |> answer_in_place(nil, nil, stop)
    else
      # On error ran and did not answer: the fallback 502 goes out, and the
      # owner records the stop and the handler's outcomes.
      {:none, %{outcomes_by_handler: [_ | _]} = handled} ->
        state
        |> Map.update!(
          :response_step_outcomes,
          &Map.merge(&1, handler_outcomes(state.applied_pipelines, handled))
        )
        |> Map.put(:on_error_stop, handled.summary)

      _no_answer ->
        state
    end
  end

  # Past a call's deadline a failure is the deadline's: what ended it (a
  # send or a retry bounded by the deadline, the upstream failing late)
  # came too late for the call, which is answered, recorded and reported as
  # cut off. A clean end, a client that left and a crash of the translator
  # keep their own reasons: the last is the proxy's fault, whatever the time.
  defp past_deadline_reason(%{deadline: deadline}, reason)
       when is_integer(deadline) and reason not in [:complete, :call_deadline] do
    cond do
      match?({:inbound_closed, _}, reason) -> reason
      match?({:crash, _}, reason) -> reason
      System.monotonic_time(:millisecond) >= deadline -> :call_deadline
      true -> reason
    end
  end

  defp past_deadline_reason(_state, reason), do: reason

  # What `finalize/2` writes when no response head went out: the
  # best-effort 502, or for a call cut off at its deadline the 504 the H1
  # path answers (`H1PoolForwarder`), with the same words.
  defp fallback_response(state, :call_deadline) do
    body = call_deadline_message(state.host, state.port, nil)

    {504,
     "HTTP/1.1 504 Gateway Timeout\r\nContent-Type: text/plain; charset=utf-8\r\n" <>
       draft_lines(state) <>
       "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body}
  end

  defp fallback_response(state, _reason), do: {502, bad_gateway(state)}

  defp bad_gateway(state) do
    "HTTP/1.1 502 Bad Gateway\r\n" <>
      draft_lines(state) <> "Content-Length: 0\r\nConnection: close\r\n\r\n"
  end

  # A draft call's fields on an answer the translator writes itself.
  defp draft_lines(%{answer_fields: fields}) do
    if List.keymember?(fields, DraftCall.ran_header(), 0),
      do: Enum.map_join(fields, fn {name, value} -> "#{name}: #{value}\r\n" end),
      else: ""
  end

  # What a Request step's call cut off at its deadline in the bridge says:
  # the 504's body, the warning and the error the call reports
  # (`summary.call_deadline_message`). `status` is the response head's when
  # one went out.
  defp call_deadline_message(host, port, nil),
    do:
      "Gateway timeout - upstream #{host}:#{port} did not produce a response head " <>
        "before the deadline of the step that made this call"

  defp call_deadline_message(host, port, _status),
    do:
      "Gateway timeout - upstream #{host}:#{port} did not finish its response " <>
        "before the deadline of the step that made this call"

  # The translator's reasons: `{:rst_stream, code}` is the upstream's reset
  # (an H1 client cannot reset a stream), `:idle_timeout` with no head is the
  # upstream not answering within the read timeout, `:call_deadline` with no
  # head the upstream not answering before a call's deadline.
  defp upstream_failure_kind({:rst_stream, code}) when is_integer(code),
    do: Termination.classify({:upstream_rst_stream, code})

  defp upstream_failure_kind(:idle_timeout), do: {:upstream_aborted, :upstream_timeout}
  # The kind only picks On error's type, status and words below; it is never
  # recorded. The row's termination is `H1PoolForwarder.bridge_termination/1`'s
  # `{:upstream_aborted, :upstream_timeout}`, as on the H1 path.
  defp upstream_failure_kind(:call_deadline), do: {:upstream_aborted, :call_deadline}
  defp upstream_failure_kind(reason), do: Termination.classify(reason)

  defp upstream_failure_type(:upstream_timeout), do: {"timeout", 504}
  defp upstream_failure_type(:call_deadline), do: {"timeout", 504}
  defp upstream_failure_type(:upstream_tls_error), do: {"tls", 502}
  defp upstream_failure_type(_kind), do: {"connection", 502}

  defp upstream_failure_message(:upstream_timeout),
    do: "the upstream sent no response head within the read timeout"

  defp upstream_failure_message(:call_deadline),
    do: "the upstream sent no response head before the deadline of the step that made this call"

  defp upstream_failure_message(kind),
    do: "the upstream failed before a response head (#{kind})"

  # Each On error that ran keeps its outcomes on its own pipeline.
  defp handler_outcomes(applied, handled), do: PipelineHook.by_handler(applied, handled)

  # Exchange aborted while a body-assertion spy was still buffering the
  # response head + body (`spy_buffer` set, `head_sent?: false`): the head and
  # every body byte sit unsent in `spy_buffer`, so the inbound client has
  # received ZERO bytes even though `response_status` carries the buffered
  # upstream status — without this step, finalize/2's `is_nil(response_status)`
  # guard skips the best-effort 502 (bare FIN → ERR_EMPTY_RESPONSE) while the
  # summary reports the buffered 200 and the owner even honors keep-alive.
  # Reaches here from every abort path that can leave the buffer unflushed:
  # upstream `{:rst_stream, _}`, holder `{:closed, _}` / `{:goaway_refused, _}`,
  # idle timeout, owner `{:abort, _}`, and request-side send errors. The
  # completed paths are untouched: every flush leg clears `spy_buffer`, and a
  # flush whose inbound write failed routed through `abort_inbound_closed/2`
  # (clears `spy_buffer` and sets `inbound_closed?`).
  #
  # Convention follows the `is_nil(response_status)` 502 path: write the same
  # best-effort 502, summary reflects what the CLIENT saw (502, no headers, no
  # body) — the upstream status survives in the failure reason for the
  # recording. `keep_alive?: false` rides the summary so the owner closes the
  # inbound connection (the 502 already announced `Connection: close`).
  defp fail_unflushed_spy_buffer(
         %{spy_buffer: %{head_sent?: false} = sb, inbound_closed?: false} = state,
         reason
       ) do
    Logger.warning(
      "[H1ToH2Translator] exchange aborted while spy body-buffering " <>
        "(upstream status #{sb.status}, #{sb.size} bytes buffered, none delivered): " <>
        "#{inspect(reason)}; responding 502"
    )

    _ = inbound_send(state, bad_gateway(state))

    state = %{
      state
      | spy_buffer: nil,
        response_status: 502,
        response_h2_headers: [],
        response_h1_headers: nil,
        response_original_h1_headers: nil,
        response_step_outcomes: %{},
        response_body_size: 0,
        recording_buffer: %{state.recording_buffer | bytes: [], size: 0}
    }

    {state, {:spy_buffer_aborted, reason, [upstream_status: sb.status]}, %{keep_alive?: false}}
  end

  defp fail_unflushed_spy_buffer(state, reason), do: {state, reason, %{}}

  ## ── reason phrase mapping ──────────────────────────────────────────────

  # Delegate to Plug's status table (the project's single source for reason
  # phrases) instead of carrying a local ~55-clause copy — the local table
  # and `H1PoolForwarder`'s had already drifted on 422 ("Unprocessable
  # Content" vs "Unprocessable Entity"). `Plug.Conn.Status.reason_phrase/1`
  # raises for unregistered codes; keep the prior conventional fallback
  # (nginx/Cowboy use the same).
  defp reason_phrase(status) do
    Status.reason_phrase(status)
  rescue
    _ -> "Unknown"
  end

  defp upstream_key_exchange(%{key_exchange: value}), do: value
  defp upstream_key_exchange(_handle), do: nil
end

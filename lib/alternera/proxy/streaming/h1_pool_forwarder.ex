defmodule Alternera.Proxy.Streaming.H1PoolForwarder do
  # The 503 a tenant whose `database_outage_policy` is `:refuse` answers
  # while the recording database is away (`forward_parsed_request/2`).
  @outage_refusal_body "Service unavailable - the proxy's recording database is unreachable and " <>
                         "this tenant refuses traffic until it returns, retry shortly"

  @moduledoc """
  Pool-backed HTTP/1.1 forwarder. Closes FR-017a end-to-end by routing
  inbound HTTP/1.1 requests through `H1ConnectionPool` for upstream
  connection reuse across inbound connections.

  ## Scope (current)

    * Full interception: pipelines, mocks, and spies all run on this path
      (Phase G / T101–T103). The legacy `ByteFaithfulForward` path it replaced
      was deleted in feature 024 (T107) — this is the sole H1 forwarding path.
    * WebSocket handoff: `Connection: upgrade` requests run the streaming WS
      upgrade via `Streaming.WebSocketUpgrade` (T104).
    * Cross-protocol bridging: H1→H2 exchanges dispatch through
      `Bridge.H1ToH2Translator`; the `BridgePolicy` gate runs at connect time.
    * Recording is wired (request/response capture + Observatory emit).

  ## Lifecycle (per inbound connection)

      handle_connection
        loop:
          read_request_head        # blocks on inbound recv
          if WS upgrade → close, exit
          acquire pool for (tenant, host, port, scheme)
          transaction(pool, fn worker ->
            send_request_head(worker, raw_line + raw_headers)
            stream_request_body(worker)   # CL or chunked or none
            recv_response_head(worker)
            forward response head bytes verbatim to inbound
            recv_body_to(worker, inbound)
            confirm_drain(worker)
          end)
          if response or request signals close → exit loop
          else → loop again
  """

  require Logger

  alias Alternera.HeaderUtils
  alias Alternera.LogSafe
  alias Plug.Conn.Status

  alias Alternera.BodyStorage
  alias Alternera.HttpUtils
  alias Alternera.Plugin.Body
  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Proxy.AuthRenewal
  alias Alternera.Proxy.BodySpool
  alias Alternera.Proxy.BridgePolicy
  alias Alternera.Proxy.CertificateErrorRecorder
  alias Alternera.Proxy.ClientGroups
  alias Alternera.Proxy.ClientLimits
  alias Alternera.Proxy.ConnectionRecorder
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.CorrelationHeader
  alias Alternera.Proxy.DraftCall
  alias Alternera.Proxy.ExchangeBuffer
  alias Alternera.Proxy.ExchangeMetadata
  alias Alternera.Proxy.ForwardCall
  alias Alternera.Proxy.ForwardedTarget
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.Hops
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.Interceptors.TestHook
  alias Alternera.Proxy.LingeringClose
  alias Alternera.Proxy.OriginalRequest
  alias Alternera.Proxy.OriginalResponse
  alias Alternera.Proxy.PassthroughStatsCollector
  alias Alternera.Proxy.ProxyHelpers
  alias Alternera.Proxy.RecordedClient
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.RequestEnvironment
  alias Alternera.Proxy.ReverseHeaders
  alias Alternera.Proxy.ReverseSignIn
  alias Alternera.Proxy.Simulated
  alias Alternera.Proxy.SiteCache
  alias Alternera.Proxy.StreamBudget
  alias Alternera.Proxy.Streaming.BodyRateFloor
  alias Alternera.Proxy.Streaming.HeaderFold
  alias Alternera.Proxy.Streaming.PeerClosed
  alias Alternera.Proxy.Streaming.PhaseTask
  alias Alternera.Proxy.Streaming.RetryPolicy
  alias Alternera.Proxy.Streaming.Termination
  alias Alternera.Proxy.TraceContext
  alias Alternera.Proxy.UpstreamFailure
  alias Alternera.ReservedUpstreams
  alias Alternera.Settings.Defaults
  alias Alternera.SSL.ClientIdentityStore
  alias Alternera.SSL.KeyExchange
  alias Alternera.UpstreamUrl

  alias Alternera.Proxy.Streaming.{
    BodyRewrite,
    ExchangeHeads,
    H1ChunkedDecoder,
    H1Connection,
    H1ConnectionPool,
    H1Grammar,
    H2cUpgrade,
    Http1Head,
    InspectionBuffer,
    LocalAnswer,
    MockResponseSteps,
    Recording,
    ResponsePipelineTransforms,
    SpyInjection,
    WebSocketUpgrade
  }

  alias Alternera.Proxy.Streaming.BodyRewrite.Unheld
  alias Alternera.Proxy.Streaming.Bridge.{H1ToH2Translator, HeaderTranslator}

  @recv_timeout_default 30_000

  # The head of the proxy's own text error answers (`send_error/4`).
  @text_error_headers [{"Content-Type", "text/plain; charset=utf-8"}]
  # One source for the cap — `Http1Head` exists so the peek and the serving
  # path cannot enforce different numbers, and a second literal here is exactly
  # the drift it was created to prevent. Resolved at compile time so it can be
  # used in guards.
  @max_request_head_size Http1Head.max_head_bytes()

  # First byte to last of a request head. The same 30 s the reverse ingress
  # gives the first head of a connection (`ReverseProxy.Ingress`).
  @head_deadline_ms 30_000

  # Proxy-control request headers that MUST NOT be forwarded to the upstream
  # origin. The proxy is the sole consumer: `proxy-authorization` carries the
  # client's proxy credentials (or an internal replay token), `proxy-connection`
  # is a hop-control header. Names are compared lowercased (the parsed header
  # list is already lowercased; the raw block is downcased per-line).
  # This list is scrubbed EARLY, before the parsed head is built, so nothing
  # downstream can read a credential the proxy hop owns.
  #
  # `ForwardCall.depth_header/0` is the proxy's own too, and the scrub adds it
  # to this list: a pipeline's Request step sets it on its call
  # (`Proxy.ForwardCall`), and the door reads it into the exchange's starting
  # call depth (`ForwardCall.call_depth/1`) before the scrub drops it.
  @upstream_strip_request_headers ~w(proxy-authorization proxy-connection)

  # Upgrade-offer headers, stripped LATE — at the wire send, not at parse.
  #
  # These must not reach the origin: an h2c-upgrade request that fell through
  # to plain forwarding (tenant disallows inbound h2c, or it arrived over TLS)
  # would otherwise let an h2c-capable upstream honour the Upgrade and start
  # speaking H2 while this forwarder still frames H1 — and a `101` answer put a
  # protocol-switched socket back in the tenant-shared pool for the next
  # client's request to inherit. (`H1Connection` retiring the worker on a
  # relayed `101` is the other half, for an upstream that switches unbidden.)
  #
  # But the proxy must still READ them: `handle_parsed_request/2` dispatches on
  # `parsed.ws_upgrade?` and `H2cUpgrade.detect_upgrade?(parsed.headers)`, both
  # computed from the parsed list AFTER the early scrub. Stripping these there
  # made every WebSocket and h2c upgrade at the forward door undetectable —
  # dispatch silently fell through to plain H1 forwarding. Hence two lists with
  # two timings: own it at the hop, strip it at the wire.
  @upstream_strip_at_send_headers ~w(upgrade http2-settings)

  ## ── public API ─────────────────────────────────────────────────────────

  @spec handle_connection(:gen_tcp.socket() | :ssl.sslsocket(), keyword()) ::
          :ok | :hijacked | {:error, term()}
  def handle_connection(inbound_socket, opts) do
    # Per-connection aggregate counters (`request_count` / `bytes_received`
    # / `bytes_sent`) live in a `:counters` ref created in `init_state/2`
    # and threaded via `state` to every bump site — explicit state, no
    # process-dict keys that could linger on a process that keeps serving
    # other sockets. Flushed to the `inbound_connections` row on close and
    # on `:hijacked` / fallback handoffs (partial pre-handoff counts).
    state = init_state(inbound_socket, opts)

    # Defensive: the dispatcher / CONNECT-MITM tunnel can leave the
    # inbound socket in `packet: :http_bin` mode (Erlang's HTTP packet
    # parser). Our recv path expects raw binaries; with `:http_bin`,
    # `:gen_tcp.recv/2` returns `{:http_request, method, path, version}`
    # tuples and the recv-buffer concat (`state.recv_buffer <> data`)
    # crashes with `ArgumentError: construction of binary failed`.
    # Mirrors `ByteFaithfulForward.handle_connection/5` — necessary on
    # any path that reads raw HTTP bytes from a socket whose prior owner
    # may have been a parse-mode handler.
    _ =
      case state.inbound_transport do
        :tcp -> :inet.setopts(inbound_socket, packet: :raw)
        :tls -> :ssl.setopts(inbound_socket, packet: :raw)
      end

    # A separate call from the `packet: :raw` above on purpose: that one is
    # load-bearing for the recv path, and a transport that refuses these
    # options must not take it down with them.
    bound_inbound_sends(inbound_socket, state.inbound_transport)

    try do
      # Feature 026 (defense in depth): a reverse connection whose fixed
      # upstream is malformed must fail CLOSED, never fall back to the client's
      # Host (which would make the reverse listener an open proxy). An
      # answer-only site's nil upstream is valid. Mirrors the
      # WS path's reverse_dial_override/1. The forward path (reverse == nil) is
      # unaffected. Routed through the same flush/close below via its result.
      result =
        if reverse_upstream_valid?(state) do
          loop(state)
        else
          refuse_invalid_reverse_upstream(state)
        end

      # `:hijacked` (WS upgrade taken over by the relay, or an h2c upgrade
      # taken over by the holder codec) transfers inbound ownership to a
      # downstream handler. Closing here would kill it — but the counters
      # accumulated so far must still be flushed: no downstream owner ever
      # records an inbound close on this row, so without this flush the row
      # stays statless (and "open") forever. `disconnected_at` then reflects
      # the handoff moment — the best signal available once the socket's
      # remaining lifetime belongs to another owner.
      case result do
        :hijacked ->
          flush_inbound_close(state, :handoff)

        _ ->
          flush_inbound_close(state, close_reason_from(result))
          close_inbound_after(state, result)
      end

      # `:idle` only picks the plain close above; to the caller an idle
      # keep-alive connection ended normally.
      if result == :idle, do: :ok, else: result
    rescue
      e ->
        Logger.error("[H1PoolForwarder] crash: " <> Exception.format(:error, e, __STACKTRACE__))
        flush_inbound_close(state, :error)
        close_inbound(state)
        {:error, e}
    end
  end

  defp close_reason_from(:ok), do: :normal
  # A keep-alive client that stops sending did nothing wrong: its connection
  # row records a normal close, not the `:error` a timed-out read once did.
  defp close_reason_from(:idle), do: :normal
  defp close_reason_from({:error, _}), do: :error
  defp close_reason_from(_), do: :normal

  # The body of the proxy's own 404 on an answer-only reverse site
  # (`serve_no_upstream/2`); the H2 holder codec and `WebSocketUpgrade` send
  # the same.
  @no_upstream_body "Not Found"

  # The body of a reverse site's 401 (`serve_unauthenticated/3`); the H2
  # holder codec sends the same.
  @unauthenticated_body "Unauthorized"

  # The body of a reverse site's 429 to an address blocked for failed
  # sign-ins (`serve_sign_in_blocked/3`); the H2 holder codec sends the same.
  @sign_in_blocked_body "Too Many Requests"

  # The body of a reverse site's 403 to a client outside its allowed
  # networks (`serve_source_not_allowed/3`); the H2 holder codec sends the
  # same.
  @source_not_allowed_body "Forbidden"
  @outside_run_body "This login is good for its simulation run's own requests only."
  @loop_detected_body "Loop Detected"

  # Indices into the per-connection `:counters` ref (`state.pool_counters`).
  @ctr_requests 1
  @ctr_bytes_in 2
  @ctr_bytes_out 3
  # Absolute monotonic-microsecond stamps (written with :counters.put/3,
  # not add): when the first request arrived and when request activity last
  # happened. 0 = never (monotonic time is never exactly 0 in practice).
  # Feed the time_to_first_request_ms / idle_ms_at_close diagnostics.
  @ctr_first_req_us 4
  @ctr_last_activity_us 5

  # Bump a connection-aggregate counter. Tolerates states that carry no
  # counters ref (the drain helpers' minimal unit-test state maps) — a
  # missing ref means nothing is being aggregated for this socket.
  defp incr_counter(%{pool_counters: ref}, idx, n)
       when not is_nil(ref) and is_integer(n) and n > 0 do
    :counters.add(ref, idx, n)
  end

  defp incr_counter(_state, _idx, _n), do: :ok

  # Stamp request activity for the timing diagnostics. Called when a parsed
  # request enters the forwarding path (arrival, not completion — TTFR must
  # not include upstream time). Tolerates counter-less test states.
  defp note_request_activity(%{pool_counters: ref}) when not is_nil(ref) do
    now = System.monotonic_time(:microsecond)

    if :counters.get(ref, @ctr_first_req_us) == 0 do
      :counters.put(ref, @ctr_first_req_us, now)
    end

    :counters.put(ref, @ctr_last_activity_us, now)
    :ok
  end

  defp note_request_activity(_state), do: :ok

  # Refresh this connection's ConnectionTracker last_activity so the stale
  # sweep (`cleanup_stale/0`) only kills genuinely idle connections. Before
  # this, nothing on the H1 path ever touched the tracker, so an ACTIVE
  # connection was hard-killed 300s after registration — mid-request kills
  # that leaked StreamBudget claims (this process doesn't trap exits, so the
  # claim's `after` never ran) and dropped live requests. `touch/1` is
  # per-second deduplicated, so per-request/per-chunk call sites are cheap.
  # The con_id lives in Logger metadata, set by the AcceptWorker handler
  # spawn — absent in unit tests, where this is a no-op.
  defp touch_tracker_activity do
    case Logger.metadata()[:con_id] do
      nil -> :ok
      conn_id -> ConnectionTracker.touch(conn_id)
    end
  end

  defp flush_inbound_close(%{inbound_connection_id: nil}, _reason), do: :ok

  defp flush_inbound_close(state, reason) do
    now = System.monotonic_time(:microsecond)
    first_us = :counters.get(state.pool_counters, @ctr_first_req_us)
    last_us = :counters.get(state.pool_counters, @ctr_last_activity_us)
    conn_start = Map.get(state, :conn_start_mono)

    time_to_first_request_ms =
      if first_us != 0 and conn_start, do: div(first_us - conn_start, 1000)

    idle_anchor = if last_us != 0, do: last_us, else: conn_start
    idle_ms_at_close = if idle_anchor, do: div(now - idle_anchor, 1000)

    stats = %{
      request_count: :counters.get(state.pool_counters, @ctr_requests),
      bytes_received: :counters.get(state.pool_counters, @ctr_bytes_in),
      bytes_sent: :counters.get(state.pool_counters, @ctr_bytes_out),
      tenant_id: state.tenant_id,
      # nil-skipped by the recorder when the diagnostics are unavailable
      time_to_first_request_ms: time_to_first_request_ms,
      idle_ms_at_close: idle_ms_at_close
    }

    ConnectionRecorder.record_inbound_close(
      state.inbound_connection_id,
      reason,
      stats
    )
  end

  ## ── state ──────────────────────────────────────────────────────────────

  defp init_state(inbound_socket, opts) do
    transport = socket_transport(inbound_socket)
    # The HttpProxyServer dispatcher reads a first batch of bytes from
    # the inbound socket (to detect protocol / size the request) and
    # passes them through as `:initial_data`. We MUST seed our recv
    # buffer with these — otherwise the first request silently
    # disappears and our recv waits for bytes that never arrive.
    initial = Keyword.get(opts, :initial_data, <<>>)

    # Per-connection aggregate counters (@ctr_requests / @ctr_bytes_in /
    # @ctr_bytes_out). Flushed to the `inbound_connections` row via
    # `flush_inbound_close/2`.
    counters = :counters.new(5, [])
    # The dispatcher reads bytes off the inbound socket BEFORE handing
    # to us. Account for those in the connection-aggregate counter.
    :counters.add(counters, @ctr_bytes_in, byte_size(initial))
    # CONNECT-MITM inbound is TLS — when the dispatcher hands us an SSL
    # socket, the upstream must also be TLS (FR-019b: scheme parity).
    default_upstream =
      if transport == :tls,
        do: :https,
        else: Keyword.get(opts, :upstream_scheme, :http)

    # Feature 026 (T022): reverse-proxy ingress context. nil on the forward
    # path — every reverse-gated branch in this module MUST no-op then.
    # Shape (see `Forwarder` moduledoc): %{site_id:, fixed_upstream:
    # %{scheme:, host:, port:}, host_header_policy:, forward_headers:,
    # client_ip:}. When present, the site's fixed upstream scheme drives
    # TLS-vs-plain upstream dialing — the inbound listener transport says
    # nothing about how the ORIGIN is dialed (a TLS reverse listener may
    # front a plain-HTTP upstream).
    reverse = Keyword.get(opts, :reverse)

    upstream_scheme =
      case reverse do
        %{fixed_upstream: %{scheme: scheme}} when scheme in [:http, :https] ->
          scheme

        _ ->
          Keyword.get(opts, :upstream_scheme, default_upstream)
      end

    # A forward connection serves every request on it as the client it
    # started with: a change to that client closes it
    # (`ConnectionTracker.close_client_connections/2`). A reverse site signs
    # each request in, and a pipeline's own call is no client's connection.
    if is_nil(reverse) and is_nil(Keyword.get(opts, :forward_call)) do
      case Keyword.get(opts, :auth_info) do
        %{client_id: client_id} -> ConnectionTracker.tag_current_client(client_id)
        _none -> true
      end
    end

    # One settings lookup; both timeout fields below start from it. A
    # `:read_timeout_ms` option wins, as `:head_deadline_ms` does (tests).
    read_timeout_ms =
      Keyword.get_lazy(opts, :read_timeout_ms, fn ->
        tenant_read_timeout_ms(Keyword.get(opts, :tenant_id))
      end)

    %{
      inbound_socket: inbound_socket,
      inbound_transport: transport,
      # The client connection's key exchange, for a `key_exchange`
      # condition: asked once, the same for every request on the connection.
      # A pipeline's call (`Proxy.ForwardCall`) arrives on a loopback socket
      # and takes its calling exchange's instead.
      client_key_exchange: client_key_exchange(inbound_socket, Keyword.get(opts, :forward_call)),
      tenant_id: Keyword.get(opts, :tenant_id),
      client_ip: Keyword.get(opts, :client_ip),
      upstream_scheme: upstream_scheme,
      reverse: reverse,
      # The inbound connection's `ConnectionRecorder` UUID. Threaded
      # from the dispatcher's ctx → Forwarder.dispatch_h1_via_pool →
      # this opts. Emitted on the http_exchange row's
      # `inbound_connection_id` so operators can join exchanges to the
      # inbound connection's TLS metadata, lifetime, etc.
      inbound_connection_id: Keyword.get(opts, :inbound_connection_id),
      # Threaded so the recording path attributes exchanges to the
      # authenticated client.
      auth_info: Keyword.get(opts, :auth_info),
      # The connection's own `auth_info`. On a reverse site that signs
      # clients in, each request starts from it and adds its own client
      # (`sign_in/2`), so one request's client never carries over to the
      # next request of a keep-alive connection.
      connection_auth_info: Keyword.get(opts, :auth_info),
      # A pipeline's Request step served on a connection of its own
      # (`Proxy.ForwardCall`): `%{exchange_id:, parent_exchange_id:,
      # trace_id:, report: {pid, ref}, ...}`, nil for every client
      # connection. See `report_failure/3`.
      forward_call: Keyword.get(opts, :forward_call),
      # How long a request head may take from its first byte to its last
      # (see `keep_reading_head/3`).
      head_deadline_ms: Keyword.get(opts, :head_deadline_ms, @head_deadline_ms),
      # Per-tenant inbound read timeout (`read_timeout_ms`), resolved once.
      # Used for all inbound-client recv calls; falls back to the 30s default
      # when the tenant has no override. Previously these reads ignored the
      # setting and always waited the hardcoded default.
      read_timeout_ms: read_timeout_ms,
      # The read timeout the CURRENT request runs under: the tenant's value,
      # or a matched pipeline's `timeout_ms` override for this one
      # request (`apply_request_overrides/2`, set after rule evaluation and
      # reset per request). Everything scoped to one exchange — the upstream
      # response reads, the request-body floor, the bridge's idle guard —
      # reads this; the inbound head read of the NEXT request on a keep-alive
      # connection reads `read_timeout_ms`, since rules have not run for it.
      effective_read_timeout_ms: read_timeout_ms,
      # Per-tenant inbound request-body rate floor (bytes/sec, 0 = off) — the
      # other half of the `BodyRateFloor` every body loop below reads under.
      # `body_floor` is (re)started at each body loop's entry; see
      # `start_body_floor/1`.
      body_min_rate: tenant_body_min_rate(Keyword.get(opts, :tenant_id)),
      body_floor: nil,
      recv_buffer: initial,
      # The held start of a request body that streams on after all, read
      # before the socket (`put_back_held/2`): a file descriptor, or nil.
      inbound_prefix: nil,
      pool_counters: counters,
      # Anchor for the time-to-first-request / idle-at-close diagnostics.
      conn_start_mono: System.monotonic_time(:microsecond)
    }
  end

  ## ── main loop ──────────────────────────────────────────────────────────

  # Returns what `handle_connection/2` closes the connection on: `:ok`,
  # `:hijacked`, `{:error, reason}`, or `:idle` for a keep-alive connection
  # that sent no next request. `:idle` exists only to pick the plain close
  # there, which hands its caller `:ok`; nothing outside should match on it.
  # The parts of a call that may carry stamped secret references.
  @call_secret_parts [:url, :request_headers, :request_body]

  defp loop(state) do
    # The last request's environment goes before the next head is read, so
    # a request refused before it gets its own is not recorded in it
    # (`Proxy.RequestEnvironment.forget/1`).
    state = %{state | auth_info: RequestEnvironment.forget(state.auth_info)}

    case read_request_head(state) do
      {:ok, parsed, state} ->
        # A parsed request head is request ARRIVAL — the single stamp point
        # for the time-to-first-request / idle-at-close diagnostics, covering
        # every branch below (forward, mock, ws/h2c handoff).
        note_request_activity(state)
        touch_tracker_activity()

        # Feature 026 (T022): in reverse mode the site's fixed upstream is
        # the DIAL baseline only — it is applied late (top of `forward/2`,
        # and just before the WS/h2c handoffs) so that the rule engine and
        # mock/test matching below run against the CLIENT-FACING identity
        # (`parsed.host/port` = the site hostname the client requested),
        # not the origin IP the site dials. A rewrite_host/rewrite_url rule
        # still wins: `apply_reverse_baseline/2` no-ops when the rules
        # moved the target. `parsed.original_host/original_port/
        # original_host_header` were captured at parse time and keep the
        # client-facing identity for recording. Everything is a no-op when
        # `state.reverse` is nil (forward path).
        case route_check(state, parsed) do
          :ok ->
            handle_parsed_request(state, parsed)

          {:refuse, status, reason, detail} ->
            refuse_route(state, status, reason, detail)
        end

      {:error, :closed} ->
        :ok

      # The connection sat idle for `read_timeout_ms` with no byte of a next
      # request. Closed without a response, as haproxy and nginx close an
      # idle keep-alive connection: there is no request to answer, and a
      # client that pools connections may write its next request just as
      # the close goes out and read an unasked 400 as that request's answer
      # (Alternera Store: a Camel route's bank file was quarantined on one).
      {:error, :idle_timeout} ->
        Logger.debug(
          "[H1PoolForwarder] keep-alive connection idle for #{state.read_timeout_ms} ms, closed"
        )

        :idle

      {:error, reason} ->
        Logger.warning("[H1PoolForwarder] request head read failed: #{inspect(reason)}")

        # Malformed request line / oversize head / parse failure. Send a
        # status so well-behaved clients can distinguish a parse error from a
        # half-open TCP socket. `send_error_safe` is best-effort — if the
        # socket is already gone we still close cleanly.
        send_error_safe(state, head_failure_status(reason))
        {:error, reason}
    end
  end

  # `431 Request Header Fields Too Large` when the header FIELDS are what blew
  # a cap, `400` for everything else. The distinction is not cosmetic: 431
  # tells a client its headers are the problem and that shrinking them helps,
  # which is actionable, where 400 says the request was malformed — a claim
  # that is simply false about a well-formed request carrying a big cookie.
  # (`:request_head_too_large` can also be an oversized request LINE, which
  # the reverse door separates; here the head is not decomposed far enough to
  # tell, and fields are overwhelmingly the likelier cause.)
  defp head_failure_status(reason)
       when reason in [:too_many_headers, :header_too_large, :request_head_too_large],
       do: 431

  defp head_failure_status(:unsupported_http_version), do: 505

  defp head_failure_status(reason)
       when reason in [:head_deadline_exceeded, :head_read_timeout],
       do: 408

  defp head_failure_status(_), do: 400

  # Feature 026. `ReverseProxy.Ingress` routes the request that OPENS a
  # connection: it refuses `CONNECT`, requires a `Host` and resolves the site
  # the connection is pinned to. Every later request on a keep-alive
  # connection is read here and never passes the ingress, so each request is
  # held to the same route (the first is checked twice, at the cost of a
  # table lookup). Without this a later request could carry any `Host`: rules
  # and mocks match on it, the `:preserve` policy forwards it and
  # `X-Forwarded-Host` repeats it, all under the pinned site's tenant.
  # `H2HolderCodec.reverse_authority_admission/2` is the per-stream
  # equivalent.
  #
  # The lookup reads the live vhost table, so a site that is disabled or
  # deleted while the connection is open is refused at its next request. A
  # reverse context without a `site_id` matches no site and is refused too.
  # The forward door: the form of the target is checked, and a `CONNECT` is
  # refused. `HttpProxyServer` takes the `CONNECT` that opens a connection
  # to `Proxy.Connect`, so one read here is a later request of a keep-alive
  # connection or a request inside an intercepted tunnel. Forwarded like any
  # other request it went to the `Host` header's upstream on a pooled
  # connection, and an upstream answering `200` with `Content-Length: 0`
  # (a chained proxy) had opened a tunnel on a socket this forwarder then
  # put back in the tenant's pool for the next request to be written into
  # (RFC 9110 §9.3.6: a 2xx answer to `CONNECT` has no framing, the
  # connection is a tunnel). 405 and close; a client that wants another
  # tunnel opens another connection.
  defp route_check(%{reverse: nil}, parsed) do
    cond do
      parsed.method == "CONNECT" ->
        {:refuse, 405, :connect_refused,
         "CONNECT #{inspect(parsed.target)} after the request that opened the connection"}

      not H1Grammar.served_request_target?(parsed.target) ->
        {:refuse, 400, :invalid_request_target,
         "request target #{inspect(parsed.target)} in a form this door does not serve"}

      true ->
        :ok
    end
  end

  defp route_check(%{reverse: reverse} = state, parsed) do
    pinned_site_id = Map.get(reverse, :site_id)
    host_header = parsed.original_host_header

    cond do
      parsed.method == "CONNECT" ->
        {:refuse, 405, :connect_refused, "CONNECT #{inspect(parsed.target)} is never tunneled"}

      # See `H1Grammar.served_request_target?/1`: the authority check below
      # reads `http(s)://` targets only.
      not H1Grammar.served_request_target?(parsed.target) ->
        {:refuse, 400, :invalid_request_target,
         "request target #{inspect(parsed.target)} in a form this door does not serve"}

      # A malformed value was refused at parse (`validate_host_framing/2`).
      not is_binary(host_header) ->
        {:refuse, 400, :invalid_host_field, "absent Host field (RFC 9112 §3.2)"}

      true ->
        {header_host, _port} = host_from_value(host_header, 0)

        case reverse_site_relation(state, header_host, pinned_site_id) do
          :pinned ->
            # An absolute-form target is routed by its own authority, which
            # `upstream_target/3` put in `parsed.host`.
            if parsed.host == header_host or
                 reverse_site_relation(state, parsed.host, pinned_site_id) == :pinned do
              :ok
            else
              {:refuse, 421, :foreign_authority,
               "absolute-form target #{inspect(parsed.target)} names a foreign authority"}
            end

          :other_site ->
            {:refuse, 421, :pinned_site_mismatch,
             "Host #{inspect(host_header)} names another site"}

          :no_match ->
            {:refuse, 421, :unknown_host, "unknown Host #{inspect(host_header)}"}
        end
    end
  end

  # A request the app itself sends to a site (`Proxy.ForwardCall`'s `:door`),
  # which need not be served to clients: the one host it was sent to.
  defp reverse_site_relation(%{forward_call: %{site_host: site_host}}, host, pinned_site_id)
       when is_binary(site_host) do
    if HeaderUtils.lower?(host, site_host), do: :pinned, else: site_relation(host, pinned_site_id)
  end

  defp reverse_site_relation(_state, host, pinned_site_id),
    do: site_relation(host, pinned_site_id)

  defp site_relation(host, pinned_site_id) do
    case SiteCache.match(host) do
      {:ok, %{site_id: ^pinned_site_id}} -> :pinned
      {:ok, _other_site} -> :other_site
      :no_match -> :no_match
    end
  end

  # The same answer and the same count the ingress gives the same request
  # when it opens a connection: logged, counted as a front-door refusal of
  # the pinned site's tenant, not recorded as an exchange, connection closed.
  defp refuse_route(%{reverse: nil} = state, status, reason, detail) do
    Logger.warning(
      "[H1PoolForwarder] request refused: #{detail} " <>
        "(tenant=#{inspect(state.tenant_id)} client=#{inspect(state.client_ip)}) -> #{status}"
    )

    send_error_safe(state, status)
    {:error, reason}
  end

  defp refuse_route(state, status, reason, detail) do
    site_id = Map.get(state.reverse, :site_id)

    Logger.warning(
      "[H1PoolForwarder] reverse request refused: #{detail} " <>
        "(tenant=#{inspect(state.tenant_id)} site=#{inspect(site_id)} " <>
        "client=#{inspect(state.client_ip)}) -> #{status}"
    )

    :telemetry.execute(
      [:alternera, :reverse_proxy, :refused],
      %{count: 1},
      %{status: status, reason: reason, tenant_id: state.tenant_id, site_id: site_id}
    )

    send_error_safe(state, status, "")
    :ok
  end

  defp handle_parsed_request(state, parsed) do
    cond do
      # First of all: an h2c upgrade or a WebSocket handshake is no way round.
      Simulated.outside_run?(state.auth_info, Map.get(parsed, :simulation)) ->
        serve_outside_run(state, parsed)

      # A request with the WebSocket handshake headers is still a request:
      # any client can add them to a plain GET, and an upstream that does not
      # speak WebSocket answers it as the GET it also is. It therefore goes
      # through the rule engine and the mock matcher like any other, and
      # leaves for the WebSocket handoff where a request that matched no mock
      # would be forwarded (`forward_after_mock_check/2`).
      parsed.ws_upgrade? ->
        forward_parsed_request(state, parsed)

      # No rule engine runs on the h2c handoff branch, so the reverse dial
      # baseline is resolved here (unconditionally — nothing could have
      # rewritten the target yet). The forward branch resolves it in
      # `forward/2`, AFTER rules/mocks matched the client-facing identity.
      #
      # RFC 7540 §3.2: the h2c Upgrade mechanism is defined for CLEARTEXT
      # HTTP only — over TLS, HTTP/2 is negotiated via ALPN, never Upgrade.
      # `H1PoolForwarder` also serves CONNECT-MITM'd TLS inner requests, so
      # gate on the inbound socket actually being plaintext; an `Upgrade:
      # h2c` inside a TLS tunnel falls through to plain H1 forwarding.
      #
      # Never on the reverse door. The upgraded connection is served by
      # `H2HolderCodec`, and this handoff carries no `:reverse` context: the
      # codec would run it as a forward connection, with no pinned site, no
      # fixed upstream and no per-stream `:authority` check, for a client
      # that never authenticated. The plain reverse listener speaks
      # HTTP/1.1 only (a prior-knowledge preface is answered 505), so the
      # offer is ignored, which RFC 9110 §7.8 allows, and the request is
      # forwarded as the HTTP/1.1 request it also is.
      #
      # Nor for a request that named a draft: what is upgraded is served as
      # HTTP/2 from its first stream, which carries no header the head had
      # taken out, and would run Live. It is served as HTTP/1.1. Nor for a
      # simulated request, whose stream would be a second arrival.
      is_nil(state.reverse) and state.inbound_transport == :tcp and
        not is_map_key(parsed, :presented_draft) and
        not is_map_key(parsed, :simulation) and
        H2cUpgrade.detect_upgrade?(parsed.headers) and
          tenant_allows_h2c_inbound?(state.tenant_id) ->
        # Feature 024 Phase D (T058): h2c upgrade dispatch. The
        # upgrade module owns the socket from here — sends 101,
        # reads preface, injects stream 1, hands off to
        # H2HolderCodec which runs the connection to its natural
        # close. When the tenant doesn't allow h2c inbound (or the request
        # arrived over TLS), fall through to the regular H1 forward path.
        handoff_to_h2c_upgrade(state, apply_reverse_baseline(state, parsed))

      true ->
        forward_parsed_request(state, parsed)
    end
  end

  # A tenant that refuses traffic while the recording database is away
  # and the exchange buffer is above its mark (`ExchangeBuffer.refusing?/1`,
  # `Proxy.RecordingOutage`) gets a 503 with Retry-After before anything is
  # matched or dialled, and the connection closes with the body unread.
  # Not recorded: the row would be shed at the same mark; the refusal is
  # counted against the tenant instead.
  defp forward_parsed_request(state, parsed) do
    if ExchangeBuffer.refusing?(state.tenant_id) do
      RecordingOutage.count_shed(state.tenant_id, :refused)
      send_error(state, 503, @outage_refusal_body)
      {:ok, :close, state}
    else
      forward_admitted_request(state, parsed)
    end
  end

  # A reverse site that signs clients in decides first, before the request
  # is matched, mocked, recorded with a client or dialled
  # (`Proxy.ReverseSignIn`). The connection's `auth_info` is the start of
  # every request's; a signed-in client is merged into it, and the
  # credential removed from the head so no step, recording or upstream
  # sees it.
  #
  # A credential that is presented and fails counts against the client
  # address in the site's own bucket of `AuthRateLimiter`
  # (`AuthRateLimiter.site_key/2`), as a wrong password does at the forward
  # door. A request from an address blocked for too many is answered 429
  # unless its credential signs in (`ReverseSignIn.check_blocked/3`): every
  # client behind a balancer shares its address, and a good key is no guess.
  #
  # A client that goes on is counted against its usage plan
  # (`limited_request/3`) before anything else runs.
  #
  # Before any of it, a site that states the forwarded headers drops the
  # client's word about the rest of that family (`X-Forwarded-Prefix`,
  # `X-Original-URL`: `ReverseHeaders.client_forwarding?/1`), so no
  # condition or step reads it and a step may set one itself. What was
  # dropped rides in `parsed.dropped_forwarding` to the recording, which
  # keeps it apart from the request's headers
  # (`Recording.start_stream/1`'s `:dropped_request_headers`).
  #
  # A request of a simulation run (`Proxy.Simulated`) carries its run from
  # here on, whatever comes of it.
  defp forward_admitted_request(state, parsed),
    do: forward_admitted_at(put_simulation(state, parsed), parsed)

  defp put_simulation(state, parsed),
    do: %{state | auth_info: Simulated.put(state.auth_info, Map.get(parsed, :simulation))}

  defp forward_admitted_at(%{reverse: %{} = reverse} = state, parsed) do
    parsed = drop_client_forwarding(parsed, reverse)
    hops = Hops.inbound(parsed.headers)

    if Hops.loop?(hops),
      do: serve_loop_detected(state, parsed, hops),
      else: sign_in_request(state, Map.put(parsed, :alternera_hops, hops), reverse)
  end

  # The forward door: only a client's own plan applies, counted in the
  # `forward` bucket (`Proxy.ClientLimits`).
  defp forward_admitted_at(state, parsed),
    do: limited_request(state, parsed, state.client_ip)

  defp drop_client_forwarding(parsed, %{forward_headers: true} = reverse) do
    case ReverseHeaders.drop_client_forwarding(parsed.headers) do
      {:ok, headers, dropped} ->
        # A key header named as one of the family is not recorded.
        parsed
        |> put_request_head(headers)
        |> Map.put(:dropped_forwarding, ReverseSignIn.strip_key_header(reverse, dropped))

      :unchanged ->
        parsed
    end
  end

  defp drop_client_forwarding(parsed, _reverse), do: parsed

  defp sign_in_request(state, parsed, reverse) do
    state =
      put_simulation(
        %{state | auth_info: Map.get(state, :connection_auth_info, state.auth_info)},
        parsed
      )

    client_ip = Map.get(reverse, :client_ip) || state.client_ip
    limiter_key = sign_in_limiter_key(reverse, client_ip)

    site = Simulated.sign_in_at(reverse, state.auth_info, Map.get(parsed, :trace_id))

    case sign_in_result(site, sign_in_headers(state, parsed), state.tenant_id, limiter_key) do
      :blocked ->
        serve_sign_in_blocked(state, parsed, limiter_key)

      result when result in [:open, :anonymous] ->
        limited_request(state, parsed, client_ip)

      {outcome, identity, drop} when outcome in [:signed_in, :passed_on] ->
        state = %{state | auth_info: Map.merge(state.auth_info || %{}, identity)}
        parsed = put_request_head(parsed, Enum.reject(parsed.headers, &(elem(&1, 0) in drop)))
        limited_request(state, parsed, client_ip)

      {:failed, detail} ->
        AuthRateLimiter.record_failure(limiter_key)
        serve_unauthenticated(state, parsed, detail)

      {:forbidden, detail} ->
        serve_source_not_allowed(state, parsed, detail)

      {:refuse, detail} ->
        serve_unauthenticated(state, parsed, detail)
    end
  end

  defp sign_in_result(reverse, headers, tenant_id, limiter_key) do
    if ReverseSignIn.signs_in?(reverse) and AuthRateLimiter.blocked?(limiter_key),
      do: ReverseSignIn.check_blocked(reverse, headers, tenant_id, limiter_key),
      else: ReverseSignIn.check(reverse, headers, tenant_id)
  end

  # What the sign-in check reads. A call served in process may carry its
  # credential as a reference stamped with the call's token (a request
  # Replay prepared with a pipeline, `Pipelines.PreparedRequest`): the check
  # alone gets the value, and the request goes on with the reference. The
  # environment is worked out here since `put/2` runs after sign-in. A
  # request a simulation prepared carries its credential the same way.
  defp sign_in_headers(state, %{simulation: %{secret_token: token}} = parsed)
       when is_binary(token),
       do: resolved_sign_in_headers(state, parsed, token)

  defp sign_in_headers(%{forward_call: %{secret_token: token}} = state, parsed)
       when is_binary(token),
       do: resolved_sign_in_headers(state, parsed, token)

  defp sign_in_headers(_state, parsed), do: parsed.headers

  defp resolved_sign_in_headers(state, parsed, token) do
    auth_info = RequestEnvironment.put(state.auth_info, reverse_site_id(state))
    owner = PipelineHook.secret_owner(state.tenant_id, auth_info)

    case PipelineHook.resolve_headers(parsed.headers, owner, token) do
      {:ok, headers} ->
        headers

      {:error, reason} ->
        Logger.warning("Sign-in of an in-app call: a secret did not resolve: #{reason}")
        parsed.headers
    end
  end

  defp sign_in_limiter_key(%{site_id: site_id}, client_ip) when is_binary(site_id),
    do: AuthRateLimiter.site_key(site_id, client_ip)

  defp sign_in_limiter_key(_reverse, client_ip), do: client_ip

  # Whose secrets the request's writes resolve: its environment's
  # (`PipelineHook.secret_owner/2`).
  defp secret_owner(state), do: PipelineHook.secret_owner(state.tenant_id, state.auth_info)

  defp reverse_site_id(%{reverse: %{site_id: site_id}}), do: site_id
  defp reverse_site_id(_state), do: nil

  # The client's usage plan at this site (`Proxy.ClientLimits`): a client
  # over its rate or quota is answered 429 with `Retry-After` and the
  # RateLimit fields, before any pipeline, mock or upstream; one that
  # passes carries the fields to its response when the site asks for them
  # (`put_limit_fields/2`). A simulation's own request is not counted: it is
  # the client's in name alone.
  defp limited_request(state, parsed, client_ip) do
    scope = Map.get(state, :reverse) || :forward

    {result, plan_id} =
      if Simulated.own?(state.auth_info),
        do: {:unlimited, nil},
        else: ClientLimits.check_with_plan(state.tenant_id, scope, state.auth_info, client_ip)

    # The plan goes on the recording, a refused request's too
    # (`Proxy.RecordedClient`), and so does the environment the request
    # runs in, which its pipelines read their variables in
    # (`Proxy.RequestEnvironment`).
    auth_info =
      state.auth_info
      |> RecordedClient.put_plan(plan_id)
      |> RequestEnvironment.put(reverse_site_id(state))

    state = %{state | auth_info: auth_info}

    case result do
      :unlimited ->
        draft_checked_request(state, parsed, client_ip)

      {:ok, fields} ->
        state
        |> draft_checked_request(put_limit_fields(state, parsed, fields), client_ip)

      {:refuse, reason, _retry_after_ms, fields} ->
        serve_client_limited(state, parsed, reason, fields)
    end
  end

  defp put_limit_fields(%{reverse: %{rate_limit_fields: true}}, parsed, [_ | _] = fields),
    do: Map.put(parsed, :answer_fields, fields)

  defp put_limit_fields(_state, parsed, _fields), do: parsed

  # What the proxy writes on the final answer in place of the answer's own:
  # the client's RateLimit fields, which describe the plan this proxy
  # enforces, and a draft call's (`DraftCall.answer_fields/1`). An answer
  # that names what ran without being a draft call's loses that field.
  defp add_answer_fields(
         %{answer_fields: fields} = parsed,
         resp_headers,
         raw_resp_head
       ) do
    names = DraftCall.replaced(fields)
    headers = Enum.reject(resp_headers, &(elem(&1, 0) in names)) ++ fields
    head = rebuild_resp_head(raw_resp_head, restore_response_header_case(parsed, headers))
    {headers, head}
  end

  defp add_answer_fields(parsed, resp_headers, raw_resp_head) do
    if List.keymember?(resp_headers, DraftCall.ran_header(), 0),
      do: add_answer_fields(Map.put(parsed, :answer_fields, []), resp_headers, raw_resp_head),
      else: {resp_headers, raw_resp_head}
  end

  # The draft an `Alternera-Draft` header names (`Proxy.DraftCall`), after
  # the client signed in and was counted, so a client that may not call is
  # told nothing about the token. Refused, no pipeline, mock or upstream
  # sees the request, and it is recorded as `proxy_refused` /
  # `draft_not_accepted`.
  defp draft_checked_request(state, %{presented_draft: presented} = parsed, client_ip) do
    door = %{
      tenant_id: state.tenant_id,
      client_ip: client_ip,
      accepted?: DraftCall.accepted_at?(state.reverse),
      signed_in?: ClientGroups.signed_in?(state.auth_info)
    }

    case DraftCall.check(presented, door) do
      {:ok, draft} ->
        state = %{state | auth_info: DraftCall.put(state.auth_info, draft)}
        fields = client_fields(parsed) ++ DraftCall.answer_fields(state.auth_info)
        admitted_request(state, Map.put(parsed, :answer_fields, fields))

      {:refuse, refusal} ->
        serve_draft_refused(state, parsed, refusal)
    end
  end

  defp draft_checked_request(state, parsed, _client_ip), do: admitted_request(state, parsed)

  defp admitted_request(state, parsed) do
    # RFC 7231 §5.1.1: `Expect: 100-continue` makes the client
    # wait for an interim 100 before sending the body. We handle
    # this inline at the proxy boundary so the upstream doesn't
    # need to participate — strip the Expect header before
    # forwarding so the upstream sees a plain request.
    parsed = maybe_handle_100_continue(state, parsed)

    cond do
      assistant_traffic?(state) -> forward_assistant_traffic(state, parsed)
      Simulated.of(state.auth_info) -> dispatch_simulated(state, parsed)
      true -> pipelines_then_dispatch(state, parsed)
    end
  end

  # What answers a simulated request is settled here, on the identity the
  # client gave it, before a pipeline runs: the run's mocks answer in the
  # place of the whole system, its pipelines included. Any other goes the
  # ordinary way, up to the dial (`simulation_refusal/2`).
  defp dispatch_simulated(state, parsed) do
    background? = match?(%{forward_call: %{candidates: [_ | _]}}, state)

    auth_info =
      Simulated.decide(state.auth_info, build_pipeline_request(state, parsed), background?)

    state = %{state | auth_info: auth_info}

    if Simulated.of(auth_info).answer == :mock,
      do: dispatch_after_pipelines(apply_request_overrides(state, parsed), parsed),
      else: pipelines_then_dispatch(state, parsed)
  end

  # The assistant's own model call is recorded, not acted on: the tenant's
  # pipelines, mocks and spies are written for its own traffic, and one that
  # matched would change or answer the assistant's call. The upstream gets
  # the assistant's ten-minute wait rather than the tenant's read timeout: a
  # local model can think longer than a minute before its first token.
  @assistant_traffic_read_timeout_ms 600_000

  defp forward_assistant_traffic(state, parsed) do
    timeout_ms = max(state.read_timeout_ms, @assistant_traffic_read_timeout_ms)
    forward_after_mock_check(%{state | effective_read_timeout_ms: timeout_ms}, parsed)
  end

  defp pipelines_then_dispatch(state, parsed) do
    # T102 (Phase G): pipeline engine. Runs BEFORE T101
    # URL/header-only mock dispatch so that header-mutation rules
    # apply to the *pre-TestExecutor* headers — matching H2's
    # `dispatch_new_stream/4` ordering (T010 before T009). On
    # `{:transformed, parsed}` the mutated headers are threaded into
    # both mock dispatch and upstream forwarding.
    #
    # A rule with a body condition can need the body before it can be
    # decided (`Pipelines.BodyMatch`): it is read off the socket here,
    # still before any upstream is dialled, and the test match reuses it.
    case run_pipeline_engine(state, parsed) do
      {:read_body, parsed} ->
        read_body_for_pipelines(state, parsed)

      {_rule_outcome, parsed} ->
        # A pipeline that answered the request (a Respond step, On error),
        # or failed it with nothing to answer, ends it here: no mock is
        # consulted and no upstream is dialled (`Streaming.LocalAnswer`);
        # a spy that matches the request watches the answer.
        case LocalAnswer.request_stop(meta_of(parsed)) do
          nil -> dispatch_after_pipelines(apply_request_overrides(state, parsed), parsed)
          stop -> serve_pipeline_answer(state, parsed, stop, :drain)
        end
    end
  end

  # Per-request configuration overrides from the matched pipelines
  # (`parsed.metadata.directives`, the directives merged by
  # `Pipelines.Runner.merge_directives/1`). The timeout is the only one that lives on
  # `state`, because the sites that read it have no `parsed` in scope; the
  # protocol preference and the retry policy are read from `parsed` where
  # they are decided (`forward_with_bridge_decision/2`, `retry_permitted?/2`).
  # Reset on every request so an override never leaks onto the next
  # request of a keep-alive connection.
  defp apply_request_overrides(state, parsed) do
    timeout_ms =
      case request_override(parsed, :timeout_ms) do
        ms when is_integer(ms) and ms > 0 -> ms
        nil -> state.read_timeout_ms
      end

    %{state | effective_read_timeout_ms: timeout_ms}
  end

  defp request_override(parsed, key), do: Map.get(meta_of(parsed).directives, key)

  # The post-mock-check forwarding tail. Extracted so the URL/header-only
  # mock-served branch and the no-mock branch share one implementation.
  # `request_count` increments only for requests we actually handled to
  # completion (success OR proxy-synthesized 502 / 503 / 504); WS-upgrade
  # / auto-mock fallbacks return before forward/2 dispatches and get
  # re-counted by the legacy handler.
  defp forward_after_mock_check(state, %{ws_upgrade?: true} = parsed) do
    # Rules have run and no mock answered. The reverse dial baseline is
    # resolved now, as `forward/2` does for a plain request; a rule that
    # rewrote the scheme moves the WebSocket dial with it. On a reverse
    # connection `WebSocketUpgrade` dials the site's fixed upstream whatever
    # a rule rewrote.
    state =
      case Map.get(parsed, :rewritten_scheme) do
        nil -> state
        scheme -> %{state | upstream_scheme: scheme}
      end

    parsed = apply_reverse_baseline(state, parsed)

    case simulation_refusal(state, parsed) do
      nil -> handoff_to_legacy_for_ws(state, parsed)
      refusal -> state |> serve_local_refusal(parsed, refusal) |> settle_forwarded(state)
    end
  end

  defp forward_after_mock_check(state, parsed) do
    case transform_request_body(state, parsed) do
      {:ok, state, parsed} ->
        # A request body step answered or failed: served with the body
        # already read, no upstream contact.
        case PipelineHook.stop(exchange_of(parsed)) do
          nil ->
            forward_transformed(state, parsed)

          stop ->
            result =
              serve_pipeline_answer(state, parsed, stop, {:read, request_body_read(parsed)})

            release_held_bodies(parsed)
            result
        end

      :failed ->
        :ok
    end
  end

  defp request_body_read(parsed), do: Map.get(parsed, :prebuffered_body) || <<>>

  # The bodies the exchange held are released once it is done, before the
  # connection loops to its next request.
  defp forward_transformed(state, parsed) do
    result = forward(state, parsed)
    release_held_bodies(parsed)
    settle_forwarded(result, state)
  end

  defp settle_forwarded(result, state) do
    case result do
      {:ok, :keep_alive, state} ->
        incr_counter(state, @ctr_requests, 1)
        loop(state)

      {:ok, :close, _state} ->
        incr_counter(state, @ctr_requests, 1)
        :ok

      {:error, _} = err ->
        # `forward/2` returns `{:error, _}` only after one of the
        # `emit_failure_recording` paths already ran — that means
        # an exchange row exists for this attempt, so the
        # connection's `total_request_count` should reflect it.
        incr_counter(state, @ctr_requests, 1)
        err
    end
  end

  ## ── T103: body-matcher inspection (pre-upstream) ──────────────────────

  # Post-rule mock/spy dispatch. The request is matched on its head first
  # (`BodyMatch.decide/3`), and that answers which of two paths it takes:
  #
  #   * `:read_body` — the tenant allows body matching and the body decides
  #     which test matches. Buffer it off the inbound socket, up to
  #     `body_match_max_bytes`, and run `TestExecutor` against the decoded
  #     view. A body over the cap is not read: the request is matched on its
  #     head with body conditions failing, and the skip is reported.
  #
  #   * everything else — the head match stands, and its result is carried
  #     into the mock dispatch BEFORE any upstream connection is acquired.
  #     No body is read for matching. Mirrors
  #     `H2HolderCodec.dispatch_after_pipelines/4`.
  defp dispatch_after_pipelines(state, parsed) do
    cond do
      # Auto-mock CREATE/UPDATE/DELETE requests must reach upstream so the
      # post-emit `dispatch_auto_mock` hook captures the REAL response —
      # never short-circuit them on an existing mock (an UPDATE would
      # otherwise re-record the stale mock, and the upstream route would
      # never be hit). Mirrors the legacy path skipping `TestExecutor` when
      # `auto_mock_action != nil` (`http_proxy_server.ex`). The headers of a
      # reverse client, or of a client that is not opted in, are not
      # acted on, so such a request is matched like any other.
      TestHook.mutation?(parsed.headers, state.reverse, state.auth_info, state.tenant_id) ->
        forward_after_mock_check(state, parsed)

      is_nil(state.tenant_id) ->
        dispatch_url_header_mock(state, parsed)

      # Nothing to match: the request the matcher reads is not built. The
      # request records the miss the matcher would have answered.
      TestHook.skip_matching?(state.auth_info, state.tenant_id) ->
        forward_after_mock_check(state, add_test_matching(parsed, 0, :no_host_tests))

      true ->
        head_match = head_match(state, parsed)
        dispatch_head_match(state, put_head_match_timing(parsed, head_match), head_match)
    end
  end

  # The head match's lookups open the request's test decision window
  # (`test_matching_time_us`); a body read for matching adds its own lookup
  # to it (`run_body_match/3`, or the over-cap fallback in
  # `maybe_serve_url_header_mock/3`).
  defp put_head_match_timing(parsed, {:read_body, lookup_us, mode}),
    do: add_test_matching(parsed, lookup_us, mode)

  defp put_head_match_timing(parsed, {:head, _request, _result, lookup_us, mode}),
    do: add_test_matching(parsed, lookup_us, mode)

  # Every lookup made for the request adds its time; the mode is the last
  # one's. Held in `parsed.metadata`, which every recording site threads
  # into the exchange row. A matcher that raised (nil mode) adds nothing:
  # the request records as one that never reached matching.
  defp add_test_matching(parsed, _lookup_us, nil), do: parsed

  defp add_test_matching(parsed, lookup_us, mode) do
    update_meta(parsed, fn meta ->
      meta
      |> ExchangeMetadata.put(:test_matching_time_us, lookup_us)
      |> ExchangeMetadata.put(:test_matching_mode, mode)
    end)
  end

  defp dispatch_head_match(state, parsed, {:read_body, _lookup_us, _mode}) do
    cap = body_match_cap(state)

    if body_within_cap?(parsed, cap) do
      inspect_body_then_forward(state, parsed)
    else
      # Declared larger than the cap. The body is not read, so the body
      # condition that made this request a candidate cannot match; the skip
      # is reported, and the request is matched on its head.
      emit_body_inspection_skipped(state, parsed, declared_body_size(parsed), :over_cap, cap)
      dispatch_url_header_mock(state, parsed)
    end
  end

  defp dispatch_head_match(
         state,
         parsed,
         {:head, _request, _result, _lookup_us, _mode} = head_match
       ) do
    dispatch_url_header_mock(state, parsed, head_match)
  end

  # The request as the matcher sees it before the body is read: the ORIGINAL
  # client-facing identity (pre-rewrite), the same one recording and auto-mock
  # creation use — see `with_original_identity/2`.
  #
  # The exchange record id rides along as `request[:id]` so a mock execution
  # recorded inside TestExecutor links to the exchange row
  # (`test_executions.http_exchange_id`). On a mock match the SAME id becomes
  # the recording record_id (see `start_mock_recording/2`); for spy/no-match
  # it is unused. Mirrors `H2HolderCodec.run_test_executor/4`. It is the
  # request's id from `read_request_head/1`, so a mocked request keeps the
  # identity its pending monitor row was broadcast under.
  defp head_pipeline_request(state, parsed) do
    state
    |> build_pipeline_request(parsed)
    |> with_original_identity(parsed)
    |> Map.put(:id, exchange_record_id(parsed))
    # What the matched Configuration steps add to the redaction, for the
    # execution a mock records of this request (`TestExecutor`).
    |> Map.put(:directives, meta_of(parsed).directives)
  end

  # A matcher that raises must not take the request down with it: the
  # request is forwarded without a mock, as it was before this lookup
  # existed.
  defp head_match(state, parsed) do
    request = head_pipeline_request(state, parsed)

    try do
      TestHook.decide(request, state.tenant_id, parsed.body_mode != :none)
    rescue
      e ->
        Logger.warning(
          "[H1PoolForwarder] TestExecutor error: " <>
            Exception.format(:error, e, __STACKTRACE__)
        )

        {:head, TestHook.unavailable(request), {:error, :no_match}, 0, nil}
    end
  end

  # URL/header-only mock dispatch (TestExecutor against an empty body) + the
  # no-mock forward tail. Shared by the no-inspection path and the over-cap
  # fallbacks (where body matchers can't run).
  # `state` and `parsed` come back from the match: a matched test that
  # asserts on the request body has already had that body read off the
  # socket, and the forward legs must continue from there.
  #
  # `head_match` is the match `dispatch_after_pipelines/2` already made. The
  # over-cap fallbacks have none to hand on: they arrive after the body turned
  # out to be unreadable, and match again with body conditions failing.
  defp dispatch_url_header_mock(state, parsed, head_match \\ nil) do
    case maybe_serve_url_header_mock(state, parsed, head_match) do
      {:served, decision, state} ->
        incr_counter(state, @ctr_requests, 1)
        if decision == :keep_alive, do: loop(state), else: :ok

      {:refused, state} ->
        # Assertion-body prebuffer refusal: the error response is already
        # sent and recorded; close the connection.
        incr_counter(state, @ctr_requests, 1)
        :ok

      {:spy, spy_info, state, parsed} ->
        # `parsed` has no `:spy_info` key from `parse_request_head/1`,
        # so map-update syntax would raise KeyError — use Map.put.
        parsed =
          parsed |> Map.put(:spy_info, spy_info) |> put_test_kind(:spy, spy_test_id(spy_info))

        forward_after_mock_check(state, parsed)

      {:no_mock, state, parsed} ->
        forward_after_mock_check(state, parsed)
    end
  end

  # Declared request-body size for telemetry: Content-Length when known,
  # else 0 (chunked has no declared length).
  defp declared_body_size(%{body_mode: :content_length, content_length: n}) when is_integer(n),
    do: n

  defp declared_body_size(_), do: 0

  # Emit the `[:body_inspection, :skipped]` event with the same shape
  # `InspectionBuffer.complete/1` produces, for the over-cap paths that never
  # allocate/feed a buffer (declared-CL over cap, chunked over cap).
  defp emit_body_inspection_skipped(state, parsed, wire_size, reason, cap) do
    :telemetry.execute(
      [:alternera, :streaming, :body_inspection, :skipped],
      %{decoded_size_at_skip: 0, wire_size_at_skip: wire_size},
      %{
        tenant_id: state.tenant_id,
        reason: reason,
        cap_bytes: cap,
        encoding: inspection_content_encoding(parsed)
      }
    )
  end

  # True when the request carries a ALTERNERA-TEST-CREATE/UPDATE/DELETE
  # header — an auto-mock mutation that must be forwarded to upstream rather
  # than served from an existing mock.
  # Only prebuffer (and thus fully buffer in memory) bodies small enough to
  # inspect. A declared `Content-Length` larger than the cap would otherwise
  # force a multi-GiB allocation before the matcher even runs (OOM DoS); such
  # bodies skip inspection and stream to upstream normally — the matcher
  # couldn't see past the cap anyway. Mirrors `H2HolderCodec`'s
  # `body_deferrable?` content-length gate. Chunked bodies have no declared
  # size, so they pass here but are bounded inside `read_chunked_raw/6`.
  #
  # `cap` is `body_match_cap/1` for a body read to MATCH a test and
  # `inspection_buf_cap/1` for one read because the matched test ASSERTS on it.
  defp body_within_cap?(%{body_mode: :content_length, content_length: n}, cap)
       when is_integer(n),
       do: n <= cap

  defp body_within_cap?(%{body_mode: :chunked}, _cap), do: true
  defp body_within_cap?(_parsed, _cap), do: false

  # Buffer the request body off the inbound socket and run the mock/spy
  # matcher against the decoded view BEFORE acquiring any upstream
  # connection. A body-matcher (or URL/header) mock therefore fires without
  # ever contacting upstream (the sentinel-upstream system tests assert no
  # connection opens). When no mock fires, the buffered raw body is threaded
  # into `forward/2` via `parsed.prebuffered_body` so `continue_exchange/5`
  # replays it to upstream verbatim — retry-safe, since the bytes live in
  # the captured `parsed` rather than on the (already-consumed) socket.
  defp inspect_body_then_forward(state, parsed) do
    case prebuffer_for_match(state, parsed) do
      {:ok, state, parsed, raw_body, match_body} ->
        parsed = run_body_match(state, parsed, match_body)
        serve_or_forward_read_body(state, parsed, raw_body)

      {:over_cap, state} ->
        dispatch_url_header_mock(state, Map.put(parsed, :skip_body_inspection, true))

      :failed ->
        :ok
    end
  end

  # A pipeline's body condition decides (`Pipelines.BodyMatch`): read
  # the body as `inspect_body_then_forward/2` does, apply the rules again with
  # it, and match the tests on the same body. A body that is not read (over
  # the cap) fails the body conditions of rules and tests alike.
  defp read_body_for_pipelines(state, parsed) do
    cap = body_match_cap(state)

    if body_within_cap?(parsed, cap) do
      case prebuffer_for_match(state, parsed) do
        {:ok, state, parsed, raw_body, match_body} ->
          {_rule_outcome, parsed} = apply_pipelines_with_body(state, parsed, match_body)
          state = apply_request_overrides(state, parsed)

          case LocalAnswer.request_stop(meta_of(parsed)) do
            nil -> after_pipelines_with_body(state, parsed, raw_body, match_body)
            stop -> serve_pipeline_answer(state, parsed, stop, {:read, raw_body, match_body})
          end

        {:over_cap, state} ->
          pipelines_without_body(state, Map.put(parsed, :skip_body_inspection, true))

        :failed ->
          :ok
      end
    else
      emit_body_inspection_skipped(state, parsed, declared_body_size(parsed), :over_cap, cap)
      pipelines_without_body(state, parsed)
    end
  end

  defp after_pipelines_with_body(state, parsed, raw_body, match_body) do
    if TestHook.mutation?(
         parsed.headers,
         state.reverse,
         state.auth_info,
         state.tenant_id
       ) do
      # See `dispatch_after_pipelines/2`: never served from a mock.
      forward_after_mock_check(state, Map.put(parsed, :prebuffered_body, raw_body))
    else
      parsed = run_body_match(state, parsed, match_body)
      serve_or_forward_read_body(state, parsed, raw_body)
    end
  end

  defp pipelines_without_body(state, parsed) do
    {_rule_outcome, parsed} = apply_pipelines_with_body(state, parsed, :unavailable)
    state = apply_request_overrides(state, parsed)

    cond do
      stop = LocalAnswer.request_stop(meta_of(parsed)) ->
        serve_pipeline_answer(state, parsed, stop, :drain)

      # As in `dispatch_after_pipelines/2`: only a mutation the client may send.
      TestHook.mutation?(
        parsed.headers,
        state.reverse,
        state.auth_info,
        state.tenant_id
      ) ->
        forward_after_mock_check(state, parsed)

      true ->
        dispatch_url_header_mock(state, parsed)
    end
  end

  ## ── 043: a pipeline's own answer ─────────────────────────────────────

  # A pipeline answered the request, or failed it with nothing to answer
  # (`Streaming.LocalAnswer`): served on the inbound socket as a mock is,
  # with no upstream contact. `body` is `:drain` (the request body is
  # still on the socket: drained first on keep-alive, 400 on refused
  # framing, as for a mock) or `{:read, raw}` (read already for the
  # rules). An answer goes through the response sides of the pipelines
  # outside the one that answered (`MockResponseSteps`, the runner skips
  # the others by the exchange's `answered_at`); a failure closed is 502 and
  # goes through none.
  # Recorded with no upstream and `answered_by: "pipeline"` for an answer.
  # A spy that matches the request watches the answer
  # (`watch_pipeline_answer/3`). A mock with `answer_over_pipeline` on
  # that matches answers in place of a pipeline's answer
  # (`serve_mock_over_pipeline/6`).
  defp serve_pipeline_answer(state, parsed, stop, body) do
    case switched_mock_match(state, parsed, stop, body) do
      nil -> serve_pipeline_answer_as_is(state, parsed, stop, body)
      match -> serve_mock_over_pipeline(state, parsed, stop, body, match)
    end
  end

  defp serve_pipeline_answer_as_is(state, parsed, stop, body) do
    case watch_pipeline_answer(state, parsed, body) do
      {:refused, state} ->
        LocalAnswer.release(stop)
        incr_counter(state, @ctr_requests, 1)
        :ok

      {state, parsed, body} ->
        serve_watched_pipeline_answer(state, parsed, stop, body)
    end
  end

  # Spec 067 FR-058: the switched mock that matches a request a pipeline
  # answered, `{request, test, match_info, lookup_us}`, or nil. Asked only
  # for an answer (`LocalAnswer.replaceable_by_mock?/1`: never a failure)
  # and only when the tenant has a switched mock, one ETS read
  # (`TestMatcher.switched_mocks?/1`). The request is the one the spies
  # see here (`watch_pipeline_answer/3`): the client's identity, the
  # headers the pipelines left, the body when it was read.
  defp switched_mock_match(%{tenant_id: nil}, _parsed, _stop, _body), do: nil

  defp switched_mock_match(state, parsed, stop, body) do
    if LocalAnswer.replaceable_by_mock?(stop) and TestHook.switched_mocks?(state.tenant_id) do
      request = pipeline_answer_request(state, parsed, body)

      case TestHook.find_switched_mock(request, state.tenant_id) do
        {{:ok, test, match_info}, lookup_us} ->
          {request, test, match_info, lookup_us}

        {{:error, :no_match}, _lookup_us} ->
          nil

        {{:error, reason}, _lookup_us} ->
          Logger.warning(
            "[H1PoolForwarder] switched mock lookup failed (#{parsed.method} #{parsed.host}): " <>
              "#{inspect(reason)} — the pipeline's answer stands"
          )

          nil
      end
    end
  end

  defp pipeline_answer_request(state, parsed, {:read, _raw, match_body}),
    do: request_with_match_body(state, parsed, match_body)

  defp pipeline_answer_request(state, parsed, _drain_or_read) do
    request = head_pipeline_request(state, parsed)
    if parsed.body_mode == :none, do: request, else: TestHook.unavailable(request)
  end

  # The switched mock answers: the spy that matches watches its answer, the
  # body is taken off the socket when the mock or the spy asserts on it, as
  # for a mock matched on the head (`dispatch_url_header_mock/3`), and the
  # mock's answer goes out in the stop's place (`LocalAnswer.replace_with_mock/3`)
  # with the meta unchanged: only the pipelines outside the one that
  # answered run their response sides on it. A mock that does not execute
  # leaves the pipeline's answer.
  defp serve_mock_over_pipeline(state, parsed, stop, body, {request, test, match_info, lookup_us}) do
    parsed = if spied?(parsed), do: parsed, else: put_watching_spy(state, parsed, request)

    captured =
      case body do
        :drain -> capture_request_body_after_match(state, parsed, request, test)
        {:read, raw, _match_body} -> {state, parsed, request, {:read, raw}}
        {:read, _raw} -> {state, parsed, request, body}
      end

    case captured do
      {:refused, state} ->
        LocalAnswer.release(stop)
        incr_counter(state, @ctr_requests, 1)
        :ok

      {state, parsed, request, body} ->
        parsed = put_spy_request(parsed, request)
        body = watched_answer_body(body)

        case TestHook.execute_matched(test, match_info, request, state.tenant_id, lookup_us) do
          {:ok, mock_response} ->
            serve_switched_mock(state, parsed, stop, body, test, mock_response)

          other ->
            Logger.warning(
              "[H1PoolForwarder] switched mock #{Map.get(test, :id)} did not execute: " <>
                "#{inspect(other)} — the pipeline's answer stands"
            )

            serve_watched_pipeline_answer(state, parsed, stop, body)
        end
    end
  end

  # Back to the shapes `serve_watched_pipeline_answer/4` takes: a body read
  # for the mock or the spy (`{:captured, raw}`) or by the pipelines is
  # `{:read, raw}`; one still on the socket (`:none`) is `:drain`, drained
  # before the answer.
  defp watched_answer_body({:captured, raw}), do: {:read, raw}
  defp watched_answer_body(:none), do: :drain
  defp watched_answer_body(read), do: read

  defp serve_switched_mock(state, parsed, stop, body, test, mock_response) do
    response = TestHook.create_response(mock_response)

    answer = %{
      status: response.status || 200,
      headers: mock_resp_headers_list(response.headers),
      body: resolve_mock_body(response.body)
    }

    LocalAnswer.release(stop)

    parsed =
      parsed
      |> Map.put(:mock_exchange_record_id, exchange_record_id(parsed))
      |> stash_mock_test_meta(mock_response)

    stop = LocalAnswer.replace_with_mock(stop, answer, Map.get(test, :id))
    serve_watched_pipeline_answer(state, parsed, stop, body)
  end

  # The spy that watches a pipeline's answer (`TestExecutor.watching_spy/2`).
  # A request pipeline answers before any test is matched, so the spies are
  # looked up here, on the request as the tests see it: with the body when
  # the pipelines read it (`{:read, raw, match_body}`), with body conditions
  # failing when the body is still on the socket (`:drain`). A spy that
  # asserts on the request body has that body read here rather than drained,
  # as a matched test's is (`capture_request_body_after_match/4`).
  # `{:read, raw}` is a request body step's answer, after the tests were
  # matched: the spy the request carries, if any, is the one.
  defp watch_pipeline_answer(state, parsed, {:read, _raw} = body), do: {state, parsed, body}

  defp watch_pipeline_answer(%{tenant_id: nil} = state, parsed, {:read, raw, _match_body}),
    do: {state, parsed, {:read, raw}}

  defp watch_pipeline_answer(%{tenant_id: nil} = state, parsed, :drain),
    do: {state, parsed, :drain}

  defp watch_pipeline_answer(state, parsed, {:read, raw, match_body}) do
    request = request_with_match_body(state, parsed, match_body)
    {state, put_watching_spy(state, parsed, request), {:read, raw}}
  end

  defp watch_pipeline_answer(state, parsed, :drain) do
    request = head_pipeline_request(state, parsed)
    request = if parsed.body_mode == :none, do: request, else: TestHook.unavailable(request)
    parsed = put_watching_spy(state, parsed, request)

    case Map.get(parsed, :spy_info) do
      %{} = spy_info when map_size(spy_info) > 0 ->
        case capture_request_body_after_match(state, parsed, request, spy_info) do
          {:refused, state} ->
            {:refused, state}

          {state, parsed, request, {:captured, raw_body}} ->
            {state, put_spy_request(parsed, request), {:read, raw_body}}

          {state, parsed, _request, :none} ->
            {state, parsed, :drain}
        end

      _none ->
        {state, parsed, :drain}
    end
  end

  defp serve_watched_pipeline_answer(state, parsed, stop, body) do
    {acc0, state, drain_outcome} =
      case body do
        :drain ->
          drain_request_body_for_mock(state, parsed)

        {:read, raw_body} ->
          acc =
            state
            |> start_mock_recording(parsed)
            |> capture_request_body(
              recordable_request_body(parsed, raw_body),
              Map.get(parsed, :body_received_mono)
            )

          {acc, state, :complete}
      end

    if drain_outcome == :refused do
      LocalAnswer.release(stop)
      emit_failure_recording(state, parsed, acc0, 400, nil, termination_phase: :request_body)
      send_error_safe(state, 400)
      incr_counter(state, @ctr_requests, 1)
      :ok
    else
      send_pipeline_answer(state, parsed, stop, acc0, drain_outcome == :complete)
    end
  end

  defp send_pipeline_answer(state, parsed, stop, acc0, drained?) do
    {parsed, status, headers, served_body, {own_headers, own_body}} =
      pipeline_answer_after_steps(state, parsed, stop)

    keep_alive? = parsed.keep_alive? and drained?
    wire_body = if answer_has_body?(parsed.method, status), do: served_body, else: <<>>
    # The answer's own body is recorded, as an upstream's is: what the
    # After steps made of it is in `rewritten_bodies` (`MockResponseSteps`).
    own_body = if wire_body == <<>>, do: <<>>, else: own_body
    trailers = if wire_body == <<>>, do: [], else: answer_trailers(stop)
    {wire_headers, acc0} = spy_on_answer(state, parsed, acc0, status, headers, wire_body)

    {payload, sent_headers} =
      answer_bytes(parsed, status, wire_headers, served_body, wire_body, keep_alive?, trailers)

    acc =
      acc0
      |> Recording.capture_response_headers(
        status_pseudo(status) ++ mock_resp_headers_list(headers)
      )
      |> Recording.put_response_sent_headers(sent_headers)

    # A response cache's hit streams a file linked for it; a body step's
    # output may be a spool of its own. Both go once the recording, which
    # links a rewritten body it keeps (`Recording.emit/2`), is emitted.
    sent =
      try do
        {sent, acc} = send_answer(state, payload, acc, wire_body, {own_headers, own_body})

        acc
        |> Recording.capture_response_trailers(trailers)
        |> emit_answer_recording(state, parsed)
        |> capture_pipeline_answer(state, parsed, stop)

        sent
      after
        LocalAnswer.release(stop)
        if served_body != stop_body(stop), do: release_if_file(served_body)
        release_if_file(MockResponseSteps.rewritten_file(meta_of(parsed), served_body))
      end

    :telemetry.execute(
      [:alternera, :streaming, :h1_pool_forwarder, :pipeline_answer, :served],
      %{system_time: System.system_time()},
      %{tenant_id: state.tenant_id, status: status, stop: stop.status}
    )

    incr_counter(state, @ctr_requests, 1)

    case sent do
      :ok ->
        if keep_alive?, do: loop(state), else: :ok

      {:error, reason} ->
        Logger.warning(
          "[H1PoolForwarder] pipeline answer send_inbound failed: #{inspect(reason)}"
        )

        :ok
    end
  end

  # A response step answered or failed with the head not yet sent to the
  # client: the answer replaces the upstream's response, which is kept as
  # `original_response` for the recording. The response sides outside the
  # step that answered already ran on it, in the runner's unwinding
  # (`Pipelines.Runner.run_response/3`), so it goes out as it stands.
  # The worker is dropped: the upstream body is unread (head phase) or its
  # framing no longer matters.
  defp answer_response(state, conn, parsed, acc, upstream_status, upstream_headers, stop) do
    {_kind, answer} = LocalAnswer.for_stop(stop)
    report_fail_closed(state, stop, answer)

    parsed =
      update_meta(parsed, fn meta ->
        %{
          LocalAnswer.put_recording(meta, stop)
          | original_response:
              OriginalResponse.replaced(
                upstream_headers_of(meta) ||
                  restore_response_header_case(parsed, upstream_headers),
                upstream_status
              )
        }
      end)

    body = if answer_has_body?(parsed.method, answer.status), do: answer.body, else: <<>>
    {wire_headers, acc} = spy_on_answer(state, parsed, acc, answer.status, answer.headers, body)

    bytes =
      build_mock_response_bytes(parsed, answer.status, wire_headers, body, parsed.keep_alive?)

    case send_inbound(state, bytes) do
      :ok ->
        acc
        |> Recording.replace_response(answer.status, mock_resp_headers_list(answer.headers), body)
        |> Recording.put_response_sent_headers(
          mock_sent_headers(parsed, answer.status, body, parsed.keep_alive?)
        )
        |> emit_answer_recording(state, parsed, conn)
        |> capture_pipeline_answer(state, parsed, stop)

        :telemetry.execute(
          [:alternera, :streaming, :h1_pool_forwarder, :pipeline_answer, :served],
          %{system_time: System.system_time()},
          %{tenant_id: state.tenant_id, status: answer.status, stop: stop.status}
        )

        decision = if parsed.keep_alive?, do: :keep_alive, else: :close
        {:close, {decision, state, answer.status}, conn}

      {:error, reason} ->
        Logger.warning(
          "[H1PoolForwarder] pipeline answer send_inbound failed: #{inspect(reason)}"
        )

        emit_failure_recording_with_status(state, parsed, acc, {:inbound_send_failed, reason},
          termination_phase: :awaiting_response_head
        )

        {:close, {:close, state, answer.status}, conn}
    end
  end

  # An upstream failure reaches On error (`Pipelines.Runner.upstream_failure/5`):
  # `type` is `connection`, `tls`, `timeout` or `unavailable`, `status` the
  # status the proxy would answer with. When an On error answers, the answer
  # goes out (the connection closes after it: the request body may still be
  # on the socket) and is recorded with the handler's outcomes:
  # `{:answered, status}`. Otherwise `{:none, parsed}`, and the caller
  # answers and records the failure as it would without pipelines, on
  # `parsed`: an On error that ran and did not answer leaves its outcomes
  # and `handled_by` there. `termination` is the failure the caller would
  # record without an answer; the answered row keeps it beside the
  # pipeline's answer.
  defp on_error_answer(state, parsed, acc, type, status, message, termination) do
    meta = meta_of(parsed)
    applied = meta.pipelines

    case applied != [] and upstream_failure_phase(parsed, applied, type, message, status) do
      {:respond, answer, handled} ->
        parsed
        |> record_handler(applied, handled)
        |> answer_upstream_failure(state, acc, answer, termination)

      {:none, handled} ->
        report_failure(state, type, message)
        {:none, record_handler(parsed, applied, handled)}

      false ->
        report_failure(state, type, message)
        {:none, parsed}
    end
  end

  # On error, outside this process unless its steps may run here
  # (`PhaseTask.phase/4`). A handler stopped
  # at a step's timeout answers nothing: the proxy's own answer to the
  # upstream failure stands, as when no handler answers, and the kill is
  # logged (`Pipelines.StepWatchdog`).
  defp upstream_failure_phase(parsed, applied, type, message, status) do
    exchange = meta_of(parsed).exchange

    handle = fn -> PipelineHook.upstream_failure(applied, type, message, status, exchange) end
    inline? = PipelineHook.phase_inline?(applied, :response, nil, exchange)

    case PhaseTask.phase(exchange, phase_label("On error", parsed), handle, inline?) do
      {:ok, result} -> result
      {:stopped, _stopped} -> false
    end
  end

  # On error's outcomes and the stop on the executions, when one ran.
  defp record_handler(parsed, _applied, %{outcomes_by_handler: []}), do: parsed

  defp record_handler(parsed, applied, handled) do
    parsed
    |> record_step_outcomes(:response, handler_outcomes(applied, handled))
    |> update_meta(&LocalAnswer.put_recording(&1, handled.summary))
  end

  defp answer_upstream_failure(parsed, state, acc, answer, termination) do
    answer = LocalAnswer.with_content_type(answer)
    body = if answer_has_body?(parsed.method, answer.status), do: answer.body, else: <<>>
    {wire_headers, acc} = spy_on_answer(state, parsed, acc, answer.status, answer.headers, body)

    case send_inbound(
           state,
           build_mock_response_bytes(parsed, answer.status, wire_headers, body, false)
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("[H1PoolForwarder] On error answer send failed: #{inspect(reason)}")
    end

    acc
    |> Recording.replace_response(answer.status, mock_resp_headers_list(answer.headers), body)
    |> Recording.put_response_sent_headers(mock_sent_headers(parsed, answer.status, body, false))
    |> emit_answer_recording(state, parsed, nil, termination)

    {:answered, answer.status}
  end

  # A mock that answered in a pipeline's place (`serve_mock_over_pipeline/5`):
  # the exchange says which mock, as a mock's own does (`emit_mock_recording/3`).
  defp put_mock_over_pipeline(ctx, parsed) do
    case Map.get(parsed, :executed_test_id) do
      nil ->
        ctx

      test_id ->
        ctx
        |> Map.put(:executed_test_id, test_id)
        |> Map.put(:test_execution_id, Map.get(parsed, :mock_test_execution_id))
        |> Map.put(:test_assertion_failed, Map.get(parsed, :mock_test_assertion_failed, false))
    end
  end

  # No connection and no upstream failure: answered on the request, no
  # dial (`Recording`'s `upstream`).
  defp put_upstream_called(ctx, nil, nil), do: Map.put(ctx, :upstream_called, false)
  defp put_upstream_called(ctx, _conn, _termination), do: ctx

  # A Request step's call (`Proxy.ForwardCall`) reads the response off its
  # own connection, where a timeout, a refused dial and a failed forward-side
  # pipeline all look like a status the proxy made up. Each place the forward
  # side fails a request with nothing to answer tells the client the error
  # type, so the step keeps it (FR-055). A no-op on every client connection.
  # `details` carry what the client may read beyond the type: a failed
  # pipeline's answer's `status` and `headers` (`report_fail_closed/3`).
  defp report_failure(state, type, message, details \\ %{})

  defp report_failure(%{forward_call: %{report: {pid, ref}}}, type, message, details) do
    send(pid, {ref, :forward_failure, type, message, details})
    :ok
  end

  defp report_failure(_state, _type, _message, _details), do: :ok

  # Whether the door renewed the token of the call's forward-side Authorize
  # step on a 401 (`hold_for_renewal/7`): the Request step that made the
  # call then does not renew it once more. A no-op on a client connection.
  defp report_auth_renewal(%{forward_call: %{report: {pid, ref}}}, outcome) do
    send(pid, {ref, :auth_renewal, outcome})
    :ok
  end

  defp report_auth_renewal(_state, _outcome), do: :ok

  # Each On error that ran keeps its outcomes on its own pipeline.
  defp handler_outcomes(applied, handled), do: PipelineHook.by_handler(applied, handled)

  # The upstream's headers an earlier response step kept, or nil.
  defp upstream_headers_of(%{original_response: %{headers: headers}}), do: headers
  defp upstream_headers_of(_meta), do: nil

  # A HEAD request, a 1xx, a 204, a 205 and a 304 carry no body (RFC 9110
  # 15.3.6 for the 205, which goes out with `Content-Length: 0`), as a
  # mock's answer does (`TestExecutor.drop_body_for_status/1`).
  defp answer_has_body?("HEAD", _status), do: false

  defp answer_has_body?(_method, status) when status in 100..199 or status in [204, 205, 304],
    do: false

  defp answer_has_body?(_method, _status), do: true

  # `{parsed, status, headers, body to send, {head, body} to record}` for a stop,
  # the meta carrying what the recorder writes. An answer runs every
  # applied pipeline's On response, which may answer or fail in turn; the
  # body recorded is the answer's own, before those steps (the second
  # answer's, when one answered again), as `H2HolderCodec` records it.
  defp pipeline_answer_after_steps(state, parsed, stop) do
    meta = meta_of(parsed)

    {meta, stop, answer, own_body} =
      case LocalAnswer.for_stop(stop) do
        {:respond, answer} ->
          {meta, headers, body} =
            MockResponseSteps.apply(meta, answer.headers, answer.body,
              tenant_id: state.tenant_id,
              status: answer.status,
              method: parsed.method,
              cap: inspection_buf_cap(state),
              label: "H1PoolForwarder",
              exchange_id: exchange_record_id(parsed)
            )

          case LocalAnswer.for_stop(PipelineHook.stop(meta.exchange)) do
            nil ->
              {meta, stop, %{answer | headers: headers, body: body},
               {answer.headers, answer.body}}

            {_kind, second} ->
              {meta, PipelineHook.stop(meta.exchange), second, {second.headers, second.body}}
          end

        {:fail_closed, answer} ->
          {meta, stop, answer, {answer.headers, answer.body}}
      end

    report_fail_closed(state, stop, answer)
    parsed = Map.put(parsed, :metadata, LocalAnswer.put_recording(meta, stop))
    {parsed, answer.status, answer.headers, answer.body, own_body}
  end

  # A forward-side pipeline failed a Request step's call with nothing to
  # answer (`report_failure/4`), with the status and headers of the error
  # answer the proxy made for it: a source trigger's verdict reads them
  # (`Triggers.MessageRun`).
  defp report_fail_closed(state, %{status: :error} = stop, answer),
    do:
      report_failure(state, "forward_pipeline_failed", fail_closed_message(stop), %{
        status: answer.status,
        headers: answer.headers
      })

  defp report_fail_closed(_state, _stop, _answer), do: :ok

  defp fail_closed_message(%{error: %{type: type, message: message}}), do: "#{type}: #{message}"
  defp fail_closed_message(_stop), do: "a forward-side pipeline failed"

  # The recording of an exchange a pipeline answered: without a test, and
  # no mock or spy capture (the answer is not an upstream's); a pipeline
  # test is captured by `capture_pipeline_answer/4` after it. With no `conn`
  # the request never went upstream (as a mock's); with one, a response
  # step replaced the upstream's response. With `termination` (an On error
  # answer to an upstream failure) the row also keeps the failure, and
  # `Recording.emit/2` treats it as a failure row: it always lands.
  defp emit_answer_recording(acc, state, parsed, conn \\ nil, termination \\ nil) do
    ctx = %{
      tenant_id: state.tenant_id,
      client_ip: state.client_ip,
      client_protocol: parsed.version,
      upstream_protocol: if(conn, do: "HTTP/1.1", else: nil),
      alpn_protocol: if(conn && state.upstream_scheme == :https, do: "http/1.1", else: nil),
      inbound_connection_id: state.inbound_connection_id,
      outbound_connection_id: conn && conn.outbound_record_id,
      auth_method: get_in(state.auth_info || %{}, [:method]),
      client_id: get_in(state.auth_info || %{}, [:client_id]),
      client: RecordedClient.fields(state.auth_info),
      environment: RequestEnvironment.fetch(state.auth_info),
      draft: DraftCall.recorded(state.auth_info),
      simulation: Simulated.of(state.auth_info),
      draft_run?: DraftCall.runs_draft?(state.auth_info),
      record_exchange: recording(state),
      redact_credentials: redact_credentials?(state),
      assistant_traffic: assistant_traffic?(state)
    }

    ctx =
      ctx
      |> put_upstream_called(conn, termination)
      |> put_mock_over_pipeline(parsed)

    ctx = put_reverse_recording_ctx(ctx, state, parsed)

    ctx = ctx |> Map.put(:metadata, recording_meta(parsed)) |> put_spy_test_info(acc)

    ctx =
      if termination,
        do:
          ctx
          |> Map.put(:termination, Termination.classify(termination))
          |> Map.put(:termination_phase, :awaiting_response_head),
        else: ctx

    emit_exchange(acc, ctx, parsed)
  end

  # After the body was read for matching: serve the mock the match stashed
  # on `parsed`, or forward with the buffered body for replay.
  defp serve_or_forward_read_body(state, parsed, raw_body) do
    case Map.get(parsed, :body_mock) do
      nil ->
        # No mock — forward with the buffered body for replay.
        forward_after_mock_check(state, Map.put(parsed, :prebuffered_body, raw_body))

      mock_response ->
        # Mock fired: serve it on the inbound socket with no upstream
        # contact. The body is already consumed (in `raw_body`), so the
        # URL/header serve path's drain step is skipped here.
        decision = serve_body_matcher_mock(state, parsed, mock_response, raw_body)
        incr_counter(state, @ctr_requests, 1)
        if decision == :keep_alive, do: loop(state), else: :ok
    end
  end

  # Read the request body for matching, up to `body_match_max_bytes`.
  #
  #   * `{:ok, state, parsed, raw_body, match_body}` — `raw_body` is the wire
  #     bytes for replay, `match_body` the decoded body (`{:ok, decoded}`) or
  #     `:unavailable` when the buffer could not decode it.
  #   * `{:over_cap, state}` — a chunked body passed the cap while being read;
  #     the consumed prefix is back in `recv_buffer` and the skip reported.
  #   * `:failed` — the body could not be read; the failed exchange is
  #     recorded, the error answered, and the connection is to be closed.
  defp prebuffer_for_match(state, parsed) do
    cap = body_match_cap(state)
    encoding = inspection_content_encoding(parsed)
    buf = InspectionBuffer.allocate(cap, encoding, tenant_id: state.tenant_id)

    case prebuffer_request_body(state, parsed, buf) do
      {:ok, state, raw_body, fed_buf} ->
        # The client's upload is complete HERE. Everything that follows —
        # matcher evaluation, a mock's response delay, the upstream dial on
        # the forward path — is not upload time, so the one-shot
        # `capture_request_data` sites downstream pass this stamp instead
        # of their own (much later) call time.
        parsed = Map.put(parsed, :body_received_mono, System.monotonic_time(:microsecond))
        {:ok, state, parsed, raw_body, complete_match_body(state, parsed, fed_buf)}

      {:over_cap, state, prefix_raw} ->
        # Body exceeded the inspection cap — body matchers can't run, but a
        # URL/header-only mock can still fire (eval against <<>>) and an
        # un-mocked request must still reach upstream. Emit the `:skipped`
        # telemetry, release the unfed buffer, put the consumed prefix back so
        # the body can be drained (mock) or replayed (forward), and dispatch the
        # URL/header mock + stream path — forwarding then prefix-then-streams
        # the prefix (from `recv_buffer`) plus the rest (from the socket).
        # `:skip_body_inspection` stops the assertion capture reading it again.
        _ = InspectionBuffer.release(buf)
        emit_body_inspection_skipped(state, parsed, byte_size(prefix_raw), :over_cap, cap)
        {:over_cap, %{state | recv_buffer: prefix_raw <> state.recv_buffer}}

      {:error, reason, state, partial_body} ->
        # Couldn't read the full request body off inbound (client closed /
        # timed out mid-body), or a chunked body exceeded the inspection cap.
        # No upstream was contacted; record the failed exchange and close.
        # `:body_too_large` → 413; a floor expiry → 408; everything else → 400.
        _ = InspectionBuffer.release(buf)
        fail_request_body_read(state, parsed, reason, partial_body)
    end
  end

  # The request body could not be read off the inbound socket before any
  # upstream was contacted: record the failed exchange, answer the error and
  # leave the connection to be closed. Returns `:failed`.
  defp fail_request_body_read(state, parsed, reason, partial_body) do
    status = prebuffer_failure_status(reason)
    acc = recording_for_failed_body(state, parsed, partial_body)

    emit_failure_recording(state, parsed, acc, status, nil,
      termination: body_read_termination(reason),
      termination_phase: :request_body
    )

    send_error_safe(
      state,
      status,
      prebuffer_failure_body(reason),
      @text_error_headers ++ prebuffer_failure_headers(reason)
    )

    incr_counter(state, @ctr_requests, 1)
    :failed
  end

  ## ── Request body phase (pipeline steps) ───────────────────────────

  # A rule that fired carries a body transformation for the request. With
  # the tenant's `body_transformations_enabled` on, the body is read off the
  # socket (or taken from `:prebuffered_body` when matching already read it),
  # up to `body_inspect_max_bytes`, rewritten (`BodyRewrite`), and forwarded
  # with a new Content-Length in place of its original framing. Tests have
  # already been matched on the client's own body, and the recording keeps
  # it (`:original_request_body`). A body that cannot be rewritten is
  # forwarded as it came; either way the pipeline execution says what happened.
  # A Request step's call that carries its caller's references is resolved
  # after the steps (`resolve_after_body_steps/3`).
  #
  # Returns `{:ok, state, parsed}`, or `:failed` when the body could not be
  # read at all (answered and recorded by `fail_request_body_read/4`).
  defp transform_request_body(state, parsed) do
    applied = meta_of(parsed).pipelines

    case BodyRewrite.pipelines_for(applied, :request) do
      [] ->
        resolve_forward_call_body(state, parsed)

      pipelines ->
        with {:ok, state, parsed} <- run_request_body_steps(state, parsed, pipelines) do
          resolve_after_body_steps(state, parsed, pipelines)
        end
    end
  end

  defp run_request_body_steps(state, parsed, pipelines) do
    enabled? = Alternera.Settings.body_transformations_enabled?(state.tenant_id)

    cond do
      # A request without a body has nothing to hold, whatever the
      # setting: its body steps are skipped, never refused
      # (`BodyRewrite.unheld/5`). One that declares `Content-Length: 0`
      # has a body, an empty one, and with transformations on its steps
      # run on it (`declares_empty_body?/1`); with them off it is still
      # never refused, as on HTTP/2.
      parsed.body_mode == :none and not (enabled? and declares_empty_body?(parsed)) ->
        {:ok, state, unheld_request_body(parsed, pipelines, Unheld.no_body(:request))}

      enabled? ->
        case stream_request(state, parsed, pipelines) do
          {:stream, plan} -> {:ok, state, put_streamed_request(state, parsed, plan)}
          {:hold, _reason} -> rewrite_request_body(state, parsed, pipelines)
        end

      true ->
        {:ok, state, unheld_request_body(parsed, pipelines, Unheld.transformations_off())}
    end
  end

  # A Request step's call body that carries its caller's stamped references
  # (`stamped_call_body?/2`) goes upstream resolved whatever the body steps
  # did with it. They resolve only what they leave in memory
  # (`BodyRewrite.wire_body/2`): a body they did not hold (transformations
  # off, over a bypassing pipeline's limit, the held-bytes budget, a coding
  # the proxy cannot decode), a held one they left in its file, and one
  # whose change was undone go on as the call sent them. So once the steps
  # let the request go on, the body that goes is resolved as it is with no
  # body step (`resolve_forward_call_body/3`), and the call fails closed
  # when it cannot be read for that.
  defp resolve_after_body_steps(state, parsed, pipelines) do
    if stamped_call_body?(state, parsed) and PipelineHook.stop(exchange_of(parsed)) == nil,
      do: resolve_forward_call_body(state, parsed, pipelines),
      else: {:ok, state, parsed}
  end

  # Whether the request body streams through its steps to the upstream
  # instead of being held (`BodyRewrite.stream_or_hold/6`). It holds when it
  # was already read (to match on), when the request has none, and when the
  # request goes through the HTTP/2 bridge, whose body feed has no filters.
  defp stream_request(state, parsed, pipelines) do
    cond do
      Map.has_key?(parsed, :prebuffered_body) ->
        {:hold, "the body was read to match on"}

      parsed.body_mode == :none ->
        {:hold, "the request has no body"}

      # The request line goes upstream as the client wrote it, and an
      # HTTP/1.0 request cannot carry a chunked body.
      parsed.version == "HTTP/1.0" ->
        {:hold, "an HTTP/1.0 request cannot carry a chunked body"}

      bridging?(state, parsed) ->
        {:hold, "the request goes through the HTTP/2 bridge"}

      # A call body that carries its caller's references is resolved whole
      # before it goes (`resolve_after_body_steps/3`): a reference can
      # straddle two pieces, and the filters resolve none.
      stamped_call_body?(state, parsed) ->
        {:hold, "the call body carries secret references"}

      true ->
        BodyRewrite.stream_or_hold(
          pipelines,
          :request,
          request_header(parsed, "content-encoding"),
          request_header(parsed, "content-type"),
          exchange_of(parsed),
          hold: BodyRewrite.hold_cap(pipelines, :request, inspection_buf_cap(state))
        )
    end
  end

  # The upstream head of a streamed request: its length is not known, so it
  # goes chunked (Content-Length and Transfer-Encoding replaced; the names
  # keep the client's case), with the Content-Type a step set. The client's
  # own framing still decides how its body is read (`body_mode`).
  defp put_streamed_request(state, parsed, plan) do
    case_map = request_header_case(parsed)

    kept =
      parsed.headers
      |> Enum.reject(fn {k, _v} -> k in ["transfer-encoding", "content-length"] end)
      |> Enum.map(fn {k, v} -> {Map.get(case_map, k, k), v} end)

    headers =
      BodyRewrite.put_content_type(
        kept ++ [{Map.get(case_map, "transfer-encoding", "Transfer-Encoding"), "chunked"}],
        plan.content_type
      )

    parsed
    |> keep_original_request(state, :head)
    |> put_request_head(headers, case_map)
    |> Map.put(:streamed_request, plan)
  end

  # A hold waits in the held-bytes budget's line (this process carries one
  # exchange), and leaves it when the client hangs up meanwhile
  # (`Streaming.PeerClosed`). The socket is asked only while the hold waits:
  # over TLS that is a call to another process.
  defp claim_wait(%{inbound_transport: transport, inbound_socket: socket}),
    do: [wait: true, gone?: fn -> PeerClosed.closed?(transport, socket) end]

  defp rewrite_request_body(state, parsed, pipelines) do
    # The tenant's cap, or the largest body limit of the pipelines that
    # take the body (`BodyRewrite.hold_cap/3`).
    hold =
      pipelines
      |> BodyRewrite.hold_cap(:request, inspection_buf_cap(state))
      |> Map.put(:spool, spool_opts(state, parsed, :request))

    # The body is held only when the instance's held-bytes budget takes the
    # claim, waiting in its line for room (this process carries this one
    # exchange); it is released once the steps ran (the rewritten body is
    # then the one forwarded, and goes with the request).
    case BodyRewrite.claim_hold(hold, Map.get(parsed, :content_length), claim_wait(state)) do
      {:ok, claim, hold} ->
        try do
          rewrite_held_request_body(state, parsed, pipelines, hold)
        after
          HeldBytesBudget.release(claim)
        end

      {:error, :budget_exhausted} ->
        {:ok, state, unheld_request_body(parsed, pipelines, Unheld.budget())}
    end
  end

  defp rewrite_held_request_body(state, parsed, pipelines, hold) do
    case read_request_entity(state, parsed, hold) do
      {:ok, state, parsed, entity} ->
        {:ok, state, apply_request_rewrite(state, parsed, entity, pipelines, hold)}

      {:skip, state, reason} ->
        {:ok, state, unheld_request_body(parsed, pipelines, reason)}

      # Over the hold: refused when a pipeline's limit says so
      # (`BodyRewrite.refused/5`), otherwise sent on as it came. The body is
      # still on the socket, unread; the connection closes after an answer.
      {:over_hold, state, _reason} when hold.over_limit == :refuse ->
        {:ok, state, refused_request_body(parsed, pipelines, hold)}

      {:over_hold, state, reason} ->
        {:ok, state, unheld_request_body(parsed, pipelines, reason)}

      :failed ->
        :failed
    end
  end

  # Where a body held for this exchange spools (`Proxy.BodySpool`): the
  # threshold a Configuration step set, else the tenant's.
  defp spool_opts(state, parsed, side, headers \\ nil) do
    [
      exchange_id: exchange_record_id(parsed),
      side: side,
      threshold: BodySpool.threshold(meta_of(parsed), state.tenant_id),
      tenant_id: state.tenant_id,
      url: "#{parsed.host}#{parsed.target}",
      content_type: header_value(headers || parsed.headers, "content-type"),
      declared: BodyRewrite.declared_length(headers || parsed.headers)
    ]
  end

  # A spool nothing but the recording reads (a streamed body as sent) stops
  # at the tenant's recording limit (`BodySpool.recording_limit/1`): the
  # recorder keeps a body's start past it, so the rest would be written for
  # nothing. A spool the steps read is never capped.
  defp recorded_spool_opts(state, parsed, side, headers \\ nil) do
    state
    |> spool_opts(parsed, side, headers)
    |> Keyword.put(:max_size, BodySpool.recording_limit(state.tenant_id))
    |> Keyword.put(:recording, true)
  end

  defp apply_request_rewrite(state, parsed, entity, pipelines, hold) do
    encoding = request_header(parsed, "content-encoding")
    content_type = request_header(parsed, "content-type")
    exchange = exchange_of(parsed)

    rewrite = fn ->
      BodyRewrite.rewrite(entity, encoding, hold, pipelines, :request, content_type, exchange)
    end

    inline? =
      PipelineHook.phase_inline?(pipelines, :request_body, {entity, encoding}, exchange)

    case PhaseTask.phase(
           exchange,
           phase_label("the request body steps", parsed),
           rewrite,
           inline?
         ) do
      {:stopped, stopped} ->
        put_exchange(parsed, stopped)

      {:ok, {:ok, new_entity, rewritten, skipped, new_type, new_exchange}} ->
        changes = request_head_changes(exchange, new_exchange)

        # The entity as sent is a file of its own when a coded body was
        # compressed again into one (`BodyRewrite`'s `encode/3`).
        parsed
        |> hold_body(rewritten)
        |> hold_body(new_entity)
        |> keep_original_request(state, :head)
        |> put_rewritten_request_body(entity, new_entity, new_type)
        |> put_request_head_changes(changes)
        |> record_request_body_outcome({:applied, skipped})
        |> put_rewritten_meta(:request, rewritten, new_type || content_type)
        |> put_exchange(new_exchange)

      {:ok, {:unchanged, skipped, new_exchange}} ->
        changes = request_head_changes(exchange, new_exchange)

        parsed
        |> keep_original_request(state, if(changes == [], do: nil, else: :head))
        |> put_request_head_changes(changes)
        |> record_request_body_outcome({:unchanged, skipped})
        |> put_exchange(new_exchange)

      {:ok, {:skip, reason}} ->
        skip_request_body_rewrite(parsed, nil, reason)
    end
  end

  defp refused_request_body(parsed, pipelines, hold) do
    content_type = request_header(parsed, "content-type")

    {:unchanged, outcomes, exchange} =
      BodyRewrite.refused(pipelines, :request, hold, content_type, exchange_of(parsed))

    %{parsed | keep_alive?: false}
    |> record_request_body_outcome({:unchanged, outcomes})
    |> put_exchange(exchange)
  end

  # A Request step's call arrives over the loopback with the secret
  # references its step left in the body unresolved (`Proxy.ForwardCall`).
  # When no body step holds the body, it is read here, up to the cap, and
  # the references resolved where it is about to leave the proxy
  # (`BodyRewrite.resolve_secrets/4`); the recording keeps the body as it
  # came (`:original_request_body`). A body it cannot read for them (over
  # the cap, in a coding the proxy cannot decode, a failed spool) fails the
  # call closed when the call names its body among the parts carrying
  # references (`stamped_call_body?/2`), and streams on as it is when it
  # does not. Every other request body streams on untouched: nothing the
  # proxy holds is scanned for it. After body steps (`pipelines`), the cap
  # is the one they held the body to, and a body they rewrote is the one
  # resolved, its original still the one recorded.
  defp resolve_forward_call_body(state, parsed, pipelines \\ [])

  defp resolve_forward_call_body(
         %{forward_call: %{}} = state,
         %{body_mode: mode} = parsed,
         pipelines
       )
       when mode != :none do
    # A call body over the ceiling is not refused for it: it streams on as
    # it came, or fails closed when it carries references.
    hold =
      pipelines
      |> BodyRewrite.hold_cap(:request, inspection_buf_cap(state))
      |> Map.delete(:ceiling?)
      |> Map.put(:spool, spool_opts(state, parsed, :request))

    case read_call_body(state, parsed, hold) do
      {:ok, state, parsed, entity} ->
        encoding = request_header(parsed, "content-encoding")

        case BodyRewrite.resolve_secrets(
               entity,
               encoding,
               secrets_cap(hold),
               secret_owner(state),
               Map.get(parsed, :secret_token)
             ) do
          :unchanged ->
            {:ok, state, parsed}

          {:ok, resolved} ->
            original = Map.get(parsed, :original_request_body, entity)
            {:ok, state, put_rewritten_request_body(parsed, original, resolved, nil)}

          # Held, but in a coding the proxy cannot decode or that decodes
          # past the cap.
          {:skip, reason} ->
            unread_call_body(state, parsed, reason)

          {:error, reason} ->
            fail_request_body_read(state, parsed, {:secret_reference, reason}, entity)
        end

      # Over the cap, or the spool failed with every byte still in memory:
      # what was read is back in `recv_buffer`.
      {:over_hold, state, unheld} ->
        unread_call_body(state, parsed, unheld.message)

      {:skip, state, unheld} ->
        unread_call_body(state, parsed, unheld.message)

      :failed ->
        :failed
    end
  end

  defp resolve_forward_call_body(state, parsed, _pipelines), do: {:ok, state, parsed}

  # The secrets scan reads the decoded body whole, with no claim: it is
  # bounded by the exchange's number, never by a hold raised past it for an
  # all-handle pipeline (`BodyRewrite.hold_cap/3`). A body over it fails
  # the call closed when it carries references, as before the raise.
  defp secrets_cap(%{number: number}), do: BodyRewrite.cap_bytes(%{cap: number.cap})
  defp secrets_cap(hold), do: BodyRewrite.cap_bytes(%{cap: hold.cap})

  # The call body as it would go upstream: the one a step rewrote
  # (`put_rewritten_request_body/4`), else the one the call sent.
  defp read_call_body(state, %{original_request_body: _, prebuffered_body: body} = parsed, _hold),
    do: {:ok, state, parsed, body}

  defp read_call_body(state, parsed, hold), do: read_request_entity(state, parsed, hold)

  # A call body the door could not read for references. One that carries
  # stamped references cannot go on unresolved, so the call fails closed
  # and nothing reaches the upstream; any other streams on as it came.
  defp unread_call_body(state, parsed, reason) do
    if stamped_call_body?(state, parsed) do
      Logger.error(
        "[H1PoolForwarder] a Request step's call body carries secret references " <>
          "and could not be read for them (#{reason}); the call fails closed"
      )

      fail_request_body_read(state, parsed, {:secret_reference, reason}, <<>>)
    else
      Logger.warning(
        "[H1PoolForwarder] a Request step's call body was not read for " <>
          "secret references (#{reason}); sent as it came"
      )

      {:ok, state, parsed}
    end
  end

  # Whether a Request step's call body carries its caller's stamped
  # references: the call has its client's token, and its body is among the
  # parts it names (`forward_call_secrets/1`; a call that names none may
  # carry them anywhere). Without the token nothing in it resolves.
  defp stamped_call_body?(_state, %{simulation: %{secret_token: token}}) when is_binary(token),
    do: true

  defp stamped_call_body?(%{forward_call: %{secret_token: token}} = state, _parsed)
       when is_binary(token),
       do: :request_body in forward_call_secrets(state)

  defp stamped_call_body?(_state, _parsed), do: false

  # A request body the forwarder did not hold for the steps (`unheld`, a
  # `BodyRewrite.Unheld`). A
  # step that requires it (Validate) fails instead of being skipped, and a
  # Respond or Fail placed after a body step answers or fails
  # (`BodyRewrite.unheld/5`); the caller then answers from the exchange's
  # stop. The connection closes after the answer, since the body may still
  # be on the socket, unread, unless the request has none.
  defp unheld_request_body(parsed, pipelines, %Unheld{} = unheld) do
    content_type = request_header(parsed, "content-type")

    case BodyRewrite.unheld(pipelines, :request, unheld, content_type, exchange_of(parsed)) do
      {:skip, reason} ->
        skip_request_body_rewrite(parsed, unheld, reason)

      {:unchanged, outcomes, exchange} ->
        parsed
        |> close_unless_bodiless(unheld)
        |> record_request_body_outcome({:unchanged, outcomes})
        |> put_exchange(exchange)
    end
  end

  defp close_unless_bodiless(parsed, %Unheld{kind: :absent}), do: parsed
  defp close_unless_bodiless(parsed, _unheld), do: %{parsed | keep_alive?: false}

  defp skip_request_body_rewrite(parsed, %Unheld{kind: :absent}, reason),
    do: record_request_body_outcome(parsed, {:skipped, reason})

  defp skip_request_body_rewrite(parsed, _unheld, reason) do
    Logger.info(
      "[H1PoolForwarder] request body transformation skipped " <>
        "(#{parsed.method} #{parsed.host}): #{reason}"
    )

    record_request_body_outcome(parsed, {:skipped, reason})
  end

  # The request headers a body step wrote (`Plugin.Location`), as changes
  # to the head the client sent (`ExchangeHeads`).
  defp request_head_changes(%{request: %{} = before}, %{request: %{} = after_phase}),
    do: ExchangeHeads.changes(Map.get(before, :headers), Map.get(after_phase, :headers))

  defp request_head_changes(_before, _after_phase), do: []

  defp put_request_head_changes(parsed, []), do: parsed

  defp put_request_head_changes(parsed, changes),
    do: put_request_head(parsed, ExchangeHeads.apply(parsed.headers, changes))

  # A rewritten body changed the head, its length if nothing else: the head
  # as the client sent it goes to the recording (`Proxy.OriginalRequest`)
  # unless a request step already put it there. The request head is not
  # on the wire yet: the body is read and rewritten before `forward/2`.
  defp keep_original_request(parsed, _state, nil), do: parsed

  defp keep_original_request(parsed, state, :head) do
    case meta_of(parsed) do
      %{original_request: %{}} ->
        parsed

      meta ->
        original =
          state |> build_pipeline_request(parsed) |> OriginalRequest.from_pipeline_request()

        Map.put(parsed, :metadata, %{meta | original_request: original})
    end
  end

  # Forward `new_entity` in place of the body the client sent, framed by a
  # Content-Length: Transfer-Encoding goes, Content-Length is set (its name
  # keeps the client's case when it sent one), Content-Type is replaced when
  # a step set one (`BodyRewrite.put_content_type/2`, the name in the
  # client's case), and the parse fields the send path frames by follow.
  # The recording keeps the client's own body.
  defp put_rewritten_request_body(parsed, original_entity, new_entity, new_type) do
    case_map = request_header_case(parsed)
    size = Body.size(Body.wrap(new_entity))
    length = Integer.to_string(size)

    kept =
      parsed.headers
      |> Enum.reject(fn {k, _v} -> k in ["transfer-encoding", "content-length"] end)
      |> Enum.map(fn {k, v} -> {Map.get(case_map, k, k), v} end)

    headers =
      BodyRewrite.put_content_type(
        kept ++ [{Map.get(case_map, "content-length", "Content-Length"), length}],
        new_type
      )

    parsed
    |> put_request_head(headers, case_map)
    |> Map.merge(%{
      body_mode: :content_length,
      content_length: size,
      prebuffered_body: new_entity,
      original_request_body: original_entity
    })
  end

  # The rewritten body, decoded, for the recording (`BodyRewrite.put_rewritten/4`).
  # One held in a file (a step changed only the content type of a spooled
  # body) goes as its handle: the recording links it before the exchange's
  # held files are released (`Streaming.Recording`).
  defp put_rewritten_meta(parsed, side, body, content_type, size \\ nil)

  defp put_rewritten_meta(parsed, side, {:inline, body}, content_type, size),
    do: put_rewritten_meta(parsed, side, body, content_type, size)

  defp put_rewritten_meta(parsed, side, body, content_type, size),
    do: update_meta(parsed, &BodyRewrite.put_rewritten(&1, side, body, content_type, size))

  defp record_request_body_outcome(parsed, outcome),
    do: record_body_outcome(parsed, :request, outcome)

  defp record_body_outcome(parsed, side, outcome) do
    update_meta(parsed, &BodyRewrite.record_on(&1, side, outcome))
  end

  # The request's entity body (chunked framing removed, content coding
  # kept). Already read for matching, or read now, up to the hold's cap
  # (`BodyRewrite.hold_cap/3`).
  defp read_request_entity(state, %{prebuffered_body: raw} = parsed, _hold),
    do: {:ok, state, parsed, recordable_request_body(parsed, raw)}

  # A transformation rewrites a body the client sent; it does not give a
  # request without one a body (the H2 codec could not, without reframing
  # a stream the client already ended).
  #
  # A request that declares `Content-Length: 0` has a body, an empty one
  # (RFC 9110 §8.6), held as such: a Script then reads `""`, as it does
  # for an empty chunked body or an HTTP/2 stream with an empty DATA frame.
  defp read_request_entity(state, %{body_mode: :none} = parsed, %{spool: spool_opts}) do
    if declares_empty_body?(parsed),
      do: held_request_entity(state, parsed, BodySpool.open(spool_opts), spool_opts),
      else: {:skip, state, Unheld.no_body(:request)}
  end

  defp read_request_entity(
         state,
         %{body_mode: :content_length, content_length: n},
         %{cap: cap} = hold
       )
       when is_integer(n) and n > cap,
       do: {:over_hold, state, Unheld.over_hold(hold, :request)}

  # The body is read into a spool (`Proxy.BodySpool`): in memory up to the
  # exchange's spool threshold, past it in a file in the body storage
  # directory. The raw wire bytes are held, so a body the steps leave as it
  # was goes on as it came; a chunked body's entity is unwrapped into a
  # spool of its own for the steps. Every held body is released once the
  # exchange is done (`release_held_bodies/1`).
  defp read_request_entity(state, parsed, %{cap: cap, spool: spool_opts} = hold) do
    spool = BodySpool.open(spool_opts)

    result =
      case parsed.body_mode do
        :content_length ->
          read_n_raw(start_body_floor(state), parsed.content_length, spool)

        :chunked ->
          state = start_body_floor(state)
          read_chunked_raw(state, H1ChunkedDecoder.new(), state.recv_buffer, spool, 0, cap)
      end

    case result do
      {:ok, state, spool} ->
        held_request_entity(state, parsed, spool, spool_opts)

      # Past the instance's ceiling on a held body the request is refused
      # whatever its pipelines say (`BodyRewrite.refused/5`) and the
      # connection closes: what was read is dropped, never read back into
      # memory.
      {:over_cap, state, spool} when is_map_key(hold, :ceiling?) ->
        BodySpool.discard(spool)
        {:over_hold, state, Unheld.over_hold(hold, :request)}

      {:over_cap, state, spool} ->
        # Put the consumed prefix back; the body streams on unread.
        {:over_hold, put_back_held(state, spool), Unheld.over_hold(hold, :request)}

      {:spool_failed, cause, state, recovered} when is_binary(recovered) ->
        # The spool could not take the body (it failed, or the disk budget
        # is full); what was read goes back, and the body streams on
        # untouched, unless a refusing pipeline fails it.
        {:skip, %{state | recv_buffer: recovered <> state.recv_buffer}, Unheld.spool(cause)}

      {:spool_failed, cause, state, nil} ->
        # Bytes written to the spool's file before it failed are lost: the
        # request cannot be forwarded as it came. 503 either way, with a
        # `Retry-After` when the disk budget was full.
        fail_request_body_read(state, parsed, cause, <<>>)

      {:error, reason, state, spool} ->
        partial_raw = spooled_bytes(spool, Defaults.in_memory_hold_max_bytes())

        partial =
          if parsed.body_mode == :chunked, do: unwrap_chunked_body(partial_raw), else: partial_raw

        fail_request_body_read(state, parsed, reason, partial)
    end
  end

  defp held_request_entity(state, parsed, spool, spool_opts) do
    case BodySpool.to_body(spool) do
      {:ok, raw} ->
        parsed = held_raw(parsed, raw)

        case request_entity(parsed, raw, spool_opts) do
          {:ok, entity} ->
            parsed = parsed |> Map.put(:request_entity, entity) |> hold_body(entity)
            {:ok, state, parsed, recordable_request_body(parsed, raw)}

          # The entity's own spool failed, or the disk budget was full: the
          # raw body is read off the socket, so the request cannot go on.
          {:error, cause} ->
            Body.release(raw)
            fail_request_body_read(state, parsed, cause, <<>>)
        end

      {:error, :spool_failed} ->
        fail_request_body_read(state, parsed, :spool_failed, <<>>)
    end
  end

  defp held_raw(parsed, raw) do
    parsed
    |> Map.put(:prebuffered_body, raw)
    |> Map.put(:body_received_mono, System.monotonic_time(:microsecond))
    |> hold_body(raw)
  end

  # The entity (chunked framing removed) of a held raw body: the raw body
  # itself for a Content-Length body, else unwrapped, into a spool of its
  # own when the raw body is a file.
  defp request_entity(%{body_mode: :chunked}, {:file, _path, _size} = raw, spool_opts) do
    side = Keyword.fetch!(spool_opts, :side)
    spool = BodySpool.open(Keyword.put(spool_opts, :side, "#{side}-entity"))

    raw
    |> Body.stream()
    |> Enum.reduce_while({H1ChunkedDecoder.new(unwrap: true), spool}, fn chunk, {dec, spool} ->
      case H1ChunkedDecoder.feed(dec, chunk) do
        {:more, decoded, dec} -> feed_entity(spool, decoded, dec)
        {:done, decoded, _leftover, _trailers} -> feed_entity(spool, decoded, :done)
        {:error, _reason} -> {:halt, {:done, spool}}
      end
    end)
    |> case do
      {:failed, cause} -> {:error, cause}
      {_dec, spool} -> BodySpool.to_body(spool)
    end
  end

  defp request_entity(%{body_mode: :chunked}, raw, _spool_opts),
    do: {:ok, {:inline, unwrap_chunked_body(Body.read(raw))}}

  defp request_entity(_parsed, raw, _spool_opts), do: {:ok, raw}

  defp feed_entity(spool, decoded, next) do
    case BodySpool.feed(spool, decoded) do
      {:ok, spool} when next == :done -> {:halt, {:done, spool}}
      {:ok, spool} -> {:cont, {next, spool}}
      # The spool gave itself up (`BodySpool.feed/2`): no entity.
      {:error, cause, _recovered} -> {:halt, {:failed, cause}}
    end
  end

  # The start of a spool's bytes as one binary, at most `max`, the spool
  # given up: what the recording keeps of a body whose read failed.
  defp spooled_bytes(%BodySpool{} = spool, max) do
    case BodySpool.to_body(spool) do
      {:ok, body} ->
        bytes = Body.read_prefix(body, max)
        BodySpool.release_body(body)
        bytes

      {:error, :spool_failed} ->
        BodySpool.discard(spool)
        <<>>
    end
  end

  # What was read of a body that goes on unheld after all (over a hold
  # that lets it stream on), put back ahead of the socket's bytes: a spool
  # in memory into `recv_buffer`, one in a file read from the file as the
  # body streams (`do_recv_inbound/3`), so a body held up to a large limit
  # is never read whole into memory. The file is removed once open; its
  # bytes stay readable through the descriptor, which closes when read to
  # its end, at the next request head, or with the connection.
  defp put_back_held(%{recv_buffer: <<>>} = state, %BodySpool{} = spool) do
    case BodySpool.to_body(spool) do
      {:ok, {:file, path, _size} = body} ->
        case :file.open(path, [:read, :raw, :binary]) do
          {:ok, fd} ->
            BodySpool.release_body(body)
            %{close_inbound_prefix(state) | inbound_prefix: fd}

          {:error, reason} ->
            Logger.error(
              "[H1PoolForwarder] the held start of a request body cannot be read back " <>
                "(#{inspect(reason)}); it is sent on from memory"
            )

            %{state | recv_buffer: Body.read(body)}
        end

      {:ok, body} ->
        %{state | recv_buffer: Body.read(body)}

      {:error, :spool_failed} ->
        BodySpool.discard(spool)
        state
    end
  end

  # The chunked reader leaves `recv_buffer` empty at an overflow; were
  # anything in it, it must follow the held bytes, read into memory then.
  defp put_back_held(state, %BodySpool{} = spool) do
    held =
      case BodySpool.to_body(spool) do
        {:ok, body} ->
          bytes = Body.read(body)
          BodySpool.release_body(body)
          bytes

        {:error, :spool_failed} ->
          BodySpool.discard(spool)
          <<>>
      end

    %{state | recv_buffer: held <> state.recv_buffer}
  end

  # Closes the descriptor of a held body start put back by `put_back_held/2`.
  defp close_inbound_prefix(%{inbound_prefix: fd} = state) when fd != nil do
    _ = :file.close(fd)
    %{state | inbound_prefix: nil}
  end

  defp close_inbound_prefix(state), do: state

  # A body this exchange holds on disk, released with it.
  defp hold_body(parsed, {:file, _path, _size} = body),
    do: Map.update(parsed, :held_bodies, [body], &[body | &1])

  defp hold_body(parsed, _body), do: parsed

  # Every body file the exchange held: the spools and the request body a
  # response step kept (`Runner.keep_request_body?/1`).
  defp release_held_bodies(parsed) do
    kept = exchange_of(parsed) |> Map.get(:request_body)
    Enum.each([kept | Map.get(parsed, :held_bodies, [])], &release_if_file/1)
  end

  defp release_if_file({:file, _path, _size} = body), do: BodySpool.release_body(body)
  defp release_if_file(_body), do: :ok

  # The recording is the last reader of the files an exchange held: it links
  # what it keeps of them (`Recording.emit/2`), and their own names go once
  # it is emitted. Every exchange ends in an emit, an upstream failure's as
  # well as an answer's, and its `parsed` is the only one that names the
  # files the exchange added on its way, a streamed request's spool
  # (`pump_streamed_request/5`) among them: `forward_transformed/2` holds the
  # request as it was before forwarding.
  defp emit_exchange(acc, ctx, parsed) do
    tell_redaction(parsed)
    result = Recording.emit(acc, ctx, view: :lazy)
    release_held_bodies(parsed)
    result
  end

  # Read the complete request body off the inbound socket WITHOUT contacting
  # upstream. Returns `{:ok, state, raw_body, fed_buf}` where `raw_body` is
  # the exact wire bytes of the body (replayable to upstream verbatim) and
  # `fed_buf` is the InspectionBuffer fed with the DECODED entity body
  # (chunked framing stripped; Content-Encoding handled inside the buffer).
  # `state.recv_buffer` is left holding any pipelined bytes after the body.
  defp prebuffer_request_body(state, %{body_mode: :content_length, content_length: n}, buf) do
    case read_n_raw(start_body_floor(state), n, []) do
      {:ok, state, raw} ->
        # Content-length bodies carry no transfer framing — feed the raw
        # bytes straight in; the buffer decompresses per Content-Encoding.
        {_tag, buf} = InspectionBuffer.feed(buf, raw)
        {:ok, state, raw, buf}

      {:error, reason, state, partial_raw} ->
        # Content-length bodies carry no framing, so the partial raw bytes ARE
        # the partial entity body.
        {:error, reason, state, partial_raw}
    end
  end

  defp prebuffer_request_body(state, %{body_mode: :chunked}, buf) do
    # Chunked bodies have no declared length, so bound the raw accumulation at
    # the buffer's own cap to avoid an unbounded in-memory build-up (the
    # matcher can't see past the cap anyway). Over-cap → `{:over_cap, ...}`.
    cap = buf.cap_bytes
    state = start_body_floor(state)

    case read_chunked_raw(state, H1ChunkedDecoder.new(), state.recv_buffer, [], 0, cap) do
      {:ok, state, raw} ->
        # `raw` is the full chunked wire stream (framing + terminator) for
        # verbatim replay. The matcher needs the decoded entity body, so
        # unwrap once before feeding the inspection buffer.
        decoded = unwrap_chunked_body(raw)
        {_tag, buf} = InspectionBuffer.feed(buf, decoded)
        {:ok, state, raw, buf}

      {:over_cap, state, prefix_raw} ->
        {:over_cap, state, prefix_raw}

      {:error, reason, state, partial_raw} ->
        # `unwrap_chunked_body/1` decodes a truncated stream too (`{:more, ...}`),
        # so a body cut off mid-upload still records what did arrive.
        {:error, reason, state, unwrap_chunked_body(partial_raw)}
    end
  end

  # Read exactly `n` body bytes (content-length) from `recv_buffer` then the
  # inbound socket. The socket is read with length 0 — whatever has arrived —
  # so the rate floor sees every byte of progress; a positive length would
  # block until the whole block was in and report a slow-but-steady client as
  # silent (and, before the floor existed, 502'd any upload slower than 64 KiB
  # per read timeout). Over-read is safe: the bytes land in `recv_buffer` and
  # the clause below takes only `remaining`, leaving pipelined bytes in place.
  #
  # `acc` is iodata, or a `BodySpool` the bytes are fed to (a body held for
  # the steps); a spool that fails returns `{:spool_failed, cause, state,
  # recovered}` (`BodySpool.feed/2`).
  defp read_n_raw(state, 0, acc), do: {:ok, state, acc_done(acc)}

  defp read_n_raw(state, remaining, acc) when byte_size(state.recv_buffer) > 0 do
    take = min(remaining, byte_size(state.recv_buffer))
    chunk = binary_part(state.recv_buffer, 0, take)
    rest = binary_part(state.recv_buffer, take, byte_size(state.recv_buffer) - take)

    case acc_add(acc, chunk) do
      {:ok, acc} ->
        read_n_raw(%{state | recv_buffer: rest}, remaining - take, acc)

      {:error, cause, recovered} ->
        {:spool_failed, cause, %{state | recv_buffer: rest}, recovered}
    end
  end

  defp read_n_raw(state, remaining, acc) do
    case recv_body(state, 0) do
      {:ok, bytes, state} ->
        read_n_raw(%{state | recv_buffer: bytes}, remaining, acc)

      {:error, reason} ->
        # Hand the bytes already off the socket back with the error. They are
        # gone from the connection either way, so a caller that re-read the
        # body for recording would both wait again and stitch a gap into the
        # captured bytes.
        {:error, reason, state, acc_done(acc)}
    end
  end

  defp acc_add(%BodySpool{} = spool, bytes) do
    case BodySpool.feed(spool, bytes) do
      {:ok, spool} -> {:ok, spool}
      {:error, cause, recovered} -> {:error, cause, recovered}
    end
  end

  defp acc_add(acc, bytes), do: {:ok, [acc | bytes]}

  defp acc_done(%BodySpool{} = spool), do: spool
  defp acc_done(acc), do: IO.iodata_to_binary(acc)

  # Read the complete chunked body, accumulating the RAW wire bytes (framing
  # included) for verbatim replay. Uses the framing-preserving decoder so
  # `consumed` carries the size lines, CRLFs, and terminator.
  defp read_chunked_raw(state, decoder, buffer, acc, size, cap) do
    case H1ChunkedDecoder.feed(decoder, buffer) do
      {:done, consumed, leftover, _trailers} ->
        case acc_add(acc, consumed) do
          {:ok, acc} ->
            {:ok, %{state | recv_buffer: leftover}, acc_done(acc)}

          {:error, cause, recovered} ->
            {:spool_failed, cause, %{state | recv_buffer: leftover}, recovered}
        end

      {:more, consumed, new_decoder} ->
        read_chunked_more(state, new_decoder, acc, consumed, size + byte_size(consumed), cap)

      {:error, reason} ->
        {:error, reason, state, acc_done(acc)}
    end
  end

  defp read_chunked_more(state, decoder, acc, consumed, new_size, cap) do
    case acc_add(acc, consumed) do
      {:error, cause, recovered} ->
        {:spool_failed, cause, %{state | recv_buffer: <<>>}, recovered}

      # Over the inspection cap. Stop buffering and hand the consumed RAW
      # prefix back (framing-on mode forwards every input byte verbatim, so
      # the acc is the exact wire prefix). The caller re-streams it via
      # `recv_buffer` (prefix-then-stream) — no OOM, no 413.
      {:ok, acc} when new_size > cap ->
        {:over_cap, %{state | recv_buffer: <<>>}, acc_done(acc)}

      {:ok, acc} ->
        case recv_body(%{state | recv_buffer: <<>>}, 0) do
          {:ok, more, state} -> read_chunked_raw(state, decoder, more, acc, new_size, cap)
          {:error, reason} -> {:error, reason, state, acc_done(acc)}
        end
    end
  end

  # Strip chunked framing from a complete raw chunked body, returning the
  # decoded entity body for matcher evaluation.
  defp unwrap_chunked_body(raw) do
    case H1ChunkedDecoder.feed(H1ChunkedDecoder.new(unwrap: true), raw) do
      {:done, decoded, _leftover, _trailers} -> decoded
      {:more, decoded, _decoder} -> decoded
      {:error, _} -> <<>>
    end
  end

  # Serve a body-matcher mock on the inbound socket with NO upstream contact.
  # The request body has already been consumed into `raw_body` (and is not
  # forwarded), so unlike `serve_url_header_mock/3` there's no drain step.
  # Returns `:keep_alive` or `:close`.
  defp serve_body_matcher_mock(state, parsed, mock_response, raw_body) do
    {parsed, status_int, resp_headers, served_body, body_bin} =
      mock_response_after_steps(state, parsed, TestHook.create_response(mock_response))

    keep_alive? = parsed.keep_alive?

    acc =
      state
      |> start_mock_recording(parsed)
      |> capture_request_body(
        recordable_request_body(parsed, raw_body),
        # The mock's response delay was already slept; stamp the moment the
        # prebuffer actually finished or the upload time inflates by it.
        Map.get(parsed, :body_received_mono)
      )

    {wire_headers, acc} = spy_on_answer(state, parsed, acc, status_int, resp_headers, served_body)

    {response_bytes, sent_headers} =
      mock_answer_bytes(parsed, status_int, wire_headers, served_body, keep_alive?)

    case send_inbound(state, response_bytes) do
      :ok ->
        :telemetry.execute(
          [:alternera, :streaming, :h1_pool_forwarder, :mock, :served],
          %{system_time: System.system_time()},
          %{tenant_id: state.tenant_id, status: status_int, source: :body_matcher}
        )

        acc =
          acc
          |> Recording.capture_response_headers(
            status_pseudo(status_int) ++ mock_resp_headers_list(resp_headers)
          )
          |> Recording.put_response_sent_headers(sent_headers)
          |> Recording.capture_response_data(body_bin)

        emit_mock_recording(acc, state, stash_mock_test_meta(parsed, mock_response))
        if keep_alive?, do: :keep_alive, else: :close

      {:error, reason} ->
        Logger.warning("[H1PoolForwarder] body-mock send_inbound failed: #{inspect(reason)}")

        # The mock matched and `acc` already carries the request data; without
        # emitting here the exchange would vanish from the Observatory entirely.
        # Record it with the response we intended to send (mirrors the success
        # path) so the failed delivery is still diagnosable.
        acc
        |> Recording.capture_response_headers(
          status_pseudo(status_int) ++ mock_resp_headers_list(resp_headers)
        )
        |> Recording.put_response_sent_headers(sent_headers)
        |> Recording.capture_response_data(body_bin)
        |> emit_mock_recording(state, stash_mock_test_meta(parsed, mock_response))

        :close
    end
  end

  # Build a recording accumulator capturing whatever request body bytes we
  # managed to read before the inbound read failed, so a partial-upload
  # failure still records a non-zero `request_body_size`.
  #
  # The bytes come from the failed read itself. Re-draining the body from the
  # socket instead would make the client wait out a second read budget before
  # its 400/413, and — because the failed read already consumed and discarded
  # bytes — would splice the pre- and post-loss halves together as if they
  # were contiguous.
  defp recording_for_failed_body(state, parsed, partial_body) do
    acc = start_recording(state, parsed)

    if byte_size(partial_body) > 0,
      do: Recording.capture_request_data(acc, partial_body),
      else: acc
  end

  ## ── T101: URL/header-only mock dispatch (Phase G) ─────────────────────

  # Tenant-less requests never match a mock (TestExecutor short-circuits)
  # and `nil` tenant is the dispatcher's fall-through case anyway.
  defp maybe_serve_url_header_mock(%{tenant_id: nil} = state, parsed, _head_match),
    do: {:no_mock, state, parsed}

  defp maybe_serve_url_header_mock(state, parsed, head_match) do
    exchange_record_id = exchange_record_id(parsed)

    try do
      # Match first, execute second. Between the two we know WHICH test
      # matched, so a request body is only taken off the socket when that
      # test actually asserts on it.
      # Timed, because `execute_matched/5` below cannot measure a lookup that
      # already happened — without this the hot-path matching telemetry (and
      # the recorded execution's match time) reads zero for every mock hit.
      {pipeline_request, match_result, lookup_us, parsed} =
        case head_match do
          {:head, pipeline_request, match_result, lookup_us, _mode} ->
            {pipeline_request, match_result, lookup_us, parsed}

          nil ->
            # The body is there but was not read: body conditions fail.
            pipeline_request = state |> head_pipeline_request(parsed) |> TestHook.unavailable()

            {result, lookup_us, mode} =
              TestHook.find_match_measured(pipeline_request, state.tenant_id)

            {pipeline_request, result, lookup_us, add_test_matching(parsed, lookup_us, mode)}
        end

      case match_result do
        {:ok, test, match_info} ->
          parsed = watch_mock_answer(state, parsed, pipeline_request, test)

          case capture_request_body_after_match(state, parsed, pipeline_request, test) do
            {:refused, state} ->
              # The body read failed and a 400/413 was already sent — the
              # exchange is over; the connection must close (unread body
              # bytes may still be on the wire).
              {:refused, state}

            {state, parsed, pipeline_request, captured_body} ->
              run_matched_mock(
                state,
                parsed,
                pipeline_request,
                test,
                match_info,
                exchange_record_id,
                captured_body,
                lookup_us
              )
          end

        {:error, miss} when miss in [:no_match, :no_tests, :no_host_tests] ->
          # Ordinary misses, not failures: TestMatcher returns :no_match for
          # every unmatched request, and :no_tests / :no_host_tests on cold
          # cache when the tenant/host has no mocks or spies at all. Regular
          # forward path, not worth a log line.
          {:no_mock, state, parsed}

        {:error, reason} ->
          # W8.19: falling through to the regular forward path is right,
          # but a TestExecutor error means mocks/spies silently stopped
          # firing for this tenant — that must be visible.
          Logger.warning(
            "[H1PoolForwarder] TestExecutor mock dispatch failed " <>
              "(#{parsed.method} #{parsed.host}): #{inspect(reason)} — forwarding without mock"
          )

          {:no_mock, state, parsed}

        _ ->
          {:no_mock, state, parsed}
      end
    rescue
      e ->
        Logger.warning(
          "[H1PoolForwarder] TestExecutor error: " <>
            Exception.format(:error, e, __STACKTRACE__)
        )

        {:no_mock, state, parsed}
    end
  end

  defp run_matched_mock(
         state,
         parsed,
         pipeline_request,
         test,
         match_info,
         exchange_record_id,
         captured_body,
         lookup_us
       ) do
    case TestHook.execute_matched(
           test,
           match_info,
           pipeline_request,
           state.tenant_id,
           lookup_us
         ) do
      {:ok, mock_response} ->
        parsed =
          parsed
          |> Map.put(:mock_exchange_record_id, exchange_record_id)
          |> put_spy_request(pipeline_request)

        case captured_body do
          # The body is already consumed, so serve through the path that
          # records the buffered bytes instead of draining the socket again.
          # That helper answers with a bare keep-alive decision (it is called
          # straight from the inspection path), so wrap it in the
          # `{:served, decision, state}` shape this function contracts for.
          {:captured, raw_body} ->
            {:served, serve_body_matcher_mock(state, parsed, mock_response, raw_body), state}

          :none ->
            serve_url_header_mock(state, parsed, mock_response)
        end

      {:spy_and_continue, spy_info} ->
        # T103: spy match at HEADERS time (URL/header-only assertions).
        # Thread spy_info through to the exchange so `recv_phase/4` can
        # inject `alternera-test-*` headers into the response head
        # and `evaluate_spy_assertions/4` can score the result post-
        # response. Mirrors H2HolderCodec's `put_spy_info/3` arm.
        {:spy, Map.put(spy_info, :pipeline_request, pipeline_request), state, parsed}

      _ ->
        {:no_mock, state, parsed}
    end
  end

  # Take the request body off the socket for a test that asserts on it, or
  # for a mock whose response script reads `req.body`
  # (`MockScript.reads_request_body?/1`).
  #
  # Only reached once a test has MATCHED, so an assertion or a script never
  # costs the tenant anything on requests it doesn't apply to. The mock path
  # drains this body anyway (`drain_request_body_for_mock/2`) and the forward
  # path replays it from `:prebuffered_body`, so the bytes are read exactly
  # once either way.
  #
  # Returns the (possibly advanced) socket state, `parsed` carrying the raw
  # bytes for replay, the rule request carrying the DECODED body for
  # evaluation, and whether anything was captured. A body that is not read
  # leaves the request's empty placeholder, which a script reads as nil.
  defp capture_request_body_after_match(state, parsed, pipeline_request, test) do
    no_capture = {state, parsed, pipeline_request, :none}
    cap = body_capture_cap(state, test, Map.get(parsed, :spy_info))

    cond do
      cap == nil ->
        no_capture

      parsed.body_mode == :none ->
        no_capture

      # The inspection path already buffered and evaluated with the body.
      Map.has_key?(parsed, :prebuffered_body) or Map.get(parsed, :skip_body_inspection) ->
        no_capture

      not body_within_cap?(parsed, cap) ->
        # Declared larger than the cap: the assertion evaluates against the
        # empty default rather than half a payload, a script reads nil, and
        # the skip is visible.
        emit_body_inspection_skipped(state, parsed, declared_body_size(parsed), :over_cap, cap)
        no_capture

      true ->
        prebuffer_body_after_match(state, parsed, pipeline_request, cap)
    end
  end

  # The cap a matched test's body is read up to, or nil when nothing it does
  # reads the body: `body_inspect_max_bytes` for assertions, as before, and
  # `body_match_max_bytes` for a response script, the cap of every body read
  # to answer a mock. Mirrors `H2HolderCodec.body_capture_cap/2`. A spy
  # watching a mock's answer (`watch_mock_answer/4`) reads it for its
  # assertions too: the larger cap of the two.
  defp body_capture_cap(state, test, nil), do: body_capture_cap(state, test)

  defp body_capture_cap(state, test, spy_info) do
    case {body_capture_cap(state, test), body_capture_cap(state, spy_info)} do
      {nil, cap} -> cap
      {cap, nil} -> cap
      {a, b} -> max(a, b)
    end
  end

  defp body_capture_cap(state, test) do
    cond do
      SpyInjection.assertions_touch_request_body?(Map.get(test, :assertions)) ->
        inspection_buf_cap(state)

      TestHook.reads_request_body?(test) ->
        body_match_cap(state)

      true ->
        nil
    end
  end

  defp prebuffer_body_after_match(state, parsed, pipeline_request, cap) do
    buf =
      InspectionBuffer.allocate(cap, inspection_content_encoding(parsed),
        tenant_id: state.tenant_id
      )

    case prebuffer_request_body(state, parsed, buf) do
      {:ok, state, raw_body, fed_buf} ->
        decoded =
          case InspectionBuffer.complete(fed_buf) do
            {:ok, body} -> body
            {:skip, _} -> <<>>
          end

        parsed =
          parsed
          |> Map.put(:prebuffered_body, raw_body)
          |> Map.put(:body_received_mono, System.monotonic_time(:microsecond))

        {state, parsed, Map.put(pipeline_request, :body, decoded), {:captured, raw_body}}

      {:over_cap, state, prefix_raw} ->
        _ = InspectionBuffer.release(buf)

        emit_body_inspection_skipped(
          state,
          parsed,
          byte_size(prefix_raw),
          :over_cap,
          buf.cap_bytes
        )

        {%{state | recv_buffer: prefix_raw <> state.recv_buffer}, parsed, pipeline_request, :none}

      {:error, reason, state, partial_body} ->
        # Body bytes have already been consumed and discarded by the failed
        # read — proceeding would restart the forward pump mid-body (bogus
        # 400s blamed on the wrong bytes, a desynced body upstream, or a hang
        # until read_timeout_ms). Refuse here with the same status the
        # non-assertion inspection path answers for the same bytes.
        _ = InspectionBuffer.release(buf)

        Logger.warning(
          "[H1PoolForwarder] could not read request body for assertions " <>
            "(#{parsed.method} #{parsed.host}): #{inspect(reason)} — refusing"
        )

        status = prebuffer_failure_status(reason)
        acc = recording_for_failed_body(state, parsed, partial_body)

        emit_failure_recording(state, parsed, acc, status, nil,
          termination: body_read_termination(reason),
          termination_phase: :request_body
        )

        send_error_safe(state, status, prebuffer_failure_body(reason))
        {:refused, state}
    end
  end

  # Status for a request body the prebuffer could not read in full. A floor
  # expiry is the client's fault on THIS hop and answers the same 408 as the
  # forward pump (`request_failure_status/1`), the bridge and the H2 door —
  # the prebuffer used to fold it into the generic 400, so the same drip was
  # a "bad request" on a body-inspecting tenant and a "request timeout"
  # everywhere else.
  defp prebuffer_failure_status(:body_too_large), do: 413

  # The body spool lost bytes it had taken (a write to its file failed): the
  # proxy's failure, not the client's.
  defp prebuffer_failure_status(:spool_failed), do: 503

  # The disk budget for held bodies was full mid-body: the instance's load,
  # which a retry may find gone (`Unheld.disk_budget/0`).
  defp prebuffer_failure_status(:disk_budget), do: 503

  defp prebuffer_failure_status(reason)
       when reason in [:inbound_body_timeout, :inbound_body_too_slow],
       do: BodyRateFloor.refusal_status()

  # A secret reference in a Request step's call body that could not be
  # resolved (`resolve_forward_call_body/2`): the proxy's failure, not the
  # client's.
  defp prebuffer_failure_status({:secret_reference, _reason}), do: 502

  defp prebuffer_failure_status(_reason), do: 400

  # `nil` keeps `send_error_safe/3`'s default body for the status.
  defp prebuffer_failure_body(reason)
       when reason in [:inbound_body_timeout, :inbound_body_too_slow],
       do: BodyRateFloor.refusal_body(reason)

  defp prebuffer_failure_body({:secret_reference, reason}),
    do: "Bad gateway - a secret reference in the request could not be resolved: #{reason}"

  defp prebuffer_failure_body(_reason), do: nil

  defp prebuffer_failure_headers(:disk_budget) do
    ms = Unheld.retry_after_ms(Unheld.disk_budget(), :request)
    [{"Retry-After", Integer.to_string(div(ms + 999, 1000))}]
  end

  defp prebuffer_failure_headers(_reason), do: []

  # Build the rule-engine request map from the parsed H1 head with an
  # empty body. URL/header-only matchers don't need the body; body-matcher
  # dispatch (T103) re-runs TestExecutor with the inspected body bytes.
  defp build_pipeline_request(state, parsed) do
    raw_target = parsed.target

    {clean_path, query_string, query_params} = split_target(raw_target)
    headers_map = headers_list_to_map(parsed.headers)
    scheme = pipeline_request_scheme(state, parsed)

    %{
      # The exchange's record id, minted when the head was read: a failing
      # pipeline step's log line and telemetry name the exchange by it.
      id: Map.get(parsed, :exchange_record_id),
      # What the steps stamp their secret references with (`TenantVars`),
      # and the parts that hold such a reference so far: a test is matched
      # against the request without searching it for one when none does
      # (`WireSecrets.unstamp_request/1`).
      secret_token: Map.get(parsed, :secret_token),
      secrets: meta_of(parsed).secrets,
      # The trace, when it is not the exchange's own id, with the flags and
      # `tracestate` it arrived with: a Request step's call inherits them.
      trace_id: Map.get(parsed, :trace_id),
      trace_flags: Map.get(parsed, :trace_flags),
      tracestate: Map.get(parsed, :tracestate),
      method: parsed.method,
      url:
        "#{scheme}://#{parsed.host}:#{parsed.port}#{full_path_for_url(raw_target, clean_path, query_string)}",
      headers: headers_map,
      host: parsed.host,
      path: clean_path,
      query_string: query_string,
      query_params: query_params,
      scheme: scheme,
      port: parsed.port,
      client_ip: Map.get(state, :client_ip) || "127.0.0.1",
      tenant_id: state.tenant_id,
      # TestMatcher reads request[:auth_info] to resolve per-client
      # mock_version/spy_version pinning; without it those overrides always
      # fall back to the tenant-level active version.
      auth_info: Map.get(state, :auth_info),
      # A reverse site's verified client certificate (`SSL.ClientIdentity`),
      # `${client_cert.<field>}` and a script's `req.client_cert`.
      client_cert: client_cert_of(state),
      # A `key_exchange` condition's client connection (`client_key_exchange`).
      key_exchange: Map.get(state, :client_key_exchange),
      body: <<>>,
      call_depth: Map.get(parsed, :call_depth, 0),
      # A Request step's call: when its pipelines must be done
      # (`Proxy.ForwardCall`), which bounds every step's time left.
      call_deadline: call_deadline(state),
      # A source trigger's message run: its pipelines never bypass
      # (`Pipelines.Runner`'s `no_bypass?`).
      pipeline_no_bypass: match?(%{forward_call: %{no_bypass: true}}, state),
      # What the head declares, for the `has_request_body` condition: a
      # Content-Length above zero or a chunked transfer coding. The body
      # itself has not arrived, and a chunked one may still turn out empty.
      has_body: parsed.body_mode != :none
    }
    |> with_no_upstream(state)
    |> with_upstream_url(state)
  end

  defp call_deadline(%{forward_call: %{deadline: deadline}}) when is_integer(deadline),
    do: deadline

  defp call_deadline(_state), do: nil

  defp client_cert_of(%{auth_info: %{client_cert: cert}}), do: cert
  defp client_cert_of(_state), do: nil

  # An answer-only reverse site (`fixed_upstream: nil`) tells the runner so:
  # a cascade that ends at an Upstream step then fails `no_upstream` and
  # goes to On error (`Runner.finish_cascade/2`), where a Continue that
  # ends there gets the site's 404 (`serve_no_upstream/2`).
  defp with_no_upstream(request, %{reverse: %{fixed_upstream: nil}}),
    do: Map.put(request, :no_upstream?, true)

  defp with_no_upstream(request, %{forward_call: %{no_site: true}}),
    do: Map.put(request, :no_upstream?, true)

  defp with_no_upstream(request, _state), do: request

  # Where a reverse site sends the request: its fixed upstream, whose scheme,
  # host and port differ from the client-facing ones the request carries. An
  # Authorize step picks the auth profile for it (`Plugins.Authorize`). The
  # runner refreshes it after each step (`UpstreamUrl.refresh/1`), so a step
  # after a rewrite that moved the target reads where the door will dial.
  defp with_upstream_url(request, %{reverse: %{fixed_upstream: %{host: host, port: port} = up}})
       when is_binary(host) and is_integer(port),
       do: UpstreamUrl.put(request, up)

  defp with_upstream_url(request, _state), do: request

  # Scheme for rule/mock/test matching. Forward path: the upstream scheme
  # (unchanged legacy behavior). Reverse mode (feature 026): rules/mocks/
  # tests match the CLIENT-FACING identity, so use the listener-transport
  # scheme captured at parse time (`:original_scheme`) — the site's fixed
  # ORIGIN scheme in `state.upstream_scheme` is a dial detail (a TLS
  # reverse listener may front a plain-HTTP upstream). A rule-rewritten
  # scheme still wins, mirroring `upstream_scheme_for/2`.
  defp pipeline_request_scheme(state, parsed) do
    case Map.get(state, :reverse) do
      nil ->
        to_string(state.upstream_scheme)

      _ ->
        to_string(
          Map.get(parsed, :rewritten_scheme) || Map.get(parsed, :original_scheme) ||
            state.upstream_scheme
        )
    end
  end

  defp split_target(target) do
    bare =
      case target do
        "http://" <> _ -> uri_path_and_query(target)
        "https://" <> _ -> uri_path_and_query(target)
        other -> other
      end

    case String.split(bare, "?", parts: 2) do
      [p] ->
        {p, "", %{}}

      [p, q] ->
        params =
          q
          |> String.split("&", trim: true)
          |> Enum.reduce(%{}, fn pair, acc ->
            case String.split(pair, "=", parts: 2) do
              [k, v] -> Map.put(acc, k, v)
              [k] -> Map.put(acc, k, "")
            end
          end)

        {p, q, params}
    end
  end

  defp full_path_for_url(_raw, clean_path, ""), do: clean_path
  defp full_path_for_url(_raw, clean_path, q), do: clean_path <> "?" <> q

  # `headers` is `parsed.headers`, or the recorded view of it: names in
  # lower case (`put_request_head/4`).
  defp headers_list_to_map(headers) do
    Enum.reduce(headers, %{}, fn {key, v}, acc ->
      case Map.get(acc, key) do
        nil -> Map.put(acc, key, v)
        existing -> Map.put(acc, key, HeaderFold.join(key, existing, v))
      end
    end)
  end

  # Synthesize the mock response on the inbound socket, drain any
  # request body bytes (so the inbound TCP buffer doesn't carry into
  # the next request on a keep-alive connection), then emit a `:mock`-
  # tagged recording and fire the AutoMockDispatch hook against the
  # synthesized exchange view. Mirrors `H2HolderCodec.serve_mock_stream/5`.
  defp serve_url_header_mock(state, parsed, mock_response) do
    # Drain inbound request body BEFORE writing the response, so the
    # client's body bytes don't get parsed as the start of the next
    # request on a keep-alive socket. Best-effort — on socket errors
    # we abandon keep-alive.
    {acc0, state, drain_outcome} = drain_request_body_for_mock(state, parsed)

    if drain_outcome == :refused do
      # Malformed chunked framing in the request body: the forward path
      # answers 400 for these bytes — the mock's success must not mask the
      # refusal (and a mock-backed test could otherwise never observe it).
      emit_failure_recording(state, parsed, acc0, 400, nil, termination_phase: :request_body)
      send_error_safe(state, 400)
      {:served, :close, state}
    else
      {parsed, status_int, resp_headers, served_body, body_bin} =
        mock_response_after_steps(state, parsed, TestHook.create_response(mock_response))

      {wire_headers, acc0} =
        spy_on_answer(state, parsed, acc0, status_int, resp_headers, served_body)

      # Build the start-line + headers block. `Connection: close` semantics
      # follow the inbound request — H2HolderCodec's mock path leaves the
      # H2 stream open for keep-alive; here we honor `parsed.keep_alive?`
      # so the next request can pipeline on the same TCP socket.
      {response_bytes, sent_headers} =
        mock_answer_bytes(parsed, status_int, wire_headers, served_body, parsed.keep_alive?)

      serve_url_header_mock_response(
        state,
        parsed,
        mock_response,
        acc0,
        response_bytes,
        status_int,
        resp_headers,
        body_bin,
        sent_headers,
        parsed.keep_alive? and drain_outcome == :complete
      )
    end
  end

  defp serve_url_header_mock_response(
         state,
         parsed,
         mock_response,
         acc0,
         response_bytes,
         status_int,
         resp_headers,
         body_bin,
         sent_headers,
         keep_alive?
       ) do
    case send_inbound(state, response_bytes) do
      :ok ->
        :telemetry.execute(
          [:alternera, :streaming, :h1_pool_forwarder, :mock, :served],
          %{system_time: System.system_time()},
          %{tenant_id: state.tenant_id, status: status_int}
        )

        # Build a recording accumulator tagged as :mock and emit a
        # synthesized exchange view so AutoMockDispatch can run.
        acc =
          acc0
          |> Recording.capture_response_headers(
            status_pseudo(status_int) ++ mock_resp_headers_list(resp_headers)
          )
          |> Recording.put_response_sent_headers(sent_headers)
          |> Recording.capture_response_data(body_bin)

        emit_mock_recording(acc, state, stash_mock_test_meta(parsed, mock_response))

        decision = if keep_alive?, do: :keep_alive, else: :close
        {:served, decision, state}

      {:error, reason} ->
        Logger.warning("[H1PoolForwarder] mock send_inbound failed: #{inspect(reason)}")

        # Same gap as the body-mock path: emit the matched mock as a recording
        # so a failed delivery still appears in the Observatory rather than
        # silently disappearing.
        acc0
        |> Recording.capture_response_headers(
          status_pseudo(status_int) ++ mock_resp_headers_list(resp_headers)
        )
        |> Recording.put_response_sent_headers(sent_headers)
        |> Recording.capture_response_data(body_bin)
        |> emit_mock_recording(state, stash_mock_test_meta(parsed, mock_response))

        {:served, :close, state}
    end
  end

  # The mock's answer after the matched pipelines' response steps
  # (`MockResponseSteps`), the same steps an upstream answer goes through:
  # `{parsed, status, headers, body to send, mock body}`. `parsed` carries
  # the steps' outcomes, the headers before them and the rewritten body for
  # the recording; the exchange records the mock's own body as the response
  # body, as it records an upstream's.
  defp mock_response_after_steps(state, parsed, %Alternera.Proxy.Response{} = response) do
    status = response.status || 200
    mock_body = resolve_mock_body(response.body)

    {meta, headers, served_body} =
      MockResponseSteps.apply(
        meta_of(parsed),
        mock_resp_headers_list(response.headers),
        mock_body,
        tenant_id: state.tenant_id,
        status: status,
        method: parsed.method,
        cap: inspection_buf_cap(state),
        label: "H1PoolForwarder",
        exchange_id: exchange_record_id(parsed)
      )

    # A response step that answered or failed (a body step refused for a
    # body not held, a Respond or Fail after a body step) ends the mock's
    # answer, as it ends an upstream's: its answer, or the fail-closed one,
    # is what the client gets and what is recorded.
    stop =
      case meta do
        %ExchangeMetadata{} -> PipelineHook.stop(ExchangeMetadata.exchange(meta))
        _none -> nil
      end

    case LocalAnswer.for_stop(stop) do
      nil ->
        {Map.put(parsed, :metadata, meta), status, headers, served_body, mock_body}

      {_kind, answer} ->
        {Map.put(parsed, :metadata, LocalAnswer.put_recording(meta, stop)), answer.status,
         answer.headers, answer.body, answer.body}
    end
  end

  # Drain the request body into a recording accumulator for a mock-served
  # exchange (no upstream connection). We reuse the existing drain helpers
  # so chunked / content-length / no-body cases are handled identically
  # to the early-failure path. Returns `{acc, state, outcome}` — on
  # `:incomplete` (drain budget expired / socket error) the caller drops
  # keep-alive so the next request on the socket doesn't start mid-body;
  # on `:refused` (malformed chunked framing) the caller must answer 400
  # instead of the mock — the forward path refuses the same bytes, and a
  # mock must not mask that. A `:complete` drain with leftover bytes in
  # `recv_buffer` is a legally pipelined next request — keep-alive stands
  # and the bytes are parsed on the next loop iteration.
  defp drain_request_body_for_mock(state, parsed) do
    acc = start_mock_recording(state, parsed)

    case parsed.body_mode do
      :none ->
        {acc, state, :complete}

      _ ->
        drain_request_body_to_acc(state, parsed, acc)
        |> then(fn {outcome, acc2, state2} -> {acc2, state2, outcome} end)
    end
  end

  # The recorded request headers, with the Host header restored to the value
  # the client sent (pre-rewrite). The rewritten Host goes to the upstream;
  # the recording should reflect the original request. No-op (value-wise) when
  # nothing was stashed or the request had no Host header.
  #
  # Header NAMES are lower case whether or not a pipeline fired, as the
  # case-sensitive JSONB lookups against the stored `request_headers` need:
  # `parsed.headers` keeps them so through every rebuild (`put_request_head/4`),
  # while the wire case for the bytes sent UPSTREAM lives in `headers_block`.
  defp recorded_request_headers(parsed) do
    case Map.get(parsed, :original_host_header) do
      nil ->
        parsed.headers

      original_host ->
        Enum.map(parsed.headers, fn
          {"host", _v} -> {"host", original_host}
          header -> header
        end)
    end
  end

  # Path-and-query for the recorded/matched identity, taken from the ORIGINAL
  # request-line target (pre-rule) so a `path`/`rewrite_url` rule that mutated
  # `parsed.target` doesn't leak the rewritten upstream path into the exchange.
  # Absolute-form targets (proxy-form request line, `GET http://h:p/abs`) are
  # reduced to their path-and-query — `Recording.build_url/3` and the URL
  # matcher both expect just the path in `:path`. Falls back to the live target
  # for callers that didn't go through `parse_request_head/2`.
  defp recorded_path(parsed) do
    case Map.get(parsed, :original_target) || parsed.target do
      "http://" <> _ = t -> uri_path_and_query(t)
      "https://" <> _ = t -> uri_path_and_query(t)
      other -> other
    end
  end

  defp start_mock_recording(state, parsed) do
    path = recorded_path(parsed)

    # Record the ORIGINAL client-facing identity (pre-rewrite), not the
    # rewritten upstream target. Falls back to live values when no original
    # was stashed (e.g. callers that didn't go through parse_request_head).
    rec_scheme = Map.get(parsed, :original_scheme) || to_string(state.upstream_scheme)
    rec_host = Map.get(parsed, :original_host) || parsed.host
    rec_port = Map.get(parsed, :original_port) || parsed.port
    rec_authority = "#{rec_host}:#{rec_port}"

    pseudo = [
      {":method", parsed.method},
      {":scheme", rec_scheme},
      {":authority", rec_authority},
      {":path", path}
    ]

    url = "#{rec_scheme}://#{rec_authority}#{path}"
    request_content_type = request_header(parsed, "content-type")

    Recording.start_stream(
      request_headers: pseudo ++ recorded_request_headers(parsed),
      # `parsed.headers`: the parser's list, lower case already.
      request_names_lower?: true,
      dropped_request_headers: Map.get(parsed, :dropped_forwarding),
      # Anchor to arrival, not to now: a mock's response delay was already
      # slept by the time this runs, and without these the exchange would be
      # stamped after the sleep and report only the tail.
      started_at: Map.get(parsed, :arrived_at),
      started_mono: Map.get(parsed, :arrived_mono),
      # Reuse the id pre-generated before TestExecutor ran (when present) so
      # the mock's test_executions row links to this exchange.
      record_id: Map.get(parsed, :mock_exchange_record_id) || exchange_record_id(parsed),
      url: url,
      on_overflow: overflow_strategy_for(state.tenant_id, url, parsed),
      directives: meta_of(parsed).directives,
      threshold: BodyStorage.inline_threshold(),
      record_exchange: recording(state),
      tenant_id: state.tenant_id,
      request_content_type: request_content_type
    )
  end

  defp emit_mock_recording(acc, state, parsed) do
    ctx = %{
      tenant_id: state.tenant_id,
      client_ip: state.client_ip,
      client_protocol: parsed.version,
      # No upstream connection was opened — no upstream protocol /
      # ALPN to report. Leave nil so the recorder/UI shows blanks
      # rather than stale values.
      upstream_protocol: nil,
      alpn_protocol: nil,
      inbound_connection_id: state.inbound_connection_id,
      outbound_connection_id: nil,
      upstream_called: false,
      auth_method: get_in(state.auth_info || %{}, [:method]),
      client_id: get_in(state.auth_info || %{}, [:client_id]),
      client: RecordedClient.fields(state.auth_info),
      environment: RequestEnvironment.fetch(state.auth_info),
      draft: DraftCall.recorded(state.auth_info),
      simulation: Simulated.of(state.auth_info),
      draft_run?: DraftCall.runs_draft?(state.auth_info),
      # T103: a mock match carries the matched test's id (stamped on
      # `parsed` by the serve path). Thread it so the recording records
      # `test_executed: true` + `executed_test_id` — mocks have no
      # `spy_test_info`, so without this the exchange recorded
      # `test_executed: false`.
      executed_test_id: Map.get(parsed, :executed_test_id),
      test_execution_id: Map.get(parsed, :mock_test_execution_id),
      # The mock answered, but its request assertions may have failed — the
      # exchange says so instead of reporting a clean mock hit.
      test_assertion_failed: Map.get(parsed, :mock_test_assertion_failed, false),
      record_exchange: recording(state),
      redact_credentials: redact_credentials?(state),
      assistant_traffic: assistant_traffic?(state)
    }

    ctx = put_reverse_recording_ctx(ctx, state, parsed)

    # Parity with do_emit_recording: thread the metadata so a mock fired BY a
    # pipeline records `pipelines_applied: true` (+ applied_pipeline_ids)
    # instead of falsely reporting no rules ran. A spy that watched the
    # mock's answer leaves its result.
    ctx = ctx |> Map.put(:metadata, recording_meta(parsed)) |> put_spy_test_info(acc)

    result = emit_exchange(acc, ctx, parsed)
    dispatch_auto_mock(result, state, parsed)
    result
  end

  # Extract the matched test's id + execution id from a mock response so
  # the mock-serve recording can stamp `executed_test_id`. Tolerant of a
  # missing `:metadata` map.
  defp stash_mock_test_meta(parsed, mock_response) do
    meta = Map.get(mock_response, :metadata) || %{}

    parsed
    |> put_test_kind(:mock, Map.get(meta, :test_id))
    |> Map.put(:executed_test_id, Map.get(meta, :test_id))
    |> Map.put(:mock_test_execution_id, Map.get(meta, :test_execution_id))
    |> Map.put(:mock_test_assertion_failed, Map.get(meta, :assertion_failed, false))
  end

  ## ── T102: Pipelines.Engine integration (Phase G) ─────────────────────
  #
  # Mirrors `H2HolderCodec.run_pipeline_engine/2` (T010). Runs at HEADERS-
  # received time BEFORE T101 URL/header-only mock dispatch so that
  # header-mutation rules see the decoded header list first, matching the
  # H2 ordering. FR-020 header-order preservation is best-effort: headers
  # that survive a mutation keep their original wire position; new headers
  # are appended in rule-definition order.
  #
  # Returns one of:
  #   {:transformed, parsed}       — rules mutated parsed.headers +
  #                                   parsed.headers_block; proceed
  #   {:unchanged, parsed}         — no mutation; proceed with original

  #   {:read_body, parsed}         — a rule's body condition decides; the
  #                                   body must be read and the rules
  #                                   applied again (`apply_pipelines_with_body/3`)

  defp run_pipeline_engine(%{tenant_id: nil}, parsed), do: {:unchanged, parsed}

  defp run_pipeline_engine(state, parsed) do
    pipeline_request = decision_request(state, parsed)
    body? = parsed.body_mode != :none
    tenant_id = state.tenant_id
    opts = pipeline_opts(state)

    decide = fn -> PipelineHook.decide(pipeline_request, tenant_id, body?, opts) end

    decided =
      case PipelineHook.decision_place(pipeline_request, tenant_id, opts) do
        :inline ->
          decide(pipeline_request, decide, :inline)

        # A request to a host no pipeline names runs no step, so its decision
        # needs no process to be stopped in: it is made here
        # (`PipelineHook.decide_without_steps/4`). A raise there is handled
        # as one in the process is, by the `rescue` below.
        place ->
          case PipelineHook.decide_without_steps(pipeline_request, tenant_id, body?, opts) do
            {:ok, _decision} = decided -> decided
            :steps -> decide(pipeline_request, decide, place)
          end
      end

    case decided do
      {:ok, {:head, decision}} -> handle_pipeline_decision(state, parsed, decision)
      {:ok, :read_body} -> {:read_body, parsed}
      {:failed, tracked} -> {:unchanged, put_engine_outcome(parsed, tracked, [])}
      :error -> decision_errored(parsed, pipeline_request)
    end
  rescue
    e -> engine_error(state, parsed, e, __STACKTRACE__)
  end

  # The rules again, once the body was read for them: `match_body` is
  # `{:ok, decoded}`, or `:unavailable` when it could not be (over the cap,
  # an unsupported coding), and then their body conditions fail.
  defp apply_pipelines_with_body(state, parsed, match_body) do
    pipeline_request = decision_request(state, parsed)
    tenant_id = state.tenant_id
    opts = pipeline_opts(state)

    decide = fn -> PipelineHook.with_body(pipeline_request, tenant_id, match_body, opts) end

    case decide(pipeline_request, decide, body_decision_place(pipeline_request, match_body, opts)) do
      {:ok, decision} -> handle_pipeline_decision(state, parsed, decision)
      {:failed, tracked} -> {:unchanged, put_engine_outcome(parsed, tracked, [])}
      :error -> decision_errored(parsed, pipeline_request)
    end
  rescue
    e -> engine_error(state, parsed, e, __STACKTRACE__)
  end

  # A body over the inline threshold is matched outside this process.
  defp body_decision_place(request, match_body, opts) do
    small? =
      case match_body do
        {:ok, decoded} -> PipelineHook.small_body?({decoded, nil})
        :unavailable -> true
      end

    if small?,
      do: PipelineHook.decision_place(request, Map.get(request, :tenant_id), opts),
      else: :process
  end

  # A decision that raised: the request goes on as if no pipeline matched,
  # under the settings of the environment it runs in; a draft call is answered
  # as a decision that failed.
  defp decision_errored(parsed, pipeline_request),
    do:
      {:unchanged,
       put_engine_outcome(parsed, PipelineHook.decision_errored(pipeline_request), [])}

  # A raise while the request is built for the engine or its decision
  # applied, outside the task: logged, and the request goes on unchanged,
  # as a raise anywhere in the decision did when it ran inline. A draft call
  # is refused; the request for the engine may be what raised, so the stop is
  # made from what is known without it.
  defp engine_error(state, parsed, exception, stacktrace) do
    Logger.warning(
      "[H1PoolForwarder] Pipelines.Engine error: " <>
        Exception.format(:error, exception, stacktrace)
    )

    if DraftCall.runs_draft?(state.auth_info) do
      decision_errored(parsed, %{
        id: Map.get(parsed, :exchange_record_id),
        tenant_id: state.tenant_id,
        auth_info: state.auth_info
      })
    else
      {:unchanged, parsed}
    end
  end

  # The request the decision runs on. It names this process as the
  # exchange's owner (`pipeline_owner`, `Runner.flight_owner/1`): the
  # decision runs in a task, and a cache flight it leads is led by this
  # process, which outlives the task.
  defp decision_request(state, parsed),
    do: state |> build_pipeline_request(parsed) |> Map.put(:pipeline_owner, self())

  # The decision: here (`PhaseTask.inline/1`) when `place` is `:inline`,
  # every step it may run having promised to return in time. Otherwise in
  # the connection's phase process (`PhaseTask.kept/2`), so a step that runs past its timeout is stopped with
  # that process (`Pipelines.StepWatchdog`) and never with this connection, and a decision that hangs ends at the
  # bound with an answer instead of a held socket. This process has one
  # request in flight and nothing to serve meanwhile, so it waits.
  #
  # `{:ok, result}` is what `decide` returned; `{:failed, request}` the
  # request with the stop a decision that could not be made answers with
  # (a step's timeout killed it, it died, or it ran past the bound), which
  # the request's path serves as a pipeline's own failure; `:error` a
  # decision that raised, logged, after which the request goes on as if
  # no pipeline matched, as it did when the decision ran inline.
  defp decide(request, decide, place) do
    # Built only when the decision fails (`PhaseTask.label/0`).
    label = fn ->
      "[H1PoolForwarder] the pipeline decision of exchange #{inspect(Map.get(request, :id))}"
    end

    case run_decision(decide, label, place, Map.get(request, :tenant_id)) do
      {:ok, result} ->
        {:ok, result}

      {:raised, kind, reason, stacktrace} ->
        Logger.warning(
          "[H1PoolForwarder] Pipelines.Engine error: " <>
            Exception.format(kind, reason, stacktrace)
        )

        :error

      {:died, pid, reason} ->
        decision_died(pid, request, reason)

      :bound ->
        {:failed,
         PipelineHook.decision_failed(
           request,
           "timeout",
           "the pipelines did not decide the request in time"
         )}
    end
  end

  defp run_decision(decide, _label, :inline, _tenant_id), do: PhaseTask.inline(decide)
  defp run_decision(decide, label, :process, _tenant_id), do: PhaseTask.kept(decide, label)

  # Nobody has asked yet which of the tenant's hosts decide inline since its
  # pipelines changed: a task works it out, which this request does not wait
  # for, and the next ones go by the answer.
  defp run_decision(decide, label, :unknown, tenant_id) do
    decision = PhaseTask.kept(decide, label)
    PipelineHook.learn_decision_place(tenant_id)
    decision
  end

  # The task died before it answered: a step's timeout killed it, and the
  # request fails closed naming the step; any other death is logged and
  # fails the request closed as a decision that could not be made.
  defp decision_died(pid, request, reason) do
    case PipelineHook.stopped_decision(pid, request) do
      {:ok, tracked} ->
        {:failed, tracked}

      :none ->
        Logger.error(
          "[H1PoolForwarder] the pipeline decision of exchange " <>
            "#{inspect(Map.get(request, :id))} exited: #{inspect(reason, limit: 10)}; " <>
            "answering 502"
        )

        {:failed,
         PipelineHook.decision_failed(
           request,
           "crashed",
           "the pipeline decision process exited: #{inspect(reason, limit: 5)}"
         )}
    end
  end

  # A trigger's run (`Pipelines.Triggers.Run`) runs the pipelines it
  # was given, never the ones its host matches.
  defp pipeline_opts(state) do
    case Map.get(state, :forward_call) do
      %{candidates: [_ | _] = candidates} -> [candidate_pipelines: candidates]
      _other -> []
    end
  end

  defp handle_pipeline_decision(state, parsed, decision) do
    case decision do
      {:transformed, mutated_req, applied} ->
        emit_pipeline_applied_telemetry(state, parsed, :transformed, length(applied))

        # The head as the client sent it, for the recording: the engine's
        # input, built from `parsed` before the mutation is applied.
        input = build_pipeline_request(state, parsed)
        original = OriginalRequest.from_pipeline_request(input)

        parsed =
          mutated_req
          |> pipeline_request_to_h1_parsed(parsed, input)
          |> put_engine_outcome(mutated_req, applied)
          |> update_meta(fn meta ->
            %{meta | original_request: original}
            |> ExchangeMetadata.put(:target_rewritten, ForwardedTarget.moved?(input, mutated_req))
          end)

        {:transformed, parsed}

      {:unchanged, tracked, applied} ->
        # Rules may match without mutating the request — e.g. a
        # response-only transformation. Stash the meta so the recording
        # gets `pipelines_applied`/`matching_pipelines` and the response path can
        # apply `response_transformations`.
        {:unchanged, put_engine_outcome(parsed, tracked, applied)}
    end
  end

  # Rebuild `parsed` from a (possibly mutated) pipeline_request. Updates:
  #   - `parsed.headers`       — the decoded `{name, value}` list (FR-020
  #                              order: originals in wire order, new keys
  #                              appended at end)
  #   - `parsed.headers_block` — re-serialised raw bytes for upstream send
  #
  # H1 has no pseudo-headers; method/path/query live in the request line.
  # When a rule mutates them, rebuild `request_line` + `target` + `method`
  # so the upstream sees the rewrite (H2 does the equivalent via
  # `pipeline_request_to_h2_headers/2`). Only rebuilds when something actually
  # changed, keeping the line byte-faithful for header-only mutations.
  defp pipeline_request_to_h1_parsed(mutated_req, parsed, input) do
    mutated_headers_map =
      refuse_framing_header_mutations(mutated_req.headers || %{}, parsed)

    # `parse_headers/1` lowercases names, and the rule-engine map is keyed
    # lowercase too — so emitting either would downcase `User-Agent` →
    # `user-agent` at upstream. Recover the original-case name per header
    # from the raw `headers_block` (case_map), keyed by lowercase.
    case_map = request_header_case(parsed)

    # Walk original headers in wire order; keep surviving headers (with their
    # original-case name), pick up mutated values by key, skip removed.
    # `parsed.headers` names are lower case (`put_request_head/4`).
    {ordered_known, seen} =
      Enum.reduce(parsed.headers, {[], MapSet.new()}, fn {key, _orig_val}, {acc, seen} ->
        if MapSet.member?(seen, key) do
          # Duplicate key in original list: already emitted; skip.
          {acc, seen}
        else
          case Map.fetch(mutated_headers_map, key) do
            {:ok, v} ->
              name = Map.get(case_map, key, key)
              {[{name, to_string(v)} | acc], MapSet.put(seen, key)}

            :error ->
              {acc, MapSet.put(seen, key)}
          end
        end
      end)

    # Append headers added by rules (not in original list). Their names are
    # the rule author's text; the client's own were checked at the door.
    new_keys =
      mutated_headers_map
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(seen, &1))
      |> Enum.filter(&sendable_header_name?/1)

    appended = Enum.map(new_keys, fn k -> {k, to_string(Map.fetch!(mutated_headers_map, k))} end)

    new_headers = Enum.reverse(ordered_known) ++ appended

    base = put_request_head(parsed, new_headers, case_map, step_header_names(mutated_req))

    # A `rewrite_host` / `rewrite_url` rule transformation changes the upstream
    # CONNECTION target (host + port + scheme), not just the `Host` header. The
    # rule engine carries the new target on `mutated_req` (`:host` / `:port` /
    # `:scheme`); propagate it into `parsed` so `do_forward`/`acquire` dials the
    # rewritten upstream. Without this the proxy rewrites the Host header but
    # still connects to the ORIGINAL host — e.g. a `erp.local:443 →
    # localhost:8110` rule fails with `:econnrefused` against erp.local:443.
    # Only what a step changed counts: `input` is the request
    # `build_pipeline_request/2` seeded the engine with, and a header-only
    # mutation leaves the target as it was there.
    base = apply_upstream_target_rewrite(base, mutated_req, input)

    new_method = sendable_method(mutated_req.method, parsed.method)
    new_target = sendable_target(build_request_target(mutated_req, parsed.target), parsed.target)

    if new_method != parsed.method or new_target != parsed.target do
      %{
        base
        | method: new_method,
          target: new_target,
          request_line: "#{new_method} #{new_target} #{parsed.version}\r\n"
      }
      # `build_request_target/2` collapses an absolute-form target
      # (`https://host/foo`) to origin-form (`/foo`) on ANY rule match, even a
      # header-only one. `upstream_scheme_for/2` derives the upstream scheme
      # from `parsed.target`, so that collapse silently loses the client's
      # explicitly-requested `https`. Stash the original scheme so the fallback
      # survives (rewrite rules still win via `:rewritten_scheme`).
      |> Map.put(:absolute_scheme, absolute_target_scheme(parsed.target))
    else
      base
    end
  end

  # A header a transform step adds is written into the request head as `name: value`,
  # so its name has to be a field name (RFC 9110 §5.1, a token). Anything
  # else changes what the line means to the upstream: `Content-Length ` with
  # a trailing space is a framing header to a lenient parser, and a name with
  # a colon in it is a different header with a different value.
  defp sendable_header_name?(name) do
    if H1Grammar.token?(to_string(name)) do
      true
    else
      Logger.warning(
        "[H1PoolForwarder] a pipeline step added a header whose name is not a token " <>
          "(#{inspect(name)}); not sent"
      )

      false
    end
  end

  # The request line is `method SP target SP version`, so a step-rewritten
  # method or target goes onto the wire only if it cannot end its own part of
  # the line: the method a token, the target free of space and control
  # octets. A rewrite that fails this is not used and the request keeps what
  # the client sent. Rewrite steps are checked for this when they are
  # saved and again when a pipeline is prepared (`Plugins.Rewrite.init/1`,
  # which skips a step stored before the check existed); this holds the head
  # to it whatever produced it.
  defp sendable_method(nil, original), do: original

  defp sendable_method(method, original) do
    if H1Grammar.token?(method) do
      method
    else
      Logger.warning(
        "[H1PoolForwarder] a pipeline step rewrote the method to #{inspect(method)}, which is not a " <>
          "token; the client's method is kept"
      )

      original
    end
  end

  defp sendable_target(target, original) when target == original, do: original

  defp sendable_target(target, original) do
    if target_octets?(target) do
      target
    else
      # The target itself is not logged: a step may have written a
      # credential into its path or query.
      Logger.warning(
        "[H1PoolForwarder] a pipeline step rewrote the request target (#{byte_size(target)} " <>
          "bytes) to one that carries a space or a control character; the client's target is kept"
      )

      original
    end
  end

  defp target_octets?(<<c, rest::binary>>) when c > 0x20 and c != 0x7F,
    do: rest == "" or target_octets?(rest)

  defp target_octets?(_), do: false

  @framing_headers ["content-length", "transfer-encoding"]

  # Rules must not rewrite request framing headers: `parsed.body_mode` /
  # `parsed.content_length` were derived from the ORIGINAL parse and the body
  # pump streams by them, so a mutated Content-Length / Transfer-Encoding on
  # the rebuilt wire block would desync framing on the pooled upstream
  # connection (request smuggling on the next reuse). Pin both to the
  # original parse and log when a rule tried to change them.
  #
  # The rule engine keys the client's headers in lower case, and a
  # transformation writes its header under the name the rule's author typed,
  # so `Content-Length` is a different key from `content-length`. Those are
  # dropped first; what is left to check is the lower-case key.
  defp refuse_framing_header_mutations(mutated_headers_map, parsed) do
    mutated_headers_map = drop_recased_framing_headers(mutated_headers_map)

    Enum.reduce(@framing_headers, mutated_headers_map, fn key, acc ->
      original = request_header(parsed, key)

      cond do
        is_nil(original) and Map.has_key?(acc, key) ->
          Logger.warning(
            "[H1PoolForwarder] rule added framing header #{key}; ignored (framing is " <>
              "derived from the original request and cannot be changed by a pipeline)"
          )

          Map.delete(acc, key)

        is_nil(original) ->
          acc

        true ->
          case Map.fetch(acc, key) do
            {:ok, v} ->
              if to_string(v) == original do
                acc
              else
                Logger.warning(
                  "[H1PoolForwarder] rule mutated framing header #{key}; restored original " <>
                    "value (framing cannot be changed by a pipeline)"
                )

                Map.put(acc, key, original)
              end

            :error ->
              Logger.warning(
                "[H1PoolForwarder] rule removed framing header #{key}; restored original " <>
                  "value (framing cannot be changed by a pipeline)"
              )

              Map.put(acc, key, original)
          end
      end
    end)
  end

  defp drop_recased_framing_headers(headers) do
    Enum.reduce(Map.keys(headers), headers, fn key, acc ->
      name = to_string(key)
      lower = HeaderUtils.lower_among(name, @framing_headers)

      if lower && name != lower do
        Logger.warning(
          "[H1PoolForwarder] rule wrote framing header #{name}; ignored (framing is " <>
            "derived from the original request and cannot be changed by a pipeline)"
        )

        Map.delete(acc, key)
      else
        acc
      end
    end)
  end

  # Copy a rule-rewritten upstream target (`:host` / `:port` / `:scheme`) from
  # the mutated rule request into `parsed`. `mutated_req.host` may embed the
  # port (`"localhost:8110"`), so split it and keep `parsed.host` bare. The
  # rewritten scheme is stashed under `:rewritten_scheme` for
  # `upstream_scheme_for/2` to honor (it otherwise can't tell that a localhost
  # rewrite should downgrade an inbound-TLS request to plaintext upstream).
  #
  # The scheme counts as rewritten only when a step changed it, or moved the
  # host or port (a `rewrite_url`/`rewrite_host` target is dialed with the
  # scheme it carries), compared with `input`, the request the engine was
  # seeded with. On the reverse path that seed is the CLIENT-FACING scheme
  # (`pipeline_request_scheme/2`), not the dial scheme: stashing it for a
  # header-only mutation made a TLS listener dial a plain `http` site's
  # upstream with TLS.
  defp apply_upstream_target_rewrite(base, mutated_req, input) do
    {host, port} =
      case HttpUtils.parse_host_port(to_string(Map.get(mutated_req, :host) || base.host)) do
        {nil, _} -> {base.host, base.port}
        {h, nil} -> {h, Map.get(mutated_req, :port) || base.port}
        {h, p} -> {h, p}
      end

    scheme = rewritten_scheme(Map.get(mutated_req, :scheme))

    rewritten? =
      host != input.host or port != input.port or scheme != rewritten_scheme(input.scheme)

    base
    |> Map.put(:host, host)
    |> Map.put(:port, port)
    |> maybe_put_rewritten_scheme(if(rewritten?, do: scheme))
  end

  defp rewritten_scheme("https"), do: :https
  defp rewritten_scheme("http"), do: :http
  defp rewritten_scheme(s) when s in [:https, :http], do: s
  defp rewritten_scheme(_), do: nil

  defp maybe_put_rewritten_scheme(parsed, nil), do: parsed
  defp maybe_put_rewritten_scheme(parsed, scheme), do: Map.put(parsed, :rewritten_scheme, scheme)

  # The request head's spelling map, `lowercased_name => name_as_sent`
  # (first occurrence wins), so a rebuilt head names each surviving header
  # as the client wrote it. The parse built it (`parse_request_head/2`,
  # `Http1Head.parse_header_lines_with_case/1`) and `put_request_head/4`
  # keeps it in step with the block it rebuilds. The other writers of
  # `headers_block` change values or drop lines (the proxy-control scrub,
  # an `Expect` the proxy answered), never a name's spelling; the map is
  # cut to the names `parsed.headers` still holds, so a header the proxy
  # dropped and a step later writes goes out as the step spelled it. A
  # `parsed` built elsewhere (a test, the WebSocket handshake) has none,
  # and its map is read off the block.
  defp request_header_case(parsed) do
    case parsed do
      %{request_header_case: %{} = case_map} ->
        Map.take(case_map, Enum.map(parsed.headers, &elem(&1, 0)))

      _ ->
        original_header_case_map(parsed.headers_block)
    end
  end

  defp original_header_case_map(headers_block) do
    headers_block
    |> :binary.split(HeaderUtils.crlf(), [:global, :trim_all])
    |> Enum.reduce(%{}, fn line, acc ->
      case :binary.split(line, HeaderUtils.colon()) do
        [k, _] ->
          name = HeaderUtils.trim(k)
          Map.put_new(acc, HeaderUtils.entering_name(name), name)

        _ ->
          acc
      end
    end)
  end

  # Origin-form request target from a (mutated) rule request: path +
  # optional `?query_string`. Mirrors `pipeline_request_to_h2_headers/2`'s
  # `:path` reconstruction. Falls back to the original target if the
  # mutated request carries no path.
  defp absolute_target_scheme("https://" <> _), do: :https
  defp absolute_target_scheme("http://" <> _), do: :http
  defp absolute_target_scheme(_), do: nil

  # The client-facing scheme: what the CLIENT asked for, which is not always
  # the transport it asked over. Origin-form targets carry no scheme, so
  # there the inbound transport is the only evidence and remains the answer.
  # The reverse door serves sites over the listener the client reached: what
  # rules match on and what is recorded is that scheme. An absolute-form
  # target names a scheme of its own, chosen by the client, and taking it
  # (the forward door's rule) let `GET https://site/x` over the plaintext
  # listener skip every rule written for plaintext requests and be recorded
  # as https.
  defp pin_reverse_scheme(parsed, %{reverse: reverse, inbound_transport: transport})
       when not is_nil(reverse) do
    Map.put(parsed, :original_scheme, if(transport == :tls, do: "https", else: "http"))
  end

  defp pin_reverse_scheme(parsed, _state), do: parsed

  defp original_scheme(target, inbound_transport) do
    case absolute_target_scheme(target) do
      nil -> if inbound_transport == :tls, do: "https", else: "http"
      scheme -> to_string(scheme)
    end
  end

  defp build_request_target(req, original_target) do
    case Map.get(req, :path) do
      nil ->
        original_target

      path ->
        case Map.get(req, :query_string) do
          nil -> path
          "" -> path
          q -> path <> "?" <> q
        end
    end
  end

  # Re-serialise a `[{name, value}]` list to an HTTP/1.1 header block
  # (each line is `Name: value\r\n`, block ends with `\r\n`).
  #
  # `reject_forbidden_octets/1`: these lists carry pipeline-changed (and for the
  # mock/spy builders, operator-configured) values interpolated straight into
  # wire bytes — a CR/LF-bearing value would be a header-injection /
  # response-splitting primitive on the shared keep-alive connection. Mirrors
  # `HeaderTranslator.forbidden_octet?/1`'s guard on the HPACK side. Verbatim
  # client headers never pass through here, so there is no fidelity cost.
  defp rebuild_headers_block(headers) do
    Enum.map_join(reject_forbidden_octets(headers), "", fn {k, v} -> "#{k}: #{v}\r\n" end) <>
      "\r\n"
  end

  # Puts a new request head on `parsed`. `parsed.headers` keeps every name in
  # lower case, as `Http1Head.parse_headers/1` made them, so the readers
  # downstream match a name without folding it (`request_header/2`).
  # `headers_block`, the head the upstream gets, names a header the client
  # sent as the client wrote it, taken from the current block (never
  # manipulate header case), and one a step added as the step wrote it.
  # `headers` may name a header in either case. `case_map` is the current
  # block's (`request_header_case/1`), when the caller has it.
  #
  # The early scrub ran before any step, so the depth and draft headers are
  # dropped again here: every changed head passes through, and neither ever
  # reaches an upstream.
  defp put_request_head(parsed, headers, case_map \\ nil, known \\ %{}) do
    case_map = case_map || request_header_case(parsed)

    {lower, wire} =
      headers
      |> drop_own_headers()
      |> Enum.map(fn {name, value} ->
        name = to_string(name)
        key = request_header_key(name, case_map, known)
        {{key, value}, {Map.get(case_map, key, name), value}}
      end)
      |> Enum.unzip()

    # The rebuilt block's own map: what `original_header_case_map/1` would
    # read off it, taken from the names already in hand.
    new_case_map =
      Enum.reduce(Enum.zip(lower, wire), %{}, fn {{key, _}, {name, _}}, acc ->
        Map.put_new(acc, key, name)
      end)

    parsed
    |> Map.merge(%{headers: lower, headers_block: rebuild_headers_block(wire)})
    |> Map.put(:request_header_case, new_case_map)
  end

  # A request header name's lower-case form. A key of the spelling map is
  # a lower-case name: one of `parsed.headers` is found as it is. A name a
  # step wrote has the lower-case form its location worked out when the
  # step was prepared, in `known` (`step_header_names/1`); only a name from
  # neither is lower-cased here.
  defp request_header_key(name, case_map, known \\ %{}) do
    name = to_string(name)

    cond do
      is_map_key(case_map, name) -> name
      is_map_key(known, name) -> Map.fetch!(known, name)
      true -> HeaderUtils.entering_name(name)
    end
  end

  # The steps' spelled header names, each with its lower-case form: the
  # index the runner kept while they ran, handed over in the request's
  # state (`Pipelines.Runner`'s `with_state/2`), turned round to be looked
  # up by the name as spelled.
  defp step_header_names(%{pipeline_state: %{header_names: %{} = names}}),
    do: Map.new(names, fn {lower, name} -> {name, lower} end)

  defp step_header_names(_request), do: %{}

  defp drop_own_headers(headers) do
    own = [ForwardCall.depth_header(), DraftCall.header()]

    Enum.reject(headers, fn {name, _value} ->
      name = to_string(name)
      dropped? = HeaderUtils.lower_in?(name, own)

      if dropped? do
        Logger.warning(
          "[H1PoolForwarder] a step set #{name}; ignored (the header is the " <>
            "proxy's own and never reaches an upstream)"
        )
      end

      dropped?
    end)
  end

  # A request header's value by its lower-case name; `parsed.headers` names
  # are lower case (`put_request_head/4`).
  defp request_header(%{headers: headers}, name) do
    case List.keyfind(headers, name, 0) do
      {_name, value} -> value
      nil -> nil
    end
  end

  defp reject_forbidden_octets(headers) do
    Enum.reject(headers, fn {k, v} ->
      if HeaderTranslator.forbidden_octet?(to_string(k)) or
           HeaderTranslator.forbidden_octet?(to_string(v)) do
        Logger.warning(
          "[H1PoolForwarder] dropped header with CR/LF/NUL octet before wire serialization"
        )

        true
      else
        false
      end
    end)
  end

  # The engine's outcome on the exchange's metadata
  # (`ExchangeMetadata.from_engine/3`), so `do_emit_recording` records it
  # (`pipelines_applied`, the applied pipelines) and the later phases run
  # the applied pipelines' steps. As `H2HolderCodec.pipeline_outcome/4`.
  defp put_engine_outcome(parsed, tracked, applied),
    do: update_meta(parsed, &ExchangeMetadata.from_engine(&1, tracked, applied))

  # The exchange's metadata (`ExchangeMetadata`), minted with the head
  # (`read_request_head/1`); an empty one for a parse that never got there.
  defp meta_of(parsed), do: Map.get(parsed, :metadata) || %ExchangeMetadata{}

  defp update_meta(parsed, fun), do: Map.put(parsed, :metadata, fun.(meta_of(parsed)))

  # The metadata the recording takes: a body held for the pipelines that
  # went to a file (`held_bodies`, released after the emit) says so.
  defp recording_meta(parsed) do
    case Map.get(parsed, :held_bodies, []) do
      [] -> meta_of(parsed)
      _files -> ExchangeMetadata.add(meta_of(parsed), :body, :spooled)
    end
  end

  # A mock that answered or a spy selected for the request, when it names a
  # test: the monitor's badge says which without loading the test.
  defp put_test_kind(parsed, _kind, nil), do: parsed

  defp put_test_kind(parsed, kind, _test_id),
    do: update_meta(parsed, &ExchangeMetadata.put_test_kind(&1, kind))

  defp spy_test_id(%{test_id: id}), do: id
  defp spy_test_id(_spy_info), do: nil

  # The exchange the later phases share, or an empty one when no step uses
  # it; `put_exchange/2` keeps it only where one is held.
  defp exchange_of(parsed), do: ExchangeMetadata.exchange(meta_of(parsed))

  # The parts its steps wrote secrets into go on the metadata either way.
  defp put_exchange(parsed, exchange),
    do: update_meta(parsed, &ExchangeMetadata.update_exchange(&1, exchange))

  # T102 (response side): apply add/set/remove/modify response-header
  # transformations from applied rules to the upstream response head.
  # Delegates to `ResponsePipelineTransforms.apply/2` — the shared
  # duplicate-preserving, casing-preserving implementation (also used by
  # the bridge translator) — so a rule touching one header no longer
  # collapses repeated headers (`Set-Cookie`) to last-wins or lowercases
  # every name in the rebuilt head. Raw bytes in / raw bytes out: when no
  # applied rule carries a response transformation (or the transforms are
  # a no-op) `raw_resp_head` passes through verbatim; otherwise the head
  # is rebuilt from the upstream's ORIGINAL status-line bytes plus the
  # transformed list (order kept; the names the upstream sent keep its
  # casing, `restore_response_header_case/2`).
  #
  # Returns `{parsed, resp_headers, raw_resp_head}`: the head possibly
  # rewritten, and `parsed` carrying the steps' response outcomes for the
  # pipeline executions (`Pipelines.StepOutcomes`).
  defp maybe_apply_response_transformations(parsed, status, resp_headers, raw_resp_head) do
    case response_head_phase(parsed, status, resp_headers) do
      {:ok, {new_headers, outcomes, exchange}} ->
        parsed = parsed |> record_step_outcomes(:response, outcomes) |> put_exchange(exchange)
        apply_response_head(parsed, status, resp_headers, raw_resp_head, new_headers)

      {:stopped, exchange} ->
        {put_exchange(parsed, exchange), status, resp_headers, raw_resp_head}
    end
  end

  # The response head's steps, when a matched pipeline has any, in this
  # process if they all may run here and in the phase process otherwise
  # (`PhaseTask.phase/4`); none is a call that returns at once.
  defp response_head_phase(parsed, status, resp_headers) do
    applied = meta_of(parsed).pipelines
    exchange = exchange_of(parsed)

    run = fn ->
      # `resp_headers`: the parser's list, lower case already; an HTTP/1.1
      # head sends a header a step added as the step spelled it.
      ResponsePipelineTransforms.apply_recorded(resp_headers, applied, exchange, status,
        lower_names: true,
        step_spelling: true
      )
    end

    if applied == [],
      do: {:ok, run.()},
      else:
        PhaseTask.phase(
          exchange,
          phase_label("the response steps", parsed),
          run,
          PipelineHook.phase_inline?(applied, :response, nil, exchange)
        )
  end

  # A phase's name for its log lines, as a function: the text is built
  # (the exchange id inspected) only when the phase fails
  # (`PhaseTask.label/0`), not for every exchange.
  defp phase_label(what, parsed) do
    fn ->
      "[H1PoolForwarder] #{what} of exchange #{inspect(Map.get(parsed, :exchange_record_id))}"
    end
  end

  defp apply_response_head(parsed, status, resp_headers, raw_resp_head, new_headers) do
    exchange = exchange_of(parsed)

    new_status =
      written_status(parsed, status, ResponsePipelineTransforms.status(exchange, status))

    if new_headers == resp_headers and new_status == status do
      {parsed, status, resp_headers, raw_resp_head}
    else
      parsed =
        if new_status == status,
          do: put_original_response(parsed, resp_headers, new_headers),
          else: put_original_status(parsed, resp_headers, status)

      head =
        rebuild_resp_head(raw_resp_head, restore_response_header_case(parsed, new_headers))

      head = if new_status == status, do: head, else: replace_status_line(head, new_status)
      {parsed, new_status, new_headers, head}
    end
  end

  # The status a step wrote, when the body the upstream announced can
  # still follow it: a write that would make a response with a body one
  # without (a 1xx, 204 or 304), or the reverse, keeps the upstream's.
  defp written_status(_parsed, status, status), do: status

  defp written_status(parsed, status, written) do
    if bodiless_status?(written) == bodiless_status?(status) do
      written
    else
      Logger.warning(
        "[H1PoolForwarder] a pipeline step set status #{written} on a #{status} response " <>
          "(#{parsed.method} #{parsed.host}); kept #{status}: the body framing cannot change"
      )

      status
    end
  end

  defp bodiless_status?(status), do: status in 100..199 or status in [204, 304]

  defp replace_status_line(head, status) do
    [_status_line, rest] = :binary.split(head, HeaderUtils.crlf())
    "HTTP/1.1 #{status} #{http_status_reason(status)}\r\n" <> rest
  end

  # A step changed the status: the upstream's head is kept whole.
  defp put_original_status(parsed, headers, status) do
    update_meta(parsed, fn meta ->
      original =
        OriginalResponse.replaced(
          upstream_headers_of(meta) || restore_response_header_case(parsed, headers),
          status
        )

      %{meta | original_response: original}
    end)
  end

  # A body step's content type: the headers before it are the original
  # unless a response step already kept the upstream's.
  defp keep_original_response(parsed, before_headers, after_headers) do
    case meta_of(parsed) do
      %{original_response: %{}} -> parsed
      _none -> put_original_response(parsed, before_headers, after_headers)
    end
  end

  # The upstream's headers, kept for the recording when a response step
  # changed them (`Proxy.OriginalResponse`), with the names in the
  # upstream's casing like the recorded ones.
  defp put_original_response(parsed, before_headers, after_headers) do
    case OriginalResponse.changed(
           restore_response_header_case(parsed, before_headers),
           restore_response_header_case(parsed, after_headers)
         ) do
      %{} = original -> update_meta(parsed, &%{&1 | original_response: original})
      _ -> parsed
    end
  end

  # The applied pipelines carry the executions the recorder writes.
  defp record_step_outcomes(parsed, _phase, outcomes) when outcomes == %{}, do: parsed

  defp record_step_outcomes(parsed, phase, outcomes) do
    update_meta(parsed, fn meta ->
      ExchangeMetadata.update_pipelines(meta, &PipelineHook.record_outcomes(&1, phase, outcomes))
    end)
  end

  # The recorded response head's names with their lower-case forms: the
  # upstream's from the parse (`response_header_case`), and the ones the
  # response steps wrote, from the index the runner kept while they ran
  # (`Pipelines.Runner`'s `response_header_names` on the exchange), so the
  # recorder lower-cases neither.
  defp response_names(parsed) do
    case exchange_of(parsed) do
      %{response_header_names: %{} = written} when written != %{} ->
        Map.merge(written, parsed.response_header_case)

      _none ->
        parsed.response_header_case
    end
  end

  # Names the upstream sent get its casing back; names it did not send (a
  # step's new header, the spy's `alternera-test-*` lines) keep their own.
  # `recv_phase/4` sets the map for every response, and the H1→H2 bridge an
  # empty one (`emit_bridge_recording/4`); a head built without it is a bug,
  # so the access is assertive.
  defp restore_response_header_case(parsed, headers) do
    case parsed.response_header_case do
      case_map when case_map == %{} ->
        headers

      case_map ->
        # A name of the parsed list is lower case already and is found as it
        # is. Any other is one a step added, spelled as the step wrote it:
        # a name the upstream sent stays the list's lower-case one through
        # the steps (`Plugin.Location.write/3` writes to the key a header
        # already has, `ResponsePipelineTransforms` keeps it), so a name
        # not found is not the upstream's and is sent as it stands.
        Enum.map(headers, fn {k, v} ->
          name = to_string(k)

          case case_map do
            %{^name => original} -> {original, v}
            _other -> {name, v}
          end
        end)
    end
  end

  # Re-serialise a transformed response head, keeping the upstream's
  # original status-line bytes (including its reason phrase) intact.
  #
  # W8.18: header values come from operator-authored rule transformations
  # (possibly with variable substitution) and are spliced into raw wire
  # bytes — strip CR/LF at this choke point so a value can't terminate its
  # header line early and inject headers/body (response splitting). Same
  # guard `SpyInjection.build_header_lines/4` applies to spy values.
  defp rebuild_resp_head(raw_resp_head, headers) do
    [status_line | _] = :binary.split(raw_resp_head, HeaderUtils.crlf())

    block =
      Enum.map_join(headers, "", fn {k, v} ->
        clean_v = v |> to_string() |> String.replace(["\r", "\n"], " ")
        "#{k}: #{clean_v}\r\n"
      end)

    status_line <> "\r\n" <> block <> "\r\n"
  end

  ## ── T103: body-inspection + spy assertions ────────────────────────────
  #
  # Mirrors `H2HolderCodec`'s Phase B body-matcher dispatch (T011) and spy
  # assertion evaluation (T096/T097) for the H1 pool path.
  #
  # Three moving parts:
  #   1. `body_match_cap/1` — `Settings.get_body_match_max_bytes/1`, the cap
  #      for a body read before matching (`BodyMatch`).
  #   2. `inspection_buf_cap/1` — `Settings.get_body_inspect_max_bytes/1`
  #      with `BodyStorage.inline_threshold/0` fallback when tenant_id nil,
  #      the cap for a body read because the matched test asserts on it.
  #   3. `evaluate_spy_assertions/4` — calls
  #      `TestExecutor.evaluate_assertions_post_response/5`, threads
  #      `environment_id` from spy_info. Verbatim from H2HolderCodec.

  # Cap for a body read to MATCH a test: the tenant's `body_match_max_bytes`.
  defp body_match_cap(%{tenant_id: tenant_id}), do: TestHook.cap_bytes(tenant_id)

  # Cap for the inspection buffer. Mirrors `H2HolderCodec.spy_buffer_cap/1`.
  defp inspection_buf_cap(%{tenant_id: nil}), do: BodyStorage.inline_threshold()

  defp inspection_buf_cap(%{tenant_id: tenant_id}) do
    case Alternera.Settings.get_body_inspect_max_bytes(tenant_id) do
      n when is_integer(n) and n > 0 -> n
      _ -> BodyStorage.inline_threshold()
    end
  end

  # Extract the request's Content-Encoding for the InspectionBuffer
  # decompressor. Mirrors `H2HolderCodec.defer_phase_b/3` which reads
  # the H2 `content-encoding` pseudo-header value.
  defp inspection_content_encoding(%{headers: _} = parsed) do
    case request_header(parsed, "content-encoding") do
      nil -> :identity
      v -> encoding_atom(v)
    end
  end

  defp inspection_content_encoding(_parsed), do: :identity

  # Map a Content-Encoding header value to a supported encoding atom.
  # NEVER use String.to_atom/1 on a client-controlled header value — the
  # atom table is global and uncollected, so cycling unique values would
  # exhaust it (DoS). An unknown OR multi ("gzip, br") encoding maps to the
  # fixed `:unsupported` sentinel so `InspectionBuffer.allocate/3` transitions
  # to :encoding_unsupported and SKIPS body matchers — mapping it to :identity
  # would instead evaluate matchers against the still-compressed bytes. The
  # wire body is forwarded verbatim regardless; this only affects inspection.
  defp encoding_atom(value) do
    case HeaderUtils.lower_value(value) do
      "gzip" -> :gzip
      "x-gzip" -> :gzip
      "deflate" -> :deflate
      "br" -> :br
      "zstd" -> :zstd
      _ -> :unsupported
    end
  end

  # T103: Inject spy result headers into a raw HTTP/1.1 response head
  # (status-line + headers block ending with `\r\n\r\n`). Mirrors
  # `H2HolderCodec.inject_spy_result_headers/4` but operates on the
  # raw byte buffer returned by `H1Connection.recv_response_head/2`.
  #
  # Strategy: locate the double-CRLF terminator and splice the spy
  # header lines immediately before it. The parser has already validated
  # the format, so this is always safe on the `:ok` recv_response_head path.
  #
  # Returns `{updated_acc, raw_resp_head_with_spy_headers}`.
  defp maybe_inject_spy_headers(state, parsed, acc, resp_headers, raw_resp_head, status) do
    case Map.get(parsed, :spy_info) do
      %{} = spy_info when map_size(spy_info) > 0 ->
        # response_time_us: approximate using zero for now — we don't
        # have a per-request started_mono on the H1 pool path (the
        # recording accumulator carries it, but we don't expose it here).
        response_time_us = 0

        # Prepend the `:status` pseudo so `SpyInjection.evaluate/4` can read
        # the status code (recv_response_head returns it separately from the
        # header list). Without this, `status_code` assertions see 0 and fail
        # — the H2 path passes the decoded list which already carries :status.
        {spy_status, assertion_results} =
          SpyInjection.evaluate(
            spy_info,
            status_pseudo(status) ++ resp_headers,
            response_time_us,
            <<>>
          )

        acc = stash_spy_result(acc, spy_info, spy_status, assertion_results)

        raw_with_spy =
          SpyInjection.finalize_raw_head(
            raw_resp_head,
            spy_info,
            spy_status,
            assertion_results,
            request_test_seq(parsed)
          )

        _ = emit_spy_eval_telemetry(state, parsed)
        # The acc only gains the stashed `spy_result` — spy headers are
        # injected into the wire bytes only; the recording captures the
        # real upstream response headers without the synthetic proxy-meta
        # additions. Mirrors H2HolderCodec's `capture_response_headers_in_rec`
        # + `inject_spy_result_headers` split.
        {acc, raw_with_spy}

      _ ->
        {acc, raw_resp_head}
    end
  end

  # A reverse site's `Server-Timing` (`Proxy.ReverseHeaders`), nil when the
  # exchange does not send it. Taken as the head goes to the client: `total`
  # runs from the request's arrival, `upstream` from the request head's
  # send (`send_request_head/6`) to the upstream's response head.
  defp reverse_server_timing(state, parsed, acc) do
    if ReverseHeaders.server_timing?(state.reverse, meta_of(parsed).directives) do
      now = System.monotonic_time(:microsecond)

      upstream_us =
        case Map.get(parsed, :upstream_sent_mono) do
          sent when is_integer(sent) -> (acc.first_byte_mono || now) - sent
          _ -> nil
        end

      ReverseHeaders.server_timing(%{
        total_us: acc.started_mono && now - acc.started_mono,
        pipeline_us: meta_of(parsed).pipeline_evaluation_time_us,
        upstream_us: upstream_us
      })
    end
  end

  defp bridge_server_timing(state, parsed) do
    if ReverseHeaders.server_timing?(state.reverse, meta_of(parsed).directives) do
      %{
        started_mono: Map.get(parsed, :arrived_mono),
        pipeline_us: meta_of(parsed).pipeline_evaluation_time_us
      }
    end
  end

  # The proxy's own `Server-Timing` field line, spliced in before the head's
  # blank line like the spy headers: wire bytes only, after any line the
  # upstream sent.
  defp put_server_timing_line(raw_head, nil), do: raw_head

  defp put_server_timing_line(raw_head, value) do
    size = byte_size(raw_head)

    if size >= 4 and binary_part(raw_head, size - 4, 4) == "\r\n\r\n",
      do: binary_part(raw_head, 0, size - 2) <> "Server-Timing: " <> value <> "\r\n\r\n",
      else: raw_head
  end

  # The request's ALTERNERA-TEST-SEQ value, if present (case-insensitive).
  defp request_test_seq(parsed), do: request_header(parsed, "alternera-test-seq")

  # Overflow telemetry. Uses `parsed.target` as the stream identifier (H1
  # has no numeric stream id; target/path gives the same diagnostic context).
  defp emit_spy_body_truncated(state, parsed, buffered_size) do
    SpyInjection.emit_body_truncated(
      state.tenant_id,
      parsed.target,
      buffered_size,
      SpyInjection.body_cap(state.tenant_id)
    )
  end

  defp emit_spy_eval_telemetry(state, _parsed) do
    :telemetry.execute(
      [:alternera, :streaming, :h1_pool_forwarder, :spy, :evaluated],
      %{system_time: System.system_time()},
      %{tenant_id: state.tenant_id}
    )
  end

  # Stash the spy assertion result for this request on the recording
  # accumulator so `do_emit_recording` threads `spy_test_info` into the
  # recording (T098 → `test_executions`). Carried on the acc (the
  # cdb3bc34 fold pattern) instead of a process-dict side channel — each
  # exchange starts a fresh acc, so stale results can't leak across
  # requests or retries. Returns the updated acc.
  #
  # Public (`@doc false`) so the unit tests can pin the stash → emit
  # round-trip shape without standing up a full exchange.
  @doc false
  def stash_spy_result(acc, spy_info, status, results) do
    duration = if is_map(results), do: Map.get(results, :evaluation_duration_us, 0), else: 0

    %{
      acc
      | spy_result: %{
          spy_info: spy_info,
          status: status,
          assertion_results: results,
          evaluation_duration_us: duration
        }
    }
  end

  # Build the `spy_test_info` map the recorder expects (T098), from the
  # spy result carried on the acc. Mirrors `H2HolderCodec.build_spy_test_info/1`.
  @doc false
  def build_spy_test_info(%{spy_result: %{} = stashed}), do: spy_test_info_from_result(stashed)
  def build_spy_test_info(_acc), do: nil

  # Shared shape-builder used by both the Process-dict-stashed H1→H1 path
  # and the bridge path where the translator carries the result back in the
  # `:exchange_done` summary (T103 bridge spy).
  defp spy_test_info_from_result(
         %{spy_info: spy_info, status: status, assertion_results: results} = stashed
       ) do
    %{
      test_id: Map.get(spy_info, :test_id),
      assertion_status: status,
      assertion_results: results,
      evaluation_duration: Map.get(stashed, :evaluation_duration_us, 0),
      request_snapshot: Map.get(spy_info, :request_snapshot),
      response_snapshot: %{},
      # Match context stamped by TestExecutor — the recorder writes these onto
      # the execution row; dropping them here would silently lose the mode.
      evaluation_mode: Map.get(spy_info, :evaluation_mode),
      compiled_tests_version: Map.get(spy_info, :compiled_tests_version),
      matching_duration_us: Map.get(spy_info, :matching_duration_us)
    }
  end

  defp spy_test_info_from_result(_), do: nil

  defp emit_pipeline_applied_telemetry(state, parsed, outcome, pipeline_count) do
    :telemetry.execute(
      [:alternera, :streaming, :h1_pool_forwarder, :pipeline_applied],
      %{system_time: System.system_time(), pipeline_count: pipeline_count},
      %{
        tenant_id: state.tenant_id,
        host: parsed.host,
        port: parsed.port,
        method: parsed.method,
        outcome: outcome
      }
    )
  end

  # Flatten Response.headers (`%{name => binary() | [binary()]}`) into
  # a list of `{name, value}` pairs, each name as its author wrote it (a
  # mock's response, a Respond step's headers): HTTP/1.1 sends names as
  # given, and the proxy never changes their case. Multi-valued headers
  # (Plug-style list) are emitted as one wire line per value, matching
  # RFC 7230 §3.2.2 "duplicate header field" behaviour.
  defp mock_resp_headers_list(headers) when is_map(headers) do
    Enum.flat_map(headers, fn
      {k, vs} when is_list(vs) ->
        Enum.map(vs, fn v -> {to_string(k), to_string(v)} end)

      {k, v} ->
        [{to_string(k), to_string(v)}]
    end)
  end

  defp mock_resp_headers_list(headers) when is_list(headers) do
    Enum.flat_map(headers, fn
      {k, vs} when is_list(vs) ->
        Enum.map(vs, fn v -> {to_string(k), to_string(v)} end)

      {k, v} ->
        [{to_string(k), to_string(v)}]
    end)
  end

  defp mock_resp_headers_list(_), do: []

  # Mock response bodies over the inline threshold are stored on disk and
  # surface from `TestExecutor.create_response/1` as `{:stream_file, path,
  # size}`. The H1 pool mock-serve path frames a single response, so
  # materialize the file into memory here. (BFF streamed it chunk-by-chunk;
  # for the mock path the bodies are bounded test fixtures, so a one-shot
  # read is acceptable and keeps the framing simple.)
  defp resolve_mock_body(nil), do: <<>>
  defp resolve_mock_body(bin) when is_binary(bin), do: bin

  defp resolve_mock_body({:stream_file, path, _size}) do
    case File.read(path) do
      {:ok, bin} ->
        bin

      {:error, reason} ->
        Logger.warning(
          "[H1PoolForwarder] mock body file read failed #{inspect(path)}: #{inspect(reason)}"
        )

        <<>>
    end
  end

  defp resolve_mock_body(other), do: to_string(other)

  # A HEAD answer carries the `Content-Length` its GET would (RFC 9110
  # §9.3.2), and no body: a response cache's hit of a GET's entry, or a
  # Respond's answer. A status that has no body by the protocol keeps its
  # empty framing.
  defp answer_bytes(
         %{method: "HEAD"} = parsed,
         status,
         headers,
         served_body,
         _wire,
         keep_alive?,
         _trailers
       )
       when status not in 100..199 and status not in [204, 304] do
    conn = if keep_alive?, do: "keep-alive", else: "close"
    length = Integer.to_string(body_bytes(served_body))
    sent = [{"Connection", conn}, {"Content-Length", length} | client_fields(parsed)]
    {answer_head(status, headers, sent), sent}
  end

  defp answer_bytes(parsed, status, headers, _served_body, wire_body, keep_alive?, [])
       when is_binary(wire_body),
       do:
         {build_mock_response_bytes(parsed, status, headers, wire_body, keep_alive?),
          mock_sent_headers(parsed, status, wire_body, keep_alive?)}

  # A body in a file (a response cache's hit, spec 062 S4), or one with
  # trailers: the head, then the body read as it is sent
  # (`{:stream, head, pieces}`, `send_answer/4`). Framed by its length,
  # or chunked when there are trailers to send after it; an HTTP/1.0
  # client, which cannot take chunked, gets the length and no trailers.
  defp answer_bytes(parsed, status, headers, _served_body, wire_body, keep_alive?, trailers) do
    body = Body.wrap(wire_body)

    {framing, frame, last} =
      if trailers != [] and not http10_client?(parsed),
        do:
          {{"Transfer-Encoding", "chunked"}, &chunk_frame/1,
           ["0\r\n", trailer_block(trailers), "\r\n"]},
        else: {{"Content-Length", Integer.to_string(Body.size(body))}, & &1, []}

    sent = [
      {"Connection", if(keep_alive?, do: "keep-alive", else: "close")},
      framing | client_fields(parsed)
    ]

    {{:stream, answer_head(status, headers, sent), {Body.stream(body), frame, last}}, sent}
  end

  # The head of an answer the proxy writes itself (a mock, a pipeline's
  # answer, a cache hit, the no-upstream 404). `sent` is what it writes
  # beside the answer's own headers: the `Connection` decided for the
  # client's socket, the framing, then a reverse site's RateLimit fields
  # (`client_fields/1`), which replace any of the same names the answer
  # carries, as they replace an upstream's (`add_answer_fields/3`).
  defp answer_head(status, headers, [{"Connection", conn} | rest]) do
    {framing, fields} =
      case rest do
        [{name, value} | fields] when name in ["Content-Length", "Transfer-Encoding"] ->
          {"#{name}: #{value}\r\n", fields}

        # A 1xx, 204 or 304 (`mock_sent_headers/4`).
        fields ->
          {"", fields}
      end

    own = ["content-length", "transfer-encoding", "connection"] ++ DraftCall.replaced(fields)

    header_block =
      headers
      |> mock_resp_headers_list()
      |> Enum.reject(fn {k, _} -> HeaderUtils.lower_in?(k, own) end)
      |> Kernel.++(fields)
      |> reject_forbidden_octets()
      |> Enum.map_join("", fn {k, v} -> "#{k}: #{v}\r\n" end)

    "HTTP/1.1 #{status} #{http_status_reason(status)}\r\nConnection: #{conn}\r\n" <>
      header_block <> framing <> "\r\n"
  end

  defp trailer_block(trailers) do
    trailers
    |> reject_forbidden_octets()
    |> Enum.map(fn {k, v} -> [to_string(k), ": ", to_string(v), "\r\n"] end)
  end

  # Sends the answer and records `own_body`, the answer's own body: when
  # it is what goes out, as it goes out; else the bytes are sent unrecorded
  # and the own body is recorded, a body in a file as it is read. Never
  # both: the recording's decompressor is a zlib stream, which one body
  # must start and finish alone.
  # The own body is decoded by its own head's coding, and the size
  # reported is what went out.
  defp send_answer(state, payload, acc, wire_body, {_own_headers, own_body})
       when own_body === wire_body,
       do: send_answer(state, payload, acc, wire_body)

  defp send_answer(state, payload, acc, wire_body, {own_headers, own_body}) do
    case send_unrecorded(state, payload) do
      :ok ->
        acc =
          acc
          |> Recording.decode_response_as(mock_resp_headers_list(own_headers))
          |> capture_own_body(own_body)
          |> Recording.put_response_wire_size(body_bytes(wire_body))

        {:ok, acc}

      error ->
        {error, acc}
    end
  end

  defp send_unrecorded(state, {:stream, head, {pieces, frame, last}}) do
    with :ok <- send_inbound(state, head),
         :ok <- Enum.reduce_while(pieces, :ok, &send_piece(state, frame, &1, &2)) do
      if last != [], do: send_inbound(state, last), else: :ok
    end
  rescue
    # A body file that cannot be read (`Body.stream/2` raises): the head is
    # out, so the response can only be cut off; the connection closes.
    error in File.Error ->
      Logger.error(
        "[H1PoolForwarder] an answer's body could not be read: #{Exception.message(error)}"
      )

      {:error, {:body_unreadable, error.reason}}
  end

  defp send_unrecorded(state, bytes), do: send_inbound(state, bytes)

  defp send_piece(state, frame, piece, :ok) do
    case send_inbound(state, frame.(piece)) do
      :ok -> {:cont, :ok}
      error -> {:halt, error}
    end
  end

  defp capture_own_body(acc, {:file, _path, _size} = body) do
    body |> Body.stream() |> Enum.reduce(acc, &Recording.capture_response_data(&2, &1))
  rescue
    error in File.Error ->
      Logger.error(
        "[H1PoolForwarder] an answer's own body could not be read for the recording: " <>
          Exception.message(error)
      )

      acc
  end

  defp capture_own_body(acc, {:inline, bytes}), do: Recording.capture_response_data(acc, bytes)

  defp capture_own_body(acc, bytes) when is_binary(bytes),
    do: Recording.capture_response_data(acc, bytes)

  defp capture_own_body(acc, other) do
    Logger.warning(
      "[H1PoolForwarder] an answer's own body not recorded: #{inspect(other, limit: 5)}"
    )

    acc
  end

  # Sends an answer and records its body as it goes: a binary at once, a
  # streamed body piece by piece (each piece recorded once it went out).
  defp send_answer(state, {:stream, head, {pieces, frame, last}}, acc, _wire_body) do
    case send_inbound(state, head) do
      :ok -> send_pieces(state, pieces, frame, last, acc)
      error -> {error, acc}
    end
  end

  defp send_answer(state, bytes, acc, wire_body),
    do: {send_inbound(state, bytes), Recording.capture_response_data(acc, wire_body)}

  defp send_pieces(state, pieces, frame, last, acc) do
    pieces
    |> Enum.reduce_while({:ok, acc}, fn piece, {:ok, acc} ->
      case send_inbound(state, frame.(piece)) do
        :ok -> {:cont, {:ok, Recording.capture_response_data(acc, piece)}}
        error -> {:halt, {error, acc}}
      end
    end)
    |> case do
      {:ok, acc} when last != [] -> {send_inbound(state, last), acc}
      result -> result
    end
  rescue
    # A body file that cannot be read (`Body.stream/2` raises): the head is
    # out, so the response can only be cut off; the connection closes.
    error in File.Error ->
      Logger.error(
        "[H1PoolForwarder] an answer's body could not be read: #{Exception.message(error)}"
      )

      {{:error, {:body_unreadable, error.reason}}, acc}
  end

  defp answer_trailers(%{answer: %{} = answer}), do: Map.get(answer, :trailers) || []
  defp answer_trailers(_stop), do: []

  defp stop_body(%{answer: %{body: body}}), do: body
  defp stop_body(_stop), do: nil

  # A mock's answer on the wire and the headers written beside it. A HEAD
  # gets the head its GET would have and no body (`answer_bytes/7`), a 1xx,
  # 204, 205 or 304 no body either (`answer_has_body?/2`). The mock paths wrote
  # the body whatever the method: on a kept-alive connection a client that
  # sent HEAD reads no body (RFC 9110 §9.3.2), so the mock's bytes were the
  # start of its next response, and a front that pools its connections to
  # the reverse door handed them to another user's request.
  defp mock_answer_bytes(parsed, status, wire_headers, served_body, keep_alive?) do
    wire_body = if answer_has_body?(parsed.method, status), do: served_body, else: <<>>
    answer_bytes(parsed, status, wire_headers, served_body, wire_body, keep_alive?, [])
  end

  # Authoritative framing: `answer_head/3` writes Content-Length /
  # Transfer-Encoding + Connection itself so the inbound client sees a
  # well-formed response regardless of what the mock author put in
  # `headers`, and strips any conflicting framing headers from the mock, in
  # any case.
  defp build_mock_response_bytes(parsed, status, headers, body, keep_alive?) do
    sent = mock_sent_headers(parsed, status, body, keep_alive?)
    head = answer_head(status, headers, sent)

    case sent do
      [_conn, {"Transfer-Encoding", _} | _] -> head <> chunk_frame_body(body) <> "0\r\n\r\n"
      [_conn, {"Content-Length", _} | _] -> head <> body
      # A 1xx, 204 or 304: no framing and no body.
      [_conn | _] -> head
    end
  end

  # The headers `build_mock_response_bytes/5` writes itself, named as
  # written, for the wire and for the recording
  # (`Recording.put_response_sent_headers/2`): the `Connection` decided for
  # the client's socket, and the framing. A large (file-backed) mock body
  # is framed as chunked transfer-encoding rather than a multi-MB
  # Content-Length response, mirroring how BFF streamed over-threshold
  # mock bodies; `chunk_frame_body/1` splits it into wire chunks and the
  # `0\r\n\r\n` terminator ends it. An HTTP/1.0 client cannot take chunked
  # (`http10_client?/1`), so it gets the Content-Length whatever the size.
  # A 1xx or 204 has no framing at all: a server MUST NOT send it a
  # Content-Length (RFC 9110 §8.6). Nor has a 304, whose Content-Length
  # would have to be its 200's length (§8.6), which a mock does not know;
  # none of the three has a body, so the head ends the response.
  defp mock_sent_headers(parsed, status, body, keep_alive?) do
    framing =
      cond do
        bodiless_status?(status) ->
          []

        byte_size(body) > BodyStorage.inline_threshold() and not http10_client?(parsed) ->
          [{"Transfer-Encoding", "chunked"}]

        true ->
          [{"Content-Length", Integer.to_string(byte_size(body))}]
      end

    [{"Connection", if(keep_alive?, do: "keep-alive", else: "close")}] ++
      framing ++ client_fields(parsed)
  end

  # A reverse site's RateLimit fields for an admitted client on a plan
  # (`put_limit_fields/3`) and a draft call's own, [] otherwise.
  defp client_fields(parsed), do: Map.get(parsed, :answer_fields, [])

  # Frame a binary body as HTTP/1.1 chunked-encoding wire bytes (64 KiB
  # chunks), excluding the terminating `0\r\n\r\n` (callers append it).
  defp chunk_frame_body(<<>>), do: ""

  defp chunk_frame_body(body) do
    body
    |> chunk_binary(64 * 1024, [])
    |> Enum.map_join("", fn c -> Integer.to_string(byte_size(c), 16) <> "\r\n" <> c <> "\r\n" end)
  end

  defp chunk_binary(<<>>, _size, acc), do: Enum.reverse(acc)

  defp chunk_binary(bin, size, acc) when byte_size(bin) <= size do
    Enum.reverse([bin | acc])
  end

  defp chunk_binary(bin, size, acc) do
    <<chunk::binary-size(^size), rest::binary>> = bin
    chunk_binary(rest, size, [chunk | acc])
  end

  # Skip the gate without a tenant — the request is going to fall
  # through to the legacy path either way (no tenant ⇒ no settings ⇒
  # no real h2c handling makes sense).
  defp tenant_allows_h2c_inbound?(nil), do: false

  defp tenant_allows_h2c_inbound?(tenant_id) when is_binary(tenant_id) do
    MapSet.member?(Alternera.Settings.get_allowed_inbound_protocols_set(tenant_id), :h2c)
  rescue
    _ -> false
  end

  # Feature 024 T104: WS upgrades now run on the streaming path via
  # `Streaming.WebSocketUpgrade`. A successful 101 still hijacks the
  # upstream socket — the upgrade module opens a dedicated raw socket
  # (bypassing `H1ConnectionPool`, which can't take a hijacked worker
  # back) and hands both sockets to `Streaming.WebSocketRelay` once the
  # handshake completes.
  #
  # Returning `:ok` here (rather than `{:ws_fallback, _}`) tells the
  # caller in `handle_connection/2` that this connection is fully
  # consumed — the relay has closed both sockets, so the post-loop
  # cleanup must NOT touch the inbound (matches the `:hijacked` branch).
  # We signal that by returning `:hijacked` so the existing dispatch
  # table at line ~96 leaves inbound alone.
  defp handoff_to_legacy_for_ws(state, parsed) do
    # Feature 026: `state.reverse` rides along inside the full state map
    # (T026 consumes it in WebSocketUpgrade for reverse-mode header
    # handling), and `parsed.host/port` carry the site's fixed upstream —
    # `forward_after_mock_check/2` applies `apply_reverse_baseline/2` before
    # this handoff, and `WebSocketUpgrade` pins the dial to the fixed
    # upstream again, so a rule cannot move a reverse site's WebSocket.
    case WebSocketUpgrade.upgrade_and_relay(state, parsed) do
      :ok ->
        # Relay completed; inbound is closed by the relay. Tell the
        # outer try/case to skip its own flush_inbound_close — the
        # `:hijacked` branch in `handle_connection/2` does exactly that.
        :hijacked

      {:error, :no_upstream} ->
        # An answer-only site's 404, already sent, logged and recorded; the
        # outer cleanup closes the inbound.
        :ok

      {:error, reason} ->
        # `upgrade_and_relay` already wrote a 4xx/5xx (or forwarded the
        # upstream's declined-upgrade response) and torn down upstream;
        # the outer cleanup will close inbound. Return `:ok` so the
        # connection exits cleanly — but leave a trace (W8.19): without
        # it a failed WS upgrade is invisible at the forwarder level.
        Logger.warning(
          "[H1PoolForwarder] WS upgrade failed for #{parsed.host}:#{parsed.port}: " <>
            inspect(reason)
        )

        :ok
    end
  end

  ## ── request head reading ──────────────────────────────────────────────

  defp read_request_head(state) do
    do_read_request_head(state, state.recv_buffer, nil)
  end

  # `deadline` is when the head that is arriving has to be complete, in
  # monotonic milliseconds; `nil` while no byte of it has arrived.
  defp do_read_request_head(state, buffer, deadline) do
    case :binary.match(buffer, "\r\n\r\n") do
      {pos, 4} -> serve_complete_head(state, buffer, pos)
      :nomatch -> keep_reading_head(state, buffer, deadline)
    end
  end

  # F12. The size cap used to live ONLY in the "keep reading" branch below, so
  # it measured a head that was still arriving and never one that had arrived.
  # A client that wrote its whole head in one packet — or split it so the
  # terminator landed in the second — was never measured at all, which is how
  # a 100 KB method walked through a 64 KB limit.
  defp serve_complete_head(_state, buffer, pos) when pos + 4 > @max_request_head_size do
    {:error, head_too_large_reason(buffer)}
  end

  defp serve_complete_head(state, buffer, pos) do
    head = binary_part(buffer, 0, pos + 4)
    rest = binary_part(buffer, pos + 4, byte_size(buffer) - pos - 4)

    case parse_door_head(head, state) do
      {:ok, parsed} ->
        parsed = pin_reverse_scheme(parsed, state)

        # When the proxy had the complete request. Everything the exchange
        # is timed against hangs off this: a mock's response delay is slept
        # before the recording starts, so a recorder that stamps its own
        # clock reports the tail after the sleep instead of what the client
        # waited for.
        parsed =
          parsed
          |> one_request_per_call(state)
          |> Map.put(:arrived_at, DateTime.utc_now())
          |> Map.put(:arrived_mono, System.monotonic_time(:microsecond))
          # One exchange id per inbound request, minted here rather than
          # inside `start_recording/2`. The pool retries a transaction by
          # re-running `do_proxy_exchange/3` (and with it `start_recording`)
          # against a fresh worker; a per-call id would broadcast a second
          # pending row and strand the first one, since only the last
          # attempt ever emits a completed exchange.
          |> Map.put(:exchange_record_id, exchange_id_for(state))
          # The token the steps stamp their secret references with, and the
          # only one the upstream write resolves (`Pipelines.WireSecrets`).
          # Minted after the client's head was read, so the client cannot
          # know it.
          |> Map.put(:secret_token, secret_token_for(state))
          # The trace the exchange belongs to when it is not its own id
          # (`put_trace/2`).
          |> put_trace(state)
          # What is known of the exchange (`ExchangeMetadata`): a Request
          # step's call starts out knowing which parts carry its caller's
          # stamped secret references.
          |> Map.put(:metadata, ExchangeMetadata.new(secrets: forward_call_secrets(state)))
          |> put_arrival(state)
          |> put_redaction_to(state)

        {:ok, parsed, %{close_inbound_prefix(forward_call_id_used(state)) | recv_buffer: rest}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A request in a simulation run's trace is the run's (`Proxy.Simulated`).
  # The one the run sent may carry secret references a pipeline wrote when it
  # prepared it, stamped with a token of its own, as a Request step's call
  # carries its caller's.
  defp put_arrival(parsed, state) do
    case Simulated.arrive(state.tenant_id, parsed.trace_id, own_trace?(state)) do
      nil ->
        parsed

      %{secret_token: token} = simulated when is_binary(token) ->
        Map.merge(parsed, %{
          simulation: simulated,
          secret_token: token,
          metadata: ExchangeMetadata.new(secrets: @call_secret_parts)
        })

      simulated ->
        Map.put(parsed, :simulation, simulated)
    end
  end

  # A probe asks what the request's pipelines redact, to redact its own copy of
  # the answer alike (`InternalHttpClient.request/5`'s `:redaction`).
  defp put_redaction_to(parsed, %{auth_info: %{redaction_to: to}}) when is_reference(to),
    do: Map.put(parsed, :redaction_to, to)

  defp put_redaction_to(parsed, _state), do: parsed

  # Said once the exchange is over, recorded or not: a host the tenant does not
  # record has no `emit_exchange/3`.
  defp tell_redaction(%{redaction_to: to} = parsed),
    do: send(to, {to, meta_of(parsed).directives})

  defp tell_redaction(_nobody_asks), do: :ok

  # A trace the proxy gave the request itself: not one from a client's
  # `traceparent`, nor from a queue message's.
  defp own_trace?(%{forward_call: %{outside_trace: true}}), do: false
  defp own_trace?(state), do: inherited_trace(state) != nil

  # A Request step's call names its exchange before it is sent, so the step
  # can link to the row (`Proxy.ForwardCall`); the id is used once, by the
  # first request on the connection.
  defp exchange_id_for(%{forward_call: %{exchange_id: id}}) when is_binary(id), do: id
  defp exchange_id_for(_state), do: Uniq.UUID.uuid7()

  # A Request step's call carries its parent exchange's references, stamped
  # with the parent's token: the call takes that token as its own, for
  # every request on the loopback connection.
  defp secret_token_for(%{forward_call: %{secret_token: token}}) when is_binary(token),
    do: token

  defp secret_token_for(_state), do: PipelineHook.new_token()

  # The exchange's trace (`Proxy.TraceContext`), in order: the trace of the
  # exchange whose Request step made this call, the one an internal sender
  # gave (`InternalAuth`), the client's valid `traceparent`; else nil, and
  # the exchange's own id is its trace. An inherited trace wins over a
  # `traceparent` in the request (spec 054 FR-005). The flags and
  # `tracestate` travel with an adopted or inherited trace, for a call that
  # sends it on.
  defp put_trace(parsed, state) do
    {inbound, parsed} = Map.pop(parsed, :inbound_trace)
    trace = inherited_trace(state) || inbound || %{}

    parsed
    |> Map.put(:trace_id, Map.get(trace, :trace_id))
    |> Map.put(:trace_flags, Map.get(trace, :trace_flags))
    |> Map.put(:tracestate, Map.get(trace, :tracestate))
  end

  defp inherited_trace(%{forward_call: %{trace_id: trace_id} = call}) when is_binary(trace_id),
    do: %{
      trace_id: trace_id,
      trace_flags: Map.get(call, :trace_flags),
      tracestate: Map.get(call, :tracestate)
    }

  defp inherited_trace(%{auth_info: %{trace_id: trace_id}}) when is_binary(trace_id),
    do: %{trace_id: trace_id}

  defp inherited_trace(_state), do: nil

  # The parts a Request step's call carries its caller's stamped references
  # in; a call that does not say may carry them anywhere in its request.
  # A call without its client's token carries none: no reference in it
  # would resolve, and none is stamped (a message source's own call, which
  # signs with its secret revealed).
  defp forward_call_secrets(%{forward_call: %{secrets: parts}}) when is_list(parts), do: parts

  defp forward_call_secrets(%{forward_call: %{secret_token: token}}) when is_binary(token),
    do: @call_secret_parts

  defp forward_call_secrets(_state), do: []

  # A Request step's call is one request on its loopback connection: the
  # handler answers it and closes, and `Proxy.ForwardCall` reads the response
  # to that close. The call itself carries no `Connection: close` — that is
  # the client side's disposition only, and the upstream connection stays in
  # the pool for the next call.
  defp one_request_per_call(parsed, %{forward_call: %{}}), do: %{parsed | keep_alive?: false}
  defp one_request_per_call(parsed, _state), do: parsed

  defp forward_call_id_used(%{forward_call: %{exchange_id: _} = call} = state),
    do: %{state | forward_call: Map.delete(call, :exchange_id)}

  defp forward_call_id_used(state), do: state

  # A head has one overall deadline from its first byte, the one the reverse
  # ingress gives a connection's first head. The read timeout alone restarts
  # with every read, so a client sending a byte now and then held its
  # connection, and the tenant's connection slot, for as long as it liked. A
  # connection that has sent nothing yet is idle between requests, which is
  # the read timeout's to end, so the clock starts with the first byte.
  defp keep_reading_head(state, buffer, deadline) do
    cond do
      # HTTP/0.9 style "GET <uri>\r\n" — only one CRLF, never the
      # second one. Detect by checking the first line: if it doesn't
      # have an `HTTP/x.y` version token after the URI, the request
      # is malformed and waiting for more bytes is pointless. Reject
      # with `:invalid_request_line` so the caller sends 400.
      malformed_first_line?(buffer) ->
        log_unparseable_head(state, buffer)
        {:error, :invalid_request_line}

      byte_size(buffer) > @max_request_head_size ->
        {:error, head_too_large_reason(buffer)}

      true ->
        deadline = head_deadline(state, buffer, deadline)

        case recv_head_bytes(state, deadline) do
          {:ok, bytes} -> do_read_request_head(state, buffer <> bytes, deadline)
          {:error, _} = err -> err
        end
    end
  end

  defp head_deadline(_state, <<>>, nil), do: nil

  defp head_deadline(state, _buffer, nil),
    do: System.monotonic_time(:millisecond) + state.head_deadline_ms

  defp head_deadline(_state, _buffer, deadline), do: deadline

  # No byte of the head yet: the wait for a next request on a keep-alive
  # connection, which ends quietly (`:idle_timeout`, see `loop/1`).
  defp recv_head_bytes(state, nil) do
    case do_recv_inbound(state, 0, state.read_timeout_ms) do
      {:error, :timeout} -> {:error, :idle_timeout}
      other -> other
    end
  end

  defp recv_head_bytes(state, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :head_deadline_exceeded}
    else
      case do_recv_inbound(state, 0, min(state.read_timeout_ms, remaining)) do
        {:error, :timeout} when remaining <= state.read_timeout_ms ->
          {:error, :head_deadline_exceeded}

        # A head that started and then sent nothing for the whole read
        # timeout, which is shorter than what is left of the deadline: as
        # slow as a head past its deadline, and answered the same 408. A
        # bare `:timeout` here was answered 400, as if the head were
        # malformed.
        {:error, :timeout} ->
          {:error, :head_read_timeout}

        other ->
          other
      end
    end
  end

  # `431 Request Header Fields Too Large` is only honest once there ARE header
  # fields. If the request line itself did not finish inside the cap, the
  # method or target is what is oversized and RFC 9112 §3 answers that with
  # `400` — the same split `ReverseProxy.Ingress` makes, and the reason
  # `MAL-LONG-METHOD` expects a 400 rather than a 431.
  defp head_too_large_reason(buffer) do
    case Http1Head.head_too_large_kind(buffer) do
      :header_fields -> :request_head_too_large
      :request_line -> :request_line_too_large
    end
  end

  # The bare `:invalid_request_line` warning cannot distinguish a broken HTTP
  # client from a TLS ClientHello that reached the plaintext path (which is
  # answered with a plaintext 400, and which the client then reports as
  # `{:unsupported_record_type, 72}` — the 'H' of "HTTP/1.1"). Naming the
  # first bytes settles that at the next occurrence. Bounded to 8 bytes: it
  # identifies the protocol shape without putting client payload in the log.
  defp log_unparseable_head(state, buffer) do
    prefix = binary_part(buffer, 0, min(8, byte_size(buffer)))

    shape =
      case prefix do
        <<0x16, 0x03, _::binary>> -> "TLS handshake record"
        _ -> "not TLS"
      end

    Logger.warning(
      "[H1PoolForwarder] unparseable request head on #{state.inbound_transport} " <>
        "transport (#{shape}), first #{byte_size(prefix)} bytes: #{inspect(prefix)}"
    )
  end

  defdelegate malformed_first_line?(buffer), to: Http1Head

  # F9, at the reverse door only. The target is normalised before the head
  # is parsed (`H1Grammar.normalize_target/1`: `/%7Euser` becomes `/~user`),
  # so the pipelines, the recording and the upstream all read the one
  # spelling; a path that is still ambiguous (`H1Grammar.ambiguous_path?/1`:
  # a dot segment, however spelled, a backslash, `%5C`, `%00`, a `#`) is
  # 400. The forward door forwards a target to the origin its client named,
  # as written.
  defp parse_door_head(head, state) do
    if is_nil(Map.get(state, :reverse)) do
      parse_request_head(head, state.inbound_transport)
    else
      with {:ok, parsed} <-
             parse_request_head(normalize_head_target(head), state.inbound_transport) do
        if H1Grammar.ambiguous_path?(parsed.target),
          do: {:error, :ambiguous_request_path},
          else: {:ok, parsed}
      end
    end
  end

  defp normalize_head_target(head) do
    with [line, rest] <- :binary.split(head, HeaderUtils.crlf()),
         [method, target, version] <- :binary.split(line, " ", [:global]),
         normalized when normalized != target <- H1Grammar.normalize_target(target) do
      IO.iodata_to_binary([method, " ", normalized, " ", version, "\r\n", rest])
    else
      _unchanged -> head
    end
  end

  defp parse_request_head(raw, inbound_transport) do
    case :binary.split(raw, HeaderUtils.crlf()) do
      [request_line, rest] ->
        with {:ok, method, target, version} <- parse_request_line(request_line),
             :ok <- validate_request_line_syntax(request_line, method, target, version),
             # Split once: the parse, the limits and the field syntax all read
             # the same lines.
             lines = Http1Head.header_lines(rest),
             {headers, header_case} = Http1Head.parse_header_lines_with_case(lines),
             # F12. The header-bomb limits an operator configures
             # (`:max_header_count` / `:max_header_size_bytes`) were enforced
             # only by `HttpProxyServer.peek_request_headers/1`, which runs on
             # the FIRST read and gives up with `:incomplete` when the head is
             # not all there — so splitting the head across two packets walked
             # 10,000 headers straight past them. Enforce where the head is
             # assembled, which is here, and which is also the reverse door's
             # path: both front doors now measure the same head the same way.
             :ok <- Http1Head.validate_head_limits(lines, headers),
             :ok <- validate_request_field_syntax(lines) do
          # Strip proxy-control headers BEFORE anything reads them so they
          # never reach the upstream: the proxy hop is the consumer of
          # `proxy-authorization` (carries the client's proxy credentials /
          # an internal replay token) and `proxy-connection`. Forwarding the
          # raw block verbatim (the H1 pool path's fast send) would otherwise
          # leak the credential to the origin server. Both the parsed list and
          # the raw `headers_block` are scrubbed so the rule-rebuild path
          # (`rebuild_headers_block/1`) and the verbatim send agree.
          call_depth = ForwardCall.call_depth(headers)
          # A valid `traceparent` names the trace the exchange joins
          # (`Proxy.TraceContext`). Only read: the field is forwarded as the
          # client sent it.
          inbound_trace = inbound_trace(headers)
          # A draft token leaves the head here, its hash alone kept
          # (`Proxy.DraftCall`): before the fields `Connection` names are
          # dropped, which could name this one and hide that it was sent.
          {draft, _rest} = DraftCall.take(headers)
          {headers, rest} = scrub_upstream_request_headers(headers, rest)

          # Single-pass extraction: walk the headers list once and pluck
          # everything we need for routing (host, body framing, keep-alive,
          # upgrade detection). Avoids 5+ Enum.find passes per request.
          extracted = extract_routing_headers(headers)

          case validate_request_head_framing(headers, extracted, version) do
            :ok ->
              # After the checks, which read the head as it arrived: the
              # fields the client's `Connection` names leave here, before
              # any pipeline step can write one of those names.
              {headers, rest, nominated} =
                strip_connection_nominated(headers, rest, extracted.connection)

              build_parsed_request(
                request_line,
                rest,
                method,
                target,
                version,
                headers,
                extracted,
                inbound_transport
              )
              |> put_request_header_case(header_case)
              |> put_call_depth(call_depth)
              |> put_presented_draft(draft)
              |> put_inbound_trace(inbound_trace)
              |> put_connection_nominated(nominated)

            {:error, _} = err ->
              err
          end
        end

      _ ->
        {:error, :invalid_request_head}
    end
  end

  # F5/F7 at the forward door. `upstream_request_line/4` re-emits the client's
  # request line VERBATIM for every non-absolute target, so whatever we accept
  # here we also hand to the origin unchanged — the same shape as the field
  # lines below, one line up. `ReverseProxy.Ingress` has refused these since
  # F5; this is the forward door catching up.
  #
  # Host-field syntax (userinfo, a path, a comma list) is deliberately NOT
  # here: the reverse door ROUTES on Host, while the forward door routes an
  # absolute-form target by its authority and ignores Host entirely (N2), so
  # the two doors are not making the same decision about that field and
  # sharing the guard would need its own call.
  defp validate_request_line_syntax(request_line, method, target, version) do
    cond do
      # RFC 9110 §9.1: `method = token`. The line is split on SP only, so a
      # tab, a bare CR or a separator stayed inside the method and went to the
      # origin as written. At the reverse door `:erlang.decode_packet` splits
      # on any whitespace, so `GET\t/a\tHTTP/1.1 /b HTTP/1.1` was routed as
      # `/a` there and matched, recorded and forwarded as `/b` here.
      not H1Grammar.token?(method) ->
        {:error, :invalid_method}

      # RFC 9112 §2.3: `HTTP-version = "HTTP/" DIGIT "." DIGIT`. Read the RAW
      # line — `parse_request_line/1` matches a bare `"HTTP/" <> v` prefix, so
      # `HTTP/1`, `HTTP/ 1.1` and `HTTP/01.01` all reach here intact.
      not plain_version?(version) and malformed_version_token?(request_line) ->
        {:error, :invalid_http_version}

      # A well-formed version whose MAJOR is not 1 gets `505`, which is what
      # it means, rather than `400`, which would claim the client's syntax was
      # broken. Same answer the reverse door gives the same bytes — including
      # a bare `PRI * HTTP/2.0` that is not followed by the rest of the HTTP/2
      # preface (a real one never reaches here; `H2PrefaceDetector` takes it
      # 24 bytes earlier).
      not plain_version?(version) and unsupported_version_major?(request_line) ->
        {:error, :unsupported_http_version}

      # RFC 9112 §3.1: the request-target is visible US-ASCII. A raw UTF-8
      # byte means we route on one target and the next hop parses another.
      not ascii_request_target?(target) ->
        {:error, :invalid_request_target}

      # RFC 9112 §3.2.4: asterisk-form is a request for the server itself and
      # OPTIONS is the only method it is defined for.
      Http1Head.asterisk_form_misuse?(method, target) ->
        {:error, :invalid_request_target}

      # An absolute-form target is routed by its own authority, and
      # `URI.parse/1` reads a port as leniently as `Integer.parse/1`:
      # `http://a:80abc/` is port 80 to it. The same rule as the `Host`
      # field's port (`validate_host_framing/2`).
      not absolute_target_port?(target) ->
        {:error, :invalid_request_target}

      true ->
        :ok
    end
  end

  # What nearly every request says, seen without cutting the line again:
  # `version` is all that follows the line's second space.
  defp plain_version?(<<"HTTP/1.", minor>>) when minor in ?0..?9, do: true
  defp plain_version?(_version), do: false

  defp malformed_version_token?(request_line) do
    case H1Grammar.version_token(request_line) do
      nil -> true
      <<"HTTP/", major, ?., minor>> when major in ?0..?9 and minor in ?0..?9 -> false
      _ -> true
    end
  end

  defp unsupported_version_major?(request_line) do
    case H1Grammar.version_token(request_line) do
      <<"HTTP/", major, ?., _minor>> -> major != ?1
      _ -> false
    end
  end

  defp ascii_request_target?(target) when is_binary(target), do: H1Grammar.visible_ascii?(target)

  defp ascii_request_target?(_), do: false

  defp absolute_target_port?("http://" <> rest), do: authority_port?(rest)
  defp absolute_target_port?("https://" <> rest), do: authority_port?(rest)
  defp absolute_target_port?(_target), do: true

  # The authority ends at the first `/`, `?` or `#`; userinfo, which the
  # dial never reads, ends at the last `@` before that.
  defp authority_port?(rest),
    do: H1Grammar.plain_authority(rest) != :error or full_authority_port?(rest)

  defp full_authority_port?(rest) do
    [authority | _] = :binary.split(rest, ["/", "?", "#"])
    host_port = authority |> :binary.split("@", [:global]) |> List.last()
    H1Grammar.valid_authority_port?(host_port)
  end

  # F7. Refuse a header line we cannot faithfully represent — see
  # `Http1Head.invalid_field_line?/1` for the three shapes and why each one
  # matters. `ReverseProxy.Ingress` has enforced this at the reverse door
  # since F3/F4; running it here brings the FORWARD door to the same place,
  # which is candidate #14 ("share the validator").
  #
  # **This narrows the F3 scope decision, deliberately.** That decision said
  # the forward proxy stays lenient because its value is showing exactly what
  # a client sent. That still holds for everything we can represent — obs-text
  # in values, unusual-but-parseable requests, anything an origin might
  # dislike all still go through untouched. It does NOT hold for these three,
  # because for these the forward door was not showing what the client sent:
  # it recorded one request and forwarded a different one, or lost the
  # exchange to a poison row. Refusing loudly, with the offending bytes in the
  # log, shows the operator strictly more than silently forwarding did.
  defp validate_request_field_syntax(lines) do
    lines
    |> Enum.find(&Http1Head.invalid_field_line?/1)
    |> case do
      nil -> :ok
      _bad_line -> {:error, :invalid_field_line}
    end
  end

  # Reject framing that would desync the pooled keep-alive upstream or the
  # H1->H2 bridge (CL:CL smuggling, TE+CL, malformed/duplicate TE,
  # duplicate/NUL Host). Returns `:ok` or `{:error, reason}`; the caller
  # turns any error into 400 + close.
  defp validate_request_head_framing(headers, extracted, version) do
    with :ok <- validate_content_length_framing(headers),
         :ok <- validate_transfer_encoding_framing(headers, extracted, version),
         :ok <- validate_upgrade_framing(headers) do
      validate_host_framing(headers, extracted)
    end
  end

  # More than one `Upgrade` line. `extract_routing_headers/1` keeps the last
  # and `WebSocketUpgrade` read the first, while the handshake head goes to
  # the upstream with every line, which an upstream joins into one list:
  # `Upgrade: websocket` / `Upgrade: h2c` / `Upgrade: websocket` passed as a
  # WebSocket handshake and offered `h2c` too, and an upstream that took it
  # gave the client an HTTP/2 connection no rule, usage plan or recording
  # sees. A client offering several protocols lists them in one line. 400
  # and close, at both doors.
  defp validate_upgrade_framing(headers) do
    if Enum.count(headers, &match?({"upgrade", _}, &1)) > 1,
      do: {:error, :duplicate_upgrade},
      else: :ok
  end

  # CL:CL request smuggling: a duplicate Content-Length, or a single but
  # malformed value ("5, 10", non-numeric, negative), would let a lenient H1
  # upstream read a different byte count than we stream, desyncing the pooled
  # keep-alive connection. Reject rather than guess a count.
  defp validate_content_length_framing(headers) do
    if invalid_content_length?(headers), do: {:error, :invalid_content_length}, else: :ok
  end

  defp validate_transfer_encoding_framing(headers, extracted, version) do
    cond do
      # RFC 9112 §6.1: an HTTP/1.0 message with `Transfer-Encoding` has faulty
      # framing. The request line goes upstream as the client wrote it, so
      # the body would be relayed chunked on an HTTP/1.0 request: an upstream
      # that does not read `Transfer-Encoding` there takes the request as
      # bodiless and the chunks as the next request on the pooled
      # connection. Refused (400 and close), as every other head whose
      # framing two hops can read differently.
      is_binary(extracted.transfer_encoding) and version == "HTTP/1.0" ->
        {:error, :http10_transfer_encoding}

      # Transfer-Encoding + Content-Length together (RFC 7230 §3.3.3): if
      # we forward both, a TE-framing peer and a CL-framing peer disagree
      # on the message boundary → request smuggling on the pooled upstream.
      # `body_mode_from/1` frames by TE (chunked wins), but the verbatim
      # send still carries the Content-Length.
      is_binary(extracted.transfer_encoding) and not is_nil(extracted.content_length) ->
        {:error, :te_and_content_length}

      # F2. RFC 9112 §6.1 lets a recipient treat repeated `Transfer-Encoding`
      # fields as one comma-joined list — but forwarding two copies hands the
      # next hop the same "which one frames the body" question we just
      # answered, and every reference proxy (haproxy, nginx, pound) refuses
      # it. `extract_routing_headers/1` keeps the LAST value, so the framing
      # we apply is not even the one a first-wins hop would apply. Reject,
      # alongside the duplicate-Content-Length rule above.
      duplicate_transfer_encoding?(headers) ->
        {:error, :duplicate_transfer_encoding}

      # A coding list that does not parse, or whose final coding isn't
      # "chunked" (e.g. "identity", "gzip", ",chunked", "chunked, gzip"):
      # the body length is undeterminable, so `body_mode_from/1` classifies
      # it :none and the body bytes are left on the socket to be misparsed
      # as the next request line — smuggling / keep-alive desync.
      is_binary(extracted.transfer_encoding) and
          not chunked_final_te?(extracted.transfer_encoding) ->
        {:error, :unsupported_transfer_encoding}

      true ->
        :ok
    end
  end

  defp validate_host_framing(headers, extracted) do
    cond do
      # RFC 7230 §5.4: a request with multiple Host header fields MUST be
      # rejected with 400. Different hops could disagree on which value
      # wins (host-confusion / request-smuggling), and the H1->H2 bridge
      # otherwise silently first-wins one into `:authority`.
      duplicate_host?(headers) ->
        {:error, :duplicate_host}

      # F9 at the forward door. A Host carrying userinfo, a path, a comma
      # list, whitespace or a control byte is one we route on AND forward
      # verbatim, so every hop downstream gets to disagree about which half
      # is the authority. `host_from_value/2` splits at the first `:`, which
      # already discarded the `/path` before anything looked — so the RAW
      # value is the only place the problem is still visible.
      #
      # Origin-form is the case that matters: the forward door routes it by
      # Host exactly as the reverse door does. Absolute-form routes by the
      # target's authority and merely relays this field (N2) — still worth
      # refusing, since we relay it.
      is_binary(extracted.host) and not H1Grammar.valid_host_field?(extracted.host) ->
        {:error, :invalid_host}

      true ->
        :ok
    end
  end

  defp build_parsed_request(
         request_line,
         rest,
         method,
         target,
         version,
         headers,
         extracted,
         inbound_transport
       ) do
    {host, port} = upstream_target(target, extracted.host, inbound_transport)
    body_mode = body_mode_from(extracted)
    content_length = parse_content_length(extracted.content_length)
    keep_alive? = keep_alive_from(version, extracted.connection)

    # RFC 6455 §4.1: the handshake is a GET. Another method with the four
    # headers is the plain request it also is, and goes the plain way (the
    # upgrade offer is stripped at the send): handed to the WebSocket path it
    # reached the upstream with its own method, recorded as a GET, and its
    # answer went back without the response steps.
    ws_upgrade? =
      method == "GET" and upgrade_from(extracted.upgrade, extracted.connection) and
        has_ws_handshake_headers?(headers)

    parsed = %{
      request_line: upstream_request_line(method, target, version, request_line),
      headers_block: rest,
      method: method,
      target: target,
      version: version,
      headers: headers,
      host: host,
      port: port,
      body_mode: body_mode,
      content_length: content_length,
      keep_alive?: keep_alive?,
      ws_upgrade?: ws_upgrade?,
      # Original client-facing identity, captured BEFORE any
      # rewrite_host/rewrite_url/path rule mutates host/port/scheme/target/
      # headers. Recording, auto-mock, and mock/spy matching use these so the
      # exchange and the generated mock reflect what the CLIENT requested
      # (https://erp.local:443/foo), not the rewritten upstream target
      # (localhost:8110/bar) the proxy actually dials. `original_target` is the
      # raw request-line target pre-rule (path — and query — for origin-form,
      # absolute-URI for proxy-form); `recorded_path/1` derives the path from
      # it. Parity with H2's `restore_original_pseudos/2`, which reverts
      # `:authority`, `:scheme`, AND `:path`.
      original_host: host,
      original_port: port,
      # An absolute-form target states the scheme outright, and it wins over
      # the transport it arrived on. Deriving this from `inbound_transport`
      # alone recorded `GET http://host/x` sent over the secure-ingress TLS
      # leg as `https://host:80/x` — self-contradictory, and it overstated
      # the upstream hop, which was dialed in cleartext. This is the same
      # scheme rule the DIAL already follows (research R6,
      # contracts/listener_behavior.md §3): the request form decides, and the
      # transport is only the fallback for origin-form requests, which carry
      # no scheme of their own (i.e. inside a CONNECT tunnel).
      original_scheme: original_scheme(target, inbound_transport),
      original_host_header: extracted.host,
      original_target: target
    }

    {:ok, parsed}
  end

  # W8.16: the wire request line for the upstream send. An absolute-form
  # target (proxy form, RFC 9112 §3.2.2 — `GET http://h:p/x HTTP/1.1`) is
  # what a client sends a PROXY; origin servers expect origin-form and some
  # 400 on absolute-form. The bridge paths already normalize (H2 `:path` is
  # always origin-form); this brings the H1→H1 pool send to parity.
  # `parsed.target` keeps the absolute form for routing/recording/rules.
  # Non-absolute targets (origin-form, `OPTIONS *`) pass through verbatim.
  defp upstream_request_line(method, target, version, original_line) do
    case target do
      "http://" <> _ -> "#{method} #{uri_path_and_query(target)} #{version}\r\n"
      "https://" <> _ -> "#{method} #{uri_path_and_query(target)} #{version}\r\n"
      _ -> original_line <> "\r\n"
    end
  end

  defp put_request_header_case({:ok, parsed}, case_map),
    do: {:ok, Map.put(parsed, :request_header_case, case_map)}

  defp put_call_depth({:ok, parsed}, 0), do: {:ok, parsed}
  defp put_call_depth({:ok, parsed}, depth), do: {:ok, Map.put(parsed, :call_depth, depth)}

  defp put_connection_nominated({:ok, parsed}, []), do: {:ok, parsed}

  defp put_connection_nominated({:ok, parsed}, nominated),
    do: {:ok, Map.put(parsed, :connection_nominated, nominated)}

  defp put_inbound_trace({:ok, parsed}, nil), do: {:ok, parsed}

  defp put_inbound_trace({:ok, parsed}, trace),
    do: {:ok, Map.put(parsed, :inbound_trace, trace)}

  # The client's `traceparent`, when valid, with its `tracestate`, to carry
  # unchanged on a call that sends the trace on. An invalid one is client
  # data: counted, not logged.
  defp inbound_trace(headers) do
    case TraceContext.parse_traceparent(headers) do
      {:ok, %{trace_id: trace_id, flags: flags}} ->
        %{trace_id: trace_id, trace_flags: flags, tracestate: TraceContext.tracestate(headers)}

      :none ->
        nil

      {:invalid, reason} ->
        :telemetry.execute([:alternera, :trace_context, :invalid], %{count: 1}, %{
          reason: reason
        })

        nil
    end
  end

  # What the head's `Alternera-Draft` header presented (`DraftCall.take/1`);
  # a request without one carries no such key.
  defp put_presented_draft({:ok, parsed}, nil), do: {:ok, parsed}

  defp put_presented_draft({:ok, parsed}, presented),
    do: {:ok, Map.put(parsed, :presented_draft, presented)}

  # Drop `@upstream_strip_request_headers`, the depth and the draft header from both the
  # parsed `{name, value}` list (names already lowercased) and the raw header
  # block, keeping the two in sync. The block is filtered line-by-line so
  # surviving headers retain their original wire casing and order. The
  # parsed list was made from this block, line for line, so a head whose
  # list holds none of the names is left as it is without reading its lines.
  defp scrub_upstream_request_headers(headers, headers_block) do
    stripped = [
      ForwardCall.depth_header(),
      DraftCall.header() | @upstream_strip_request_headers
    ]

    if Enum.any?(headers, fn {name, _value} -> name in stripped end) do
      scrubbed_headers = Enum.reject(headers, fn {name, _value} -> name in stripped end)

      scrubbed_block =
        headers_block
        |> :binary.split(HeaderUtils.crlf(), [:global])
        |> Enum.reject(&header_line_named?(&1, stripped))
        |> Enum.join("\r\n")

      {scrubbed_headers, scrubbed_block}
    else
      {headers, headers_block}
    end
  end

  # RFC 9110 §7.6.1: an intermediary removes `Connection`, every field it
  # names, and the hop-by-hop `Keep-Alive` (finding F6). Without this a
  # client's `Connection: close` reached the upstream and closed a connection
  # the H1 pool meant to reuse. It happens at two moments:
  #
  #   * At parse (`strip_connection_nominated/3`): the fields the client's
  #     `Connection` names, other than the ones below. They are the client's
  #     lines and leave before any pipeline step runs, from the parsed list
  #     and the block alike. Removed at the wire instead, a nomination also
  #     took the header a step had written under that name since: a client
  #     sending `Connection: X-Authenticated-Client` deleted the identity
  #     header the pipeline set for the upstream. Gone from the parsed list,
  #     they are gone for everything after it too: a pipeline condition, a
  #     step and the recording never see them, and the recorded request
  #     differs from the client's bytes by those lines. The names are kept
  #     on the request (`:connection_nominated`) for the H1→H2 bridge, which
  #     reads `Connection` again (`bridge_connection_headers/2`).
  #   * At the wire (`strip_hop_lines/1`), in one pass over the block's
  #     lines: `Connection` and `Keep-Alive` themselves, the upgrade offer
  #     (`@upstream_strip_at_send_headers`), and `TE` when `Connection`
  #     names it (`@connection_late_names`). Late, because the parsed list
  #     has to keep them: the request's keep-alive decision
  #     (`keep_alive_from/2`), the dispatch predicates, pipeline matching
  #     and the recording read them. On the block (not the parsed list)
  #     because this is the single point the forward verbatim path and the
  #     reverse rewrite path both funnel through.
  #
  # A client naming a framing or routing field does not get it dropped:
  # `Host`, `Content-Length` and `Transfer-Encoding` describe the request this
  # proxy writes, and an upstream reading a body it was not told how to frame
  # would read it as the next request on a shared connection.
  @connection_strip_exempt ~w(host content-length transfer-encoding)
  @hop_line_names ["connection", "keep-alive" | @upstream_strip_at_send_headers]
  @connection_late_names ["te" | @hop_line_names]
  # `close` is the connection option, not a field: it stays in the value the
  # bridge reads.
  @connection_not_nominated ["close" | @connection_strip_exempt] ++ @connection_late_names

  # `{headers, block, names}`: the head without the fields the client's
  # `Connection` nominates, and the names nominated (lower case), whether or
  # not a field of that name arrived. A head without `Connection`, or one
  # naming only `close`, `keep-alive` and the like, is returned as it is.
  defp strip_connection_nominated(headers, headers_block, nil), do: {headers, headers_block, []}

  defp strip_connection_nominated(headers, headers_block, _connection) do
    nominated =
      for {"connection", value} <- headers,
          token <- connection_tokens(value),
          token not in @connection_not_nominated,
          uniq: true,
          do: token

    if nominated != [] and Enum.any?(headers, fn {name, _value} -> name in nominated end) do
      block =
        headers_block
        |> :binary.split(HeaderUtils.crlf(), [:global])
        |> Enum.reject(&header_line_named?(&1, nominated))
        |> Enum.join("\r\n")

      {Enum.reject(headers, fn {name, _value} -> name in nominated end), block, nominated}
    else
      {headers, headers_block, nominated}
    end
  end

  # The header list the H1→H2 bridge translates. `HeaderTranslator.h1_to_h2/4`
  # drops every field `Connection` names; the client's own left at parse, so
  # the names taken then are removed from the `Connection` values here and
  # a header a step wrote under one of them is translated like any other.
  defp bridge_connection_headers(headers, %{connection_nominated: [_ | _] = nominated}) do
    Enum.flat_map(headers, fn
      {"connection", value} ->
        case Enum.reject(connection_tokens(value), &(&1 in nominated)) do
          [] -> []
          kept -> [{"connection", Enum.join(kept, ", ")}]
        end

      header ->
        [header]
    end)
  end

  defp bridge_connection_headers(headers, _parsed), do: headers

  defp strip_hop_lines(headers_block) do
    lines = :binary.split(headers_block, HeaderUtils.crlf(), [:global])
    fields = Enum.map(lines, &line_field/1)

    case hop_named_fields(fields) do
      [] ->
        headers_block

      names ->
        lines
        |> Enum.zip(fields)
        |> Enum.reject(fn {_line, field} -> field_named?(field, names) end)
        |> Enum.map_join("\r\n", &elem(&1, 0))
    end
  end

  # A line's name, trimmed, and its value; nil for a line without a colon.
  defp line_field(line) do
    case :binary.split(line, HeaderUtils.colon()) do
      [name, value] -> {HeaderUtils.trim(name), value}
      _ -> nil
    end
  end

  defp field_named?({name, _value}, names), do: HeaderUtils.lower_in?(name, names)
  defp field_named?(nil, _names), do: false

  # `[]` when the head has none of `Connection`, `Keep-Alive` and the upgrade
  # offer, so the common request leaves the block untouched.
  defp hop_named_fields(fields) do
    {connection?, upgrade?, named} =
      Enum.reduce(fields, {false, false, []}, fn
        {name, value}, {connection?, upgrade?, named} = acc ->
          case HeaderUtils.lower_among(name, @hop_line_names) do
            "connection" -> {true, upgrade?, connection_tokens(value) ++ named}
            "keep-alive" -> {true, upgrade?, named}
            nil -> acc
            _upgrade_offer -> {connection?, true, named}
          end

        nil, acc ->
          acc
      end)

    connection_names =
      if connection?,
        do: ["connection", "keep-alive" | Enum.filter(named, &(&1 in @connection_late_names))],
        else: []

    if upgrade?, do: @upstream_strip_at_send_headers ++ connection_names, else: connection_names
  end

  defp connection_tokens(value) do
    value
    |> :binary.split(HeaderUtils.comma(), [:global])
    |> Enum.map(&(&1 |> HeaderUtils.trim() |> HeaderUtils.lower_value()))
    |> Enum.reject(&(&1 == ""))
  end

  defp header_line_named?(line, names) do
    case :binary.split(line, HeaderUtils.colon()) do
      [name, _rest] -> HeaderUtils.lower_in?(HeaderUtils.trim(name), names)
      _ -> false
    end
  end

  # Single pass over the headers list yielding the five values we care
  # about for routing. `nil` for absent headers.
  defp extract_routing_headers(headers) do
    Enum.reduce(
      headers,
      %{host: nil, content_length: nil, transfer_encoding: nil, connection: nil, upgrade: nil},
      fn
        {"host", v}, acc -> %{acc | host: v}
        {"content-length", v}, acc -> %{acc | content_length: v}
        {"transfer-encoding", v}, acc -> %{acc | transfer_encoding: v}
        {"connection", v}, acc -> %{acc | connection: v}
        {"upgrade", v}, acc -> %{acc | upgrade: v}
        _, acc -> acc
      end
    )
  end

  defp body_mode_from(%{transfer_encoding: te}) when is_binary(te) do
    # Only chunked-final TE reaches here (parse_request_head rejects the rest),
    # so this is always :chunked; kept defensive.
    if chunked_final_te?(te), do: :chunked, else: :none
  end

  defp body_mode_from(%{content_length: cl}) when is_binary(cl) do
    case Integer.parse(cl) do
      {n, _} when n > 0 -> :content_length
      _ -> :none
    end
  end

  defp body_mode_from(_), do: :none

  # RFC 9112 §6.1: `chunked` MUST be the final transfer-coding of a request
  # body whose length is otherwise undetermined, and MUST NOT be applied more
  # than once. We accept a request body only when the whole coding list parses
  # and ends in exactly one `chunked` — `H1Grammar.chunked_final?/1`, the same
  # classification the response side and the reverse door use. The caller
  # turns `false` into 400 + close.
  #
  # F2: this used to take only the LAST comma-separated element and `trim` it,
  # which read `,chunked` — whose first coding is the empty string — as plain
  # `chunked`. We then framed the body as chunked and forwarded the field
  # unchanged, so a hop that does not read `,chunked` as chunked saw an
  # unframed body (haproxy answers 400, nginx 501). `String.trim/1` was the
  # second leak: it strips CR, form feed and vertical tab, so `chunked\v`
  # framed as chunked here and as an unknown coding one hop later.
  defp chunked_final_te?(te), do: H1Grammar.chunked_final?(te)

  defp parse_content_length(nil), do: 0

  defp parse_content_length(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, _} -> n
      _ -> 0
    end
  end

  # `headers` here and in the two checks below is the list the parser made
  # (`Http1Head.parse_header_lines/1`): its names ARE the lower-cased form
  # of the head, made once, and are matched as they are. Do not lower-case
  # a name of that list again.
  defp duplicate_host?(headers) do
    Enum.count(headers, &match?({"host", _}, &1)) > 1
  end

  defp duplicate_transfer_encoding?(headers) do
    Enum.count(headers, &match?({"transfer-encoding", _}, &1)) > 1
  end

  # True when the request's Content-Length is ambiguous or malformed: more than
  # one Content-Length header (RFC 7230 §3.3.3), or a single value that isn't a
  # clean non-negative decimal integer (e.g. the comma-list "5, 10", which
  # `Integer.parse/1` happily reads as 5). Either lets a lenient H1 upstream read
  # a different byte count than we stream → CL:CL request smuggling on the pooled
  # keep-alive connection. The caller rejects such requests (400 + close).
  defp invalid_content_length?(headers) do
    case for {"content-length", v} <- headers, do: v do
      [] -> false
      [v] -> not clean_content_length?(v)
      _ -> true
    end
  end

  # RFC 9112 §6.2: `Content-Length = 1*DIGIT`, OWS around it and nothing else.
  # `H1Grammar.content_length_value/1` owns the rule — `Integer.parse/1`
  # accepts a leading sign and `String.trim/1` strips Unicode whitespace, so
  # `+5` and `5\u00A0` used to read as clean values here and then be forwarded
  # verbatim: a hop that refuses them and a hop that ignores them disagree
  # about where this body ends on a pooled keep-alive connection, which is
  # exactly the framing split request smuggling is made of.
  defp clean_content_length?(v), do: H1Grammar.content_length_value(v) != :error

  defp keep_alive_from("HTTP/1.0", "keep-alive"), do: true

  defp keep_alive_from("HTTP/1.0", v) when is_binary(v) do
    HeaderUtils.lower?(v, "keep-alive")
  end

  defp keep_alive_from("HTTP/1.0", _), do: false

  defp keep_alive_from(_version, nil), do: true

  defp keep_alive_from(_version, v) when is_binary(v) do
    not HeaderUtils.lower?(v, "close")
  end

  # A WebSocket upgrade requires `Upgrade: websocket` AND a connection
  # token containing "upgrade" (RFC 9110 §7.8 + RFC 6455 §4.2.1). h2c
  # upgrades (RFC 7540 §3.2) also use Connection: Upgrade but with
  # `Upgrade: h2c` — they MUST NOT trip this flag, since the cond in
  # `loop/1` would otherwise hand them to the WebSocket fallback instead
  # of `H2cUpgrade`. `Connection: Upgrade, KeepAlive` without any
  # `Upgrade` header is also not a real upgrade.
  defp upgrade_from(nil, _), do: false
  defp upgrade_from(_upgrade, nil), do: false

  defp upgrade_from(upgrade, conn) when is_binary(upgrade) and is_binary(conn) do
    HeaderUtils.lower?(upgrade, "websocket") and
      String.contains?(HeaderUtils.lower_value(conn), "upgrade")
  end

  # Match BFF's `websocket_upgrade?/1` (lines 290-298): a request only
  # counts as a real WS upgrade when it carries ALL four preconditions —
  # `Upgrade: websocket` + `Connection: upgrade` + `Sec-WebSocket-Key` +
  # `Sec-WebSocket-Version`. Without all four, the request is forwarded
  # as plain HTTP (the upstream may then 200 the partial-upgrade request
  # as a regular GET, which several `websocket_protocol_test.exs` cases
  # exercise).
  defp has_ws_handshake_headers?(headers) do
    Enum.any?(headers, fn {k, _} ->
      HeaderUtils.lower?(to_string(k), "sec-websocket-key")
    end) and
      Enum.any?(headers, fn {k, _} ->
        HeaderUtils.lower?(to_string(k), "sec-websocket-version")
      end)
  end

  defp parse_request_line(line) do
    case String.split(line, " ", parts: 3) do
      [method, target, "HTTP/" <> v] ->
        # CR/LF can't appear here (the line was already split on CRLF), but a
        # NUL survives line parsing into method/target and — on the H1->H2
        # bridge — into the `:method`/`:path` pseudo-headers → HPACK → a strict
        # upstream answers GOAWAY(PROTOCOL_ERROR), tearing down the shared
        # holder for every tenant. Reject it at the boundary (→ 400 + close).
        if String.contains?(method, <<0>>) or String.contains?(target, <<0>>) do
          {:error, :invalid_request_line}
        else
          {:ok, method, target, "HTTP/" <> v}
        end

      _ ->
        {:error, :invalid_request_line}
    end
  end

  defdelegate parse_headers(bin), to: Http1Head

  ## ── upstream target derivation ────────────────────────────────────────

  defp upstream_target(target, host_header, inbound_transport) do
    # When the Host header (or absolute target) carries no explicit port, the
    # default MUST track the inbound transport: a `wss`/`https` inbound implies
    # the 443 origin, not 80. Defaulting to 80 made `WebSocketUpgrade` do a TLS
    # connect against the plaintext port → 10s connect timeout → 502 (the h2
    # page path resolves 443 via `:authority`, so only the h1/WS path hit this).
    default_port = default_port_for_transport(inbound_transport)

    if String.starts_with?(target, "http://") or String.starts_with?(target, "https://") do
      # Absolute-form (proxy-style request line).
      case absolute_authority(target) do
        {:ok, host, port, _rest} ->
          {host, port || default_port_for_uri(target)}

        %URI{host: host, port: port} when is_binary(host) ->
          {host, port || default_port_for_uri(target)}

        _ ->
          host_from_value(host_header, default_port)
      end
    else
      host_from_value(host_header, default_port)
    end
  end

  # The authority of an absolute-form target: a plain `host[:port]`, nearly
  # every one, without the two regexes of `URI.parse/1`; any other form
  # (userinfo, an IPv6 literal, an empty host) as `URI.parse/1` reads it.
  defp absolute_authority("http://" <> rest = target), do: absolute_authority(rest, target)
  defp absolute_authority("https://" <> rest = target), do: absolute_authority(rest, target)

  defp absolute_authority(rest, target) do
    with :error <- H1Grammar.plain_authority(rest), do: URI.parse(target)
  end

  defp host_from_value(nil, _default_port), do: {"", 0}

  # IPv6 literal Host (RFC 7230 §5.4 / RFC 3986 §3.2.2): `[::1]` or `[::1]:8080`.
  # Split on the closing bracket so the colons inside the address aren't read as
  # the host:port separator (the old `:binary.split(_, ":")` turned `[::1]:8080`
  # into `{"[", ":1]:8080"}`). The brackets are stripped because `host` is fed to
  # `:gen_tcp.connect(String.to_charlist(host), ...)`, which resolves the bare
  # literal `~c"::1"` but not `~c"[::1]"`.
  defp host_from_value("[" <> _ = host_value, default_port) do
    case :binary.split(host_value, "]") do
      [bracketed, rest] ->
        host = String.trim_leading(bracketed, "[")
        {host, port_from_suffix(rest, default_port)}

      _ ->
        # Unterminated bracket — malformed; fall back to the raw value.
        {host_value, default_port}
    end
  end

  defp host_from_value(host_value, default_port) do
    case :binary.split(host_value, HeaderUtils.colon()) do
      # A port that is not digits alone was refused at parse
      # (`H1Grammar.valid_authority_port?/1`); an empty one is the default.
      [h, p] ->
        case Integer.parse(p) do
          {n, ""} -> {h, n}
          _ -> {h, default_port}
        end

      [h] ->
        {h, default_port}
    end
  end

  # Parse the part after the IPv6 `]`: either empty (no port) or `:<port>`.
  defp port_from_suffix(":" <> port_str, default_port) do
    case Integer.parse(port_str) do
      {n, ""} -> n
      _ -> default_port
    end
  end

  defp port_from_suffix(_, default_port), do: default_port

  defp default_port_for_transport(:tls), do: 443
  defp default_port_for_transport(_), do: 80

  defp default_port_for_uri("https://" <> _), do: 443
  defp default_port_for_uri(_), do: 80

  # Pick the effective upstream scheme for this request. Absolute-URI
  # proxy-form requests carry their own scheme — honor it. Otherwise fall
  # back to the connection-level default derived at `init_state/2`.
  #
  # Feature 026: in reverse mode the site's fixed upstream scheme is the
  # baseline (already resolved into `state.upstream_scheme` at init) — an
  # absolute-form target's scheme must NOT override it (the ingress only
  # lets through absolute-form requests naming the site's own hostname,
  # and the origin dial is fixed by site config). A rule-rewritten scheme
  # still wins, matching forward-path semantics.
  defp upstream_scheme_for(state, parsed) do
    case Map.get(state, :reverse) do
      %{fixed_upstream: %{scheme: fixed_scheme}} ->
        Map.get(parsed, :rewritten_scheme) || fixed_scheme

      _ ->
        forward_upstream_scheme_for(state, parsed)
    end
  end

  defp forward_upstream_scheme_for(state, parsed) do
    case parsed.target do
      "https://" <> _ ->
        :https

      "http://" <> _ ->
        :http

      # A `rewrite_host`/`rewrite_url` rule may have changed the upstream
      # scheme (e.g. an inbound-TLS request rewritten to a plaintext
      # `localhost:8110` upstream). Honor it over the inbound-derived default.
      # `:absolute_scheme` preserves the client's explicitly-requested scheme
      # from an absolute-form target after a rule collapsed it to origin-form.
      _ ->
        Map.get(parsed, :rewritten_scheme) || Map.get(parsed, :absolute_scheme) ||
          state.upstream_scheme
    end
  end

  ## ── Feature 026 (T022/T023): reverse-proxy mode ───────────────────────
  #
  # `state.reverse` (nil on the forward path) carries the matched site's
  # config: `%{site_id:, fixed_upstream: %{scheme:, host:, port:} | nil,
  # host_header_policy: :preserve | :rewrite, forward_headers: boolean,
  # client_ip:}`. `fixed_upstream` is nil for an answer-only site, which
  # `forward/2` answers 404 unless a rule moved the target
  # (`serve_no_upstream/2`). Two seams:
  #
  #   * `apply_reverse_baseline/2` — the fixed upstream replaces the
  #     Host-derived (or absolute-form) target as the pool/dial target.
  #     Applied AFTER the rule engine + mock/test matching (top of
  #     `forward/2`; the WS/h2c handoffs apply it inline since no rules
  #     run there), so rules/mocks/tests match the CLIENT-FACING identity
  #     (site hostname) while the origin dial still lands on the site's
  #     fixed upstream. A `rewrite_host`/`rewrite_url` rule wins: when
  #     the rules moved `parsed.host/port` away from the parse-time
  #     original, the baseline no-ops and the rule target is dialed.
  #   * `reverse_upstream_headers_block/2` — Host rewrite + X-Forwarded-*
  #     injection on the raw wire bytes at send time. Every untouched byte
  #     (casing, order, values) is preserved; values are only ever replaced
  #     under the EXISTING key (project rule: never manipulate header case).

  defp apply_reverse_baseline(state, parsed) do
    case Map.get(state, :reverse) do
      %{fixed_upstream: %{host: host, port: port}} when is_binary(host) and is_integer(port) ->
        if reverse_pipeline_rewrote_target?(parsed) do
          parsed
        else
          %{parsed | host: host, port: port}
        end

      _ ->
        parsed
    end
  end

  # True when a `rewrite_host`/`rewrite_url` rule moved the upstream target
  # away from the client-facing identity captured at parse time (in reverse
  # mode `parsed.host/port` stay the originals until `apply_reverse_baseline/2`
  # runs, so any divergence can only come from `apply_upstream_target_rewrite/3`).
  # Rule rewrites win over the site's fixed upstream — matching forward-path
  # semantics. Callers without a parse-time original (no `:original_host`)
  # can't have run the rewrite path, so the baseline applies.
  defp reverse_pipeline_rewrote_target?(parsed) do
    case Map.get(parsed, :original_host) do
      nil ->
        false

      original_host ->
        parsed.host != original_host or parsed.port != Map.get(parsed, :original_port)
    end
  end

  # Reverse-mode wire header block for the upstream send. Identity when
  # `state.reverse` is nil. Header lines keep their exact original bytes
  # unless named by a policy below; obs-fold continuation lines (leading
  # SP/HT, RFC 7230 §3.2.4) never start a header and are passed through
  # untouched (a folded Host/X-Forwarded-* value keeps only its first
  # line's value on rewrite — obs-fold is deprecated and the parse layer
  # ignores continuations for routing already).
  defp reverse_upstream_headers_block(state, parsed) do
    case Map.get(state, :reverse) do
      %{fixed_upstream: fixed} = reverse ->
        # `headers_block` is `Name: value\r\n` lines plus the terminating
        # blank line (`...\r\n\r\n`). Split into header lines vs. the tail
        # (first empty split element onward) so appended lines land before
        # the terminator regardless of exact trailing shape.
        {header_lines, tail} =
          parsed.headers_block
          |> :binary.split(HeaderUtils.crlf(), [:global])
          |> Enum.split_while(&(&1 != ""))

        header_lines
        |> reverse_drop_shadowing_twins(parsed)
        |> reverse_apply_host_policy(reverse, fixed)
        |> reverse_apply_forwarded_headers(state, parsed, reverse)
        |> reverse_apply_trace_headers(parsed, reverse)
        |> reverse_put_correlation_id(state, parsed, reverse)
        |> Kernel.++(tail)
        |> Enum.join("\r\n")

      _ ->
        parsed.headers_block
    end
  end

  # `:rewrite` — replace the Host VALUE under the existing key (original
  # key bytes kept; RFC 7230 §5.4 duplicate-Host requests were already
  # rejected at parse, so at most one line matches). `:preserve` (and any
  # unknown value, fail-safe) — verbatim. Port is appended only when it
  # isn't the scheme default, mirroring what clients themselves send.
  # An answer-only site has no upstream name to write: a pipeline-moved
  # target keeps the Host the rules left.
  defp reverse_apply_host_policy(lines, _reverse, nil), do: lines

  defp reverse_apply_host_policy(lines, %{host_header_policy: :rewrite}, fixed) do
    new_value = reverse_host_value(fixed)

    case replace_header_line_value(lines, "host", fn _old -> new_value end) do
      {:replaced, lines} ->
        lines

      :not_found ->
        # No Host header on the wire (HTTP/1.0-style request that the
        # ingress routed by SNI/default). The rewrite policy asks for the
        # upstream's identity — inject it.
        lines ++ ["Host: " <> new_value]
    end
  end

  defp reverse_apply_host_policy(lines, _reverse, _fixed), do: lines

  @doc false
  def reverse_host_value(%{scheme: scheme, host: host, port: port}) do
    host = bracket_ipv6(host)
    if port == reverse_default_port(scheme), do: host, else: "#{host}:#{port}"
  end

  defp reverse_default_port(:https), do: 443
  defp reverse_default_port(_), do: 80

  # A header's `_` or `.` twin (`ReverseHeaders.shadowing_twins/1`) does not
  # reach a site's upstream beside the header: a step's
  # `X-Authenticated-Client` and a client's `X_Authenticated_Client` are one
  # variable to an upstream that maps headers CGI-style. `parsed.headers`
  # is the block's own list, so the common head costs one scan of its names
  # and its lines are not read.
  defp reverse_drop_shadowing_twins(lines, parsed) do
    case ReverseHeaders.shadowing_twins(parsed.headers) do
      [] -> lines
      twins -> Enum.reject(lines, &header_line_named?(&1, twins))
    end
  end

  # `forward_headers: true` — the proxy states the standard X-Forwarded-*
  # trio itself. What the client sent under those names is unauthenticated
  # and never reaches the upstream (the recording uses `reverse.client_ip`,
  # not the header):
  #
  #   * X-Forwarded-For   — the address the proxy saw, alone. The client's
  #     chain is not kept: appended to, its leftmost entries, the ones an
  #     origin reads as the client, were the client's own words.
  #   * X-Forwarded-Proto — the LISTENER transport ("https"/"http" from
  #     the inbound socket type, NOT the upstream scheme).
  #   * X-Forwarded-Host  — the ORIGINAL client Host value captured at
  #     parse time (before any Host rewrite).
  #
  # Each takes the first existing line of its name, key bytes kept, and
  # drops the later ones, else is appended. `Forwarded` and `X-Real-IP`
  # say the same things in other words and are dropped: the proxy writes
  # neither, so a copy that arrived could only be the client's. So are the
  # twins of the four `-` names (`X_Forwarded_For`, `X.Real.IP`:
  # `ReverseHeaders.forwarded_twin?/1`), which an upstream that maps headers
  # to CGI variables reads as the header itself.
  defp reverse_apply_forwarded_headers(lines, state, parsed, %{forward_headers: true} = reverse) do
    client_ip = Map.get(reverse, :client_ip) || state.client_ip
    proto = if state.inbound_transport == :tls, do: "https", else: "http"
    original_host = Map.get(parsed, :original_host_header)

    lines
    |> reverse_set_xff(client_ip)
    |> reverse_replace_or_append("x-forwarded-proto", "X-Forwarded-Proto", proto)
    |> reverse_set_forwarded_host(original_host)
    |> drop_header_lines("forwarded")
    |> drop_header_lines("x-real-ip")
    |> Enum.reject(&forwarded_twin_line?/1)
  end

  defp reverse_apply_forwarded_headers(lines, _state, _parsed, _reverse), do: lines

  # A line that starts a header (not an obs-fold continuation) whose name
  # is a twin of a forwarded header.
  defp forwarded_twin_line?(<<c, _::binary>> = line) when c != ?\s and c != ?\t do
    case :binary.split(line, HeaderUtils.colon()) do
      [raw_key, _raw_value] -> ReverseHeaders.forwarded_twin?(HeaderUtils.trim(raw_key))
      _ -> false
    end
  end

  defp forwarded_twin_line?(_line), do: false

  # The site's trace headers toward the upstream (`Proxy.ReverseHeaders`),
  # after the pipelines like the trio above: `traceparent` only when no
  # line of that name is left, `X-Request-Start` in place of the client's.
  defp reverse_apply_trace_headers(lines, parsed, reverse) do
    lines
    |> reverse_put_traceparent(parsed, reverse)
    |> reverse_put_request_start(parsed, reverse)
    |> drop_header_lines(Hops.header())
    |> Kernel.++(["Alternera-Hops: " <> Hops.outbound(Map.get(parsed, :alternera_hops, 0))])
  end

  defp reverse_put_traceparent(lines, parsed, %{send_traceparent: true}) do
    with id when is_binary(id) <- Map.get(parsed, :exchange_record_id),
         false <- Enum.any?(lines, &reverse_header_line_parts(&1, "traceparent")),
         {:ok, value} <- ReverseHeaders.traceparent(Map.get(parsed, :trace_id), id) do
      lines ++ ["traceparent: " <> value]
    else
      _ -> lines
    end
  end

  defp reverse_put_traceparent(lines, _parsed, _reverse), do: lines

  # The tenant's correlation header holding the exchange's id
  # (`Proxy.CorrelationHeader`), for a site that adds it, only when no line
  # of that name is left. A client's `_` or `.` twin of it goes, as in
  # `reverse_drop_shadowing_twins/2`.
  defp reverse_put_correlation_id(lines, state, parsed, reverse) do
    with {name, value} <-
           CorrelationHeader.added(reverse, state.tenant_id, Map.get(parsed, :exchange_record_id)),
         false <- Enum.any?(lines, &reverse_header_line_parts(&1, name)) do
      lines =
        case ReverseHeaders.twins_of(parsed.headers, name) do
          [] -> lines
          twins -> Enum.reject(lines, &header_line_named?(&1, twins))
        end

      lines ++ [name <> ": " <> value]
    else
      _ -> lines
    end
  end

  defp reverse_put_request_start(lines, %{arrived_at: %DateTime{} = at}, %{
         send_request_start: true
       }),
       do:
         reverse_replace_or_append(
           lines,
           "x-request-start",
           "X-Request-Start",
           ReverseHeaders.request_start(at)
         )

  defp reverse_put_request_start(lines, _parsed, _reverse), do: lines

  # The X-Forwarded-* trio of `reverse_apply_forwarded_headers/4` on the
  # H1→H2 bridge's header list, for a reverse site whose upstream speaks
  # HTTP/2: every client copy of the three, `Forwarded` and `X-Real-IP` is
  # dropped (names matched case-insensitively), with their `_` and `.`
  # twins, and the proxy's own values are added. HTTP/2 names are
  # lowercase, so are these.
  defp reverse_forwarded_header_list(headers, state, parsed, %{forward_headers: true} = reverse) do
    client_ip = Map.get(reverse, :client_ip) || state.client_ip
    proto = if state.inbound_transport == :tls, do: "https", else: "http"
    original_host = Map.get(parsed, :original_host_header)
    dropped = ~w(x-forwarded-for x-forwarded-proto x-forwarded-host forwarded x-real-ip)

    stated =
      for {name, value} <- [
            {"x-forwarded-for", client_ip},
            {"x-forwarded-proto", proto},
            {"x-forwarded-host", original_host}
          ],
          is_binary(value) and value != "",
          do: {name, value}

    Enum.reject(headers, fn {name, _value} ->
      HeaderUtils.lower_in?(name, dropped) or ReverseHeaders.forwarded_twin?(name)
    end) ++ stated
  end

  defp reverse_forwarded_header_list(headers, _state, _parsed, _reverse), do: headers

  # `reverse_drop_shadowing_twins/2` on the bridge's header list (lower-case
  # names), for any reverse site.
  defp reverse_twinless_header_list(headers, %{}) do
    case ReverseHeaders.shadowing_twins(headers) do
      [] -> headers
      twins -> Enum.reject(headers, fn {name, _value} -> name in twins end)
    end
  end

  defp reverse_twinless_header_list(headers, _reverse), do: headers

  # The same two on the H1→H2 bridge's header list (lowercased names), for
  # a reverse site whose upstream speaks HTTP/2.
  defp reverse_trace_header_list(headers, parsed, %{} = reverse) do
    headers =
      with true <- Map.get(reverse, :send_traceparent) == true,
           id when is_binary(id) <- Map.get(parsed, :exchange_record_id),
           false <- List.keymember?(headers, "traceparent", 0),
           {:ok, value} <- ReverseHeaders.traceparent(Map.get(parsed, :trace_id), id) do
        headers ++ [{"traceparent", value}]
      else
        _ -> headers
      end

    headers =
      case {reverse, Map.get(parsed, :arrived_at)} do
        {%{send_request_start: true}, %DateTime{} = at} ->
          Enum.reject(headers, &match?({"x-request-start", _}, &1)) ++
            [{"x-request-start", ReverseHeaders.request_start(at)}]

        _ ->
          headers
      end

    # The round count toward the upstream (`Proxy.Hops`, F14).
    Hops.put(headers, Map.get(parsed, :alternera_hops, 0))
  end

  defp reverse_trace_header_list(headers, _parsed, _reverse), do: headers

  # `reverse_put_correlation_id/4` on the bridge's header list.
  defp reverse_correlation_header_list(headers, state, parsed) do
    with {name, _value} = header <-
           CorrelationHeader.added(
             Map.get(state, :reverse),
             state.tenant_id,
             Map.get(parsed, :exchange_record_id)
           ),
         false <- Enum.any?(headers, fn {key, _value} -> HeaderUtils.lower?(key, name) end) do
      twins = ReverseHeaders.twins_of(headers, name)
      Enum.reject(headers, fn {key, _value} -> key in twins end) ++ [header]
    else
      _ -> headers
    end
  end

  defp reverse_set_xff(lines, client_ip) when is_binary(client_ip) and client_ip != "",
    do: reverse_replace_or_append(lines, "x-forwarded-for", "X-Forwarded-For", client_ip)

  # No address to state: the client's chain is dropped all the same.
  defp reverse_set_xff(lines, _client_ip), do: drop_header_lines(lines, "x-forwarded-for")

  # No Host to state (an HTTP/1.0 request routed without one): the client's
  # X-Forwarded-Host is dropped all the same.
  defp reverse_set_forwarded_host(lines, host) when is_binary(host) and host != "",
    do: reverse_replace_or_append(lines, "x-forwarded-host", "X-Forwarded-Host", host)

  defp reverse_set_forwarded_host(lines, _host), do: drop_header_lines(lines, "x-forwarded-host")

  defp drop_header_lines(lines, lname),
    do: Enum.reject(lines, &reverse_header_line_parts(&1, lname))

  defp reverse_replace_or_append(lines, _lname, _canonical, value)
       when not is_binary(value) or value == "" do
    lines
  end

  # The first line of that name keeps its key bytes and takes the value;
  # every later line of that name is dropped. A client's copies are
  # unauthenticated, and one left behind reaches the upstream beside ours.
  defp reverse_replace_or_append(lines, lname, canonical, value) do
    case replace_header_line_value(lines, lname, fn _old -> value end) do
      {:replaced, lines} -> drop_later_header_lines(lines, lname)
      :not_found -> lines ++ [canonical <> ": " <> value]
    end
  end

  defp drop_later_header_lines(lines, lname) do
    {kept, _seen?} =
      Enum.reduce(lines, {[], false}, fn line, {acc, seen?} ->
        case {reverse_header_line_parts(line, lname), seen?} do
          {nil, _} -> {[line | acc], seen?}
          {_parts, false} -> {[line | acc], true}
          {_parts, true} -> {acc, true}
        end
      end)

    Enum.reverse(kept)
  end

  # Replace the VALUE of the first line whose header name matches `lname`
  # (case-insensitive), keeping the original key bytes exactly as sent.
  # Returns `{:replaced, lines}` or `:not_found`. Lines starting with
  # SP/HT are obs-fold continuations, never a header start.
  # RFC 9112 §3.2.2, the proxy clause: "When a proxy receives a request with an
  # absolute-form of request-target, the proxy MUST ignore the received Host
  # header field (if any) and instead REPLACE it with the host information of
  # the request-target."
  #
  # `upstream_target/3` already implements the "ignore" half — routing takes the
  # target's authority and disregards Host (N2, and correct). This is the
  # "replace" half, which was missing.
  #
  # It matters because `upstream_request_line/4` rewrites the absolute-form
  # request line to origin-form before the send. Once the authority leaves the
  # request line, the Host header is the ONLY authority the origin sees — and an
  # unreconciled one names a host we did not dial, which is vhost selection and
  # cache-key poisoning on the origin. On the H1→H2 bridge the same value becomes
  # `:authority`, which in H2 IS the routing authority (there is no separate Host
  # field), so the upstream sees an authority contradicting the connection it
  # arrived on. Having stripped the authoritative half ourselves, relaying a
  # contradicting one is exactly the "cannot faithfully represent" case the
  # forward door refuses elsewhere.
  #
  # The predicate is `original_target`, NOT `target`: `build_request_target/2`
  # collapses an absolute-form target to origin-form on ANY rule match, even a
  # header-only one, so a `target`-based test would silently stop firing as soon
  # as a tenant had a rule. The VALUE comes from the final `parsed.host`/`port`,
  # so a `rewrite_host`/`rewrite_url` rule's target still wins over the client's
  # original authority.
  #
  # Both representations are updated because the two paths read different ones:
  # the H1→H2 bridge takes `parsed.headers`, the pooled H1 send takes
  # `parsed.headers_block`. A request with no Host at all (absolute-form
  # HTTP/1.0) is left alone rather than injected into — the bridge already
  # supplies the dialled authority via its `authority_fallback`, and HTTP/1.1
  # clients using absolute-form must send Host anyway.
  #
  # Scope: the two forwarding paths. The WebSocket and h2c handoffs dispatch
  # before forwarding and are not covered here.
  defp reconcile_absolute_form_host(state, parsed) do
    original_target = Map.get(parsed, :original_target) || parsed.target

    # Forward door only. RFC 9112 §3.2.2's replace clause addresses the proxy
    # role, where the request-target IS the dial target. In reverse mode the
    # dial target comes from the site's fixed upstream and the Host the origin
    # sees is the site's `host_header_policy` — an explicit operator choice.
    # Reconciling here ran BEFORE `reverse_upstream_headers_block/2` and wrote
    # straight into `headers_block`, so a site configured `:preserve` had the
    # client's Host replaced anyway, silently overriding its own policy.
    if is_nil(Map.get(state, :reverse)) and absolute_target_scheme(original_target) do
      authority =
        authority_header_value(
          upstream_scheme_for(state, parsed),
          parsed.host,
          parsed.port
        )

      %{
        parsed
        | headers: replace_host_in_headers(parsed.headers, authority),
          headers_block: replace_host_in_block(parsed.headers_block, authority)
      }
    else
      parsed
    end
  end

  # Port elided when it is the scheme default, matching both what clients send
  # and `reverse_host_value/1` on the reverse path.
  #
  # An IPv6 literal is re-bracketed: `URI.parse/1` returns the address without
  # its brackets, so interpolating it directly produced `::1:8080`, which is
  # invalid per RFC 3986 §3.2.2 and which `host_from_value/2` on the next hop
  # re-reads as an empty host. `host_from_value/2` already handles the
  # bracketed form on the way in; this is the matching half on the way out.
  defp authority_header_value(scheme, host, port) do
    host = bracket_ipv6(host)
    if port == reverse_default_port(scheme), do: host, else: "#{host}:#{port}"
  end

  defp bracket_ipv6(host) when is_binary(host) do
    if String.contains?(host, ":") and not String.starts_with?(host, "["),
      do: "[" <> host <> "]",
      else: host
  end

  defp bracket_ipv6(host), do: host

  # Parsed-list names are lowercased by `parse_headers/1`, and a duplicate Host
  # was already rejected at parse (`duplicate_host?/1`), so at most one matches.
  defp replace_host_in_headers(headers, authority) do
    Enum.map(headers, fn
      {"host", _old} -> {"host", authority}
      other -> other
    end)
  end

  # Same block shape as `reverse_upstream_headers_block/2`: split off the
  # terminating blank line so the rejoin keeps the exact trailing bytes, and
  # replace the value under the EXISTING key so the header's original casing
  # survives (project rule: never manipulate header case).
  defp replace_host_in_block(headers_block, authority) do
    {header_lines, tail} =
      headers_block
      |> :binary.split(HeaderUtils.crlf(), [:global])
      |> Enum.split_while(&(&1 != ""))

    case replace_header_line_value(header_lines, "host", fn _old -> authority end) do
      {:replaced, lines} -> Enum.join(lines ++ tail, "\r\n")
      :not_found -> headers_block
    end
  end

  defp replace_header_line_value(lines, lname, value_fun) do
    do_replace_header_line_value(lines, lname, value_fun, [])
  end

  defp do_replace_header_line_value([], _lname, _value_fun, _acc), do: :not_found

  defp do_replace_header_line_value([line | rest], lname, value_fun, acc) do
    case reverse_header_line_parts(line, lname) do
      {raw_key, old_value} ->
        {:replaced, Enum.reverse(acc, [raw_key <> ": " <> value_fun.(old_value) | rest])}

      nil ->
        do_replace_header_line_value(rest, lname, value_fun, [line | acc])
    end
  end

  # `{raw_key_bytes, trimmed_value}` when `line` starts a header named
  # `lname` (case-insensitive); nil otherwise.
  defp reverse_header_line_parts(<<c, _::binary>> = line, lname) when c != ?\s and c != ?\t do
    case :binary.split(line, HeaderUtils.colon()) do
      [raw_key, raw_value] ->
        if HeaderUtils.lower?(HeaderUtils.trim(raw_key), lname) do
          {raw_key, HeaderUtils.trim(raw_value)}
        end

      _ ->
        nil
    end
  end

  defp reverse_header_line_parts(_line, _lname), do: nil

  ## ── forward one request/response ──────────────────────────────────────

  ## ── T058: h2c upgrade dispatch ────────────────────────────────────────
  #
  # `H2cUpgrade.execute_upgrade/5` sends 101, reads the preface, injects
  # the originating request as stream 1, and hands the socket to
  # `H2HolderCodec.handle_connection` — that codec then runs the
  # connection until close. We return `:hijacked` so the outer
  # `handle_connection` doesn't double-close the socket.

  defp handoff_to_h2c_upgrade(state, parsed) do
    case gather_h2c_upgrade_body(state, parsed) do
      {:ok, state, pending_body} ->
        do_handoff_to_h2c_upgrade(state, parsed, pending_body)

      {:error, reason} ->
        Logger.warning("[H1PoolForwarder] h2c upgrade body gather failed: #{inspect(reason)}")
        # Pre-101: the upgrade response hasn't been sent, so a real H1 502
        # can (and now does) reach the client — previously the connection
        # just closed while the recorded row claimed a 502 was served.
        failure_body = h2c_gather_failure_body(reason)

        emit_failure_recording(state, parsed, start_recording(state, parsed), 502, failure_body,
          termination: reason,
          termination_phase: :request_body
        )

        send_error_safe(state, 502, failure_body)
        :ok
    end
  end

  defp h2c_gather_failure_body(:h2c_body_too_large),
    do: "h2c upgrade refused - request body exceeds the buffering cap"

  defp h2c_gather_failure_body(:h2c_chunked_body_unsupported),
    do: "h2c upgrade refused - chunked request body is not supported"

  defp h2c_gather_failure_body(_reason),
    do: "h2c upgrade failed - could not read the request body"

  # The ENTIRE request body must be drained off the inbound socket and framed as
  # stream-1 DATA before handoff: after `execute_upgrade` hands the socket to
  # `H2HolderCodec`, any leftover body bytes are read as H2 frames → a
  # connection-corrupting PROTOCOL_ERROR. A body-bearing h2c upgrade is legal
  # (RFC 7540 §3.2), and the body need not have fully arrived in `recv_buffer`.
  defp gather_h2c_upgrade_body(state, %{body_mode: :none}), do: {:ok, state, <<>>}

  defp gather_h2c_upgrade_body(state, %{body_mode: :content_length, content_length: n}) do
    # Bound the fully-buffered upgrade body: `read_n_raw` reads exactly the
    # declared Content-Length into memory before handoff, so an attacker
    # advertising `Content-Length: 2_000_000_000` with a slow trickle would
    # buffer gigabytes (or OOM). Cap at the tenant's inspection-buffer limit,
    # mirroring `body_within_cap?/2`. h2c upgrade requests carry a
    # small body or none in practice.
    cap = inspection_buf_cap(state)

    if n > cap do
      Logger.warning("[H1PoolForwarder] h2c upgrade body #{n} exceeds cap #{cap}; refusing (502)")

      {:error, :h2c_body_too_large}
    else
      # `read_n_raw` reads exactly `n` bytes (recv_buffer first, then socket) and
      # leaves any pipelined bytes after the body untouched in recv_buffer.
      # This is a body loop like any other, so it starts its own floor: on a
      # keep-alive connection the state still carries the PREVIOUS request's
      # floor, and reading under that one refused the upgrade body outright
      # once the earlier body had finished more than one idle window ago.
      case read_n_raw(start_body_floor(state), n, []) do
        {:ok, state, raw} -> {:ok, state, raw}
        {:error, reason, _state, _partial} -> {:error, reason}
      end
    end
  end

  defp gather_h2c_upgrade_body(_state, %{body_mode: :chunked}) do
    # Chunked pre-upgrade bodies need decode → re-frame before they can become
    # stream-1 DATA (a deferred follow-up). Refuse rather than leave undrained
    # chunked bytes in the socket for the codec to misparse.
    {:error, :h2c_chunked_body_unsupported}
  end

  defp do_handoff_to_h2c_upgrade(state, parsed, pending_body) do
    parsed_for_upgrade = %{
      method: parsed.method,
      path: parsed.target,
      headers: parsed.headers
    }

    case H2cUpgrade.execute_upgrade(
           state.inbound_socket,
           parsed_for_upgrade,
           pending_body,
           state.tenant_id,
           upstream_scheme: state.upstream_scheme,
           client_ip: state.client_ip,
           inbound_connection_id: state.inbound_connection_id,
           auth_info: state.auth_info
         ) do
      {:error, reason} ->
        Logger.warning("[H1PoolForwarder] h2c upgrade failed: #{inspect(reason)}")
        # Record the failed upgrade so it's visible in the monitor, matching
        # the other early-exit failure paths in forward/2. No H1 error can be
        # sent here — the 101 already went out (or its send itself failed),
        # so the client sees a bare close; the row says so instead of
        # claiming a 502 response was served.
        failure_body =
          "h2c upgrade failed (#{inspect(reason)}) - connection closed " <>
            "without an HTTP response"

        emit_failure_recording(state, parsed, start_recording(state, parsed), 502, failure_body,
          termination: reason
        )

        # `execute_upgrade` does NOT close inbound on failure, so return `:ok`
        # and let `handle_connection/2`'s cleanup close it (mirrors the
        # WebSocket sibling `handoff_to_legacy_for_ws/2`). Returning `:hijacked`
        # here would skip the close — on the CONNECT-MITM TLS path that leaks
        # the inbound SSL socket and the tenant connection slot.
        :ok

      _ ->
        # Success: socket ownership has transferred to the holder codec, so
        # the H1 forwarder must NOT close it.
        :hijacked
    end
  end

  defp forward(state, parsed) do
    # Feature 026: resolve the reverse-mode DIAL target now — the rule
    # engine and mock/test matching already ran against the client-facing
    # identity, so if no rule moved the target, the site's fixed upstream
    # becomes the dial target from here on (bridge, pool acquire, 502
    # bodies, telemetry all see the final target). No-op on the forward
    # path and after a rule rewrite.
    parsed = apply_reverse_baseline(state, parsed)

    cond do
      no_upstream?(state, parsed) -> serve_no_upstream(state, parsed)
      parsed.host == "" -> refuse_empty_host(state)
      refusal = simulation_refusal(state, parsed) -> serve_local_refusal(state, parsed, refusal)
      true -> forward_with_bridge_decision(state, parsed)
    end
  end

  # Whether a simulated request may go to the host it ended up at
  # (`Simulated.await_dial/4`, which waits here while the host's highest rate
  # is reached): nil when it may, and for ordinary traffic. This is the one
  # way out of the forwarder, for a WebSocket handshake too.
  defp simulation_refusal(state, parsed) do
    case Simulated.await_dial(state.auth_info, parsed.method, parsed.host, parsed.port) do
      :ok -> nil
      {:refuse, {reason, text}} -> {502, text <> "\n", reason}
    end
  end

  # An answer-only reverse site (`fixed_upstream: nil`) and a request that
  # no pipeline, mock or test answered and no `rewrite_host`/`rewrite_url`
  # moved to another host or port: there is nothing to dial. A rewrite of
  # the path alone is not a move; dialing it would send the request to the
  # site's own hostname, which is this proxy.
  defp no_upstream?(%{reverse: %{fixed_upstream: nil}}, parsed),
    do: not reverse_pipeline_rewrote_target?(parsed)

  defp no_upstream?(%{forward_call: %{no_site: true}}, parsed),
    do: not reverse_pipeline_rewrote_target?(parsed)

  defp no_upstream?(_state, _parsed), do: false

  # The proxy's own 404 for `no_upstream?/2`, served the way a pipeline
  # answer is: the request body is drained (or was read already, by body
  # matching or a body step) so the connection can stay open for the
  # client's next request, as API clients expect. A drain that fails is
  # answered 400 and closed, as for a pipeline answer. Recorded as
  # `proxy_refused` / `no_upstream`, with no outbound connection. After
  # does not run: no pipeline answered.
  defp serve_no_upstream(state, parsed) do
    Logger.info(
      "[H1PoolForwarder] no pipeline answered #{parsed.method} #{LogSafe.url(recorded_path(parsed))} " <>
        "on answer-only reverse site #{inspect(reverse_site_id(state))}: 404"
    )

    serve_local_refusal(state, parsed, {404, @no_upstream_body, :no_upstream})
  end

  # An answer of the proxy's own in the place of a dial: `{status, body,
  # reason}`, recorded as `proxy_refused` with that reason.
  defp serve_local_refusal(state, parsed, refusal) do
    {acc, state, drain_outcome} =
      case parsed do
        %{prebuffered_body: raw_body} ->
          acc =
            state
            |> start_mock_recording(parsed)
            |> capture_request_body(
              recordable_request_body(parsed, raw_body),
              Map.get(parsed, :body_received_mono)
            )

          {acc, state, :complete}

        _ ->
          drain_request_body_for_mock(state, parsed)
      end

    if drain_outcome == :refused do
      emit_failure_recording(state, parsed, acc, 400, nil, termination_phase: :request_body)
      send_error_safe(state, 400)
      {:ok, :close, state}
    else
      keep_alive? = parsed.keep_alive? and drain_outcome == :complete
      answer_local_refusal(state, parsed, acc, refusal, keep_alive?)
    end
  end

  defp answer_local_refusal(state, parsed, acc, {status, body, reason}, keep_alive?) do
    headers = [{"content-type", "text/plain; charset=utf-8"}]
    wire_body = if answer_has_body?(parsed.method, status), do: body, else: <<>>
    bytes = build_mock_response_bytes(parsed, status, headers, wire_body, keep_alive?)
    sent = send_inbound(state, bytes)

    acc =
      acc
      |> Recording.capture_response_headers([{":status", Integer.to_string(status)} | headers])
      |> Recording.put_response_sent_headers(
        mock_sent_headers(parsed, status, wire_body, keep_alive?)
      )
      |> Recording.capture_response_data(wire_body)

    # The head is synthesized: say so, as `emit_failure_recording/6` does, or
    # the captured head reads as a refusal in the response body.
    emit_failure_recording_with_status(state, parsed, acc, {:proxy_refused, reason},
      termination_phase: :awaiting_response_head
    )

    case sent do
      :ok when keep_alive? ->
        {:ok, :keep_alive, state}

      :ok ->
        {:ok, :close, state}

      {:error, error} ->
        Logger.warning("[H1PoolForwarder] #{reason} #{status} send failed: #{inspect(error)}")
        {:ok, :close, state}
    end
  end

  # The 401 of a reverse site that signs clients in, for a request whose key
  # is missing or does not sign in. Answered before anything else runs: no
  # pipeline, mock or upstream. A request without a body keeps the
  # connection open; one with a body is answered and closed, its body
  # unread, so a client that has not signed in cannot make the proxy read an
  # upload (and an `Expect: 100-continue` is never told to send it).
  # Recorded as `proxy_refused` / `unauthenticated`.
  defp serve_unauthenticated(state, parsed, detail) do
    site_id = state.reverse.site_id

    Logger.warning(
      "[H1PoolForwarder] reverse request not signed in: #{detail} " <>
        "(tenant=#{inspect(state.tenant_id)} site=#{inspect(site_id)} " <>
        "client=#{inspect(state.client_ip)}) -> 401"
    )

    headers = [{"www-authenticate", ReverseSignIn.www_authenticate(state.reverse)}]
    serve_sign_in_refusal(state, parsed, 401, headers, @unauthenticated_body, :unauthenticated)
  end

  # The 403 of a reverse site to a client that signed in from an address
  # outside its client's allowed networks (`Proxy.ClientNetworks`).
  # The credential was right, so nothing is counted against the address.
  # Recorded as `proxy_refused` / `source_not_allowed`.
  defp serve_source_not_allowed(state, parsed, detail) do
    Logger.warning(
      "[H1PoolForwarder] reverse request refused: #{detail} " <>
        "(tenant=#{inspect(state.tenant_id)} site=#{inspect(state.reverse.site_id)} " <>
        "client=#{inspect(state.client_ip)}) -> 403"
    )

    serve_sign_in_refusal(
      state,
      parsed,
      403,
      [],
      @source_not_allowed_body,
      :source_not_allowed
    )
  end

  # F14. A request that has been round the proxy `Hops.limit/0` times: a
  # site whose upstream is the node's own public name or address (which
  # `SelfLoopGuard` cannot see) is stopped here, at the first round that
  # carries the limit, rather than when pools and timeouts run out.
  # Recorded as `proxy_refused` / `loop_detected`.
  defp serve_loop_detected(state, parsed, hops) do
    Logger.warning(
      "[H1PoolForwarder] reverse request refused: it has passed through the proxy " <>
        "#{hops} times (tenant=#{inspect(state.tenant_id)} " <>
        "site=#{inspect(state.reverse.site_id)} client=#{inspect(state.client_ip)}) -> 508"
    )

    serve_sign_in_refusal(state, parsed, 508, [], @loop_detected_body, :loop_detected)
  end

  # A simulation run's login on a request that is none of the run's
  # (`Simulated.outside_run?/2`): 403, recorded as `proxy_refused` /
  # `simulation_login`.
  defp serve_outside_run(state, parsed) do
    Logger.warning(
      "[H1PoolForwarder] request refused: it came in on the login of simulation run " <>
        "#{state.auth_info.run_login} and is none of the run's " <>
        "(tenant=#{inspect(state.tenant_id)} client=#{inspect(state.client_ip)}) -> 403"
    )

    serve_sign_in_refusal(state, parsed, 403, [], @outside_run_body, :simulation_login)
  end

  # The 429 of a reverse site that signs clients in, for a request from an
  # address `AuthRateLimiter` blocked at the site after too many credentials
  # that did not sign in, with `Retry-After` until the block ends. Answered
  # as the 401 is, to a request whose credential does not sign in either
  # (`ReverseSignIn.check_blocked/3`). Not logged per request: the
  # limiter logs the block once, and a guesser sends many. Recorded as
  # `proxy_refused` / `sign_in_blocked`.
  defp serve_sign_in_blocked(state, parsed, limiter_key) do
    retry_after_s = max(div(AuthRateLimiter.blocked_for_ms(limiter_key) + 999, 1000), 1)
    headers = [{"retry-after", Integer.to_string(retry_after_s)}]
    serve_sign_in_refusal(state, parsed, 429, headers, @sign_in_blocked_body, :sign_in_blocked)
  end

  # The 429 of a client over its usage plan (`Proxy.ClientLimits`), with
  # `Retry-After` and the RateLimit fields whatever the site's
  # `rate_limit_fields`: a refused caller needs to know when to come back.
  # Answered as the sign-in refusals are, before any pipeline; logged at
  # debug only, since a client over its rate sends many. Recorded as
  # `proxy_refused` / `rate_limited` or `quota_exceeded`.
  defp serve_client_limited(state, parsed, reason, fields) do
    Logger.debug(
      "[H1PoolForwarder] #{reason} (tenant=#{inspect(state.tenant_id)} " <>
        "site=#{inspect(get_in(state, [:reverse, :site_id]))}) -> 429"
    )

    serve_sign_in_refusal(state, parsed, 429, fields, @sign_in_blocked_body, reason)
  end

  # The 403, 429 or 503 of a call whose `Alternera-Draft` header was not
  # accepted. The client reads only that; why is logged and recorded.
  defp serve_draft_refused(state, parsed, refusal) do
    Logger.warning(
      "[H1PoolForwarder] draft call refused: #{refusal.reason} " <>
        "(tenant=#{inspect(state.tenant_id)} site=#{inspect(reverse_site_id(state))} " <>
        "client=#{inspect(state.client_ip)}) -> #{refusal.status}"
    )

    serve_sign_in_refusal(
      %{state | auth_info: DraftCall.put_refusal(state.auth_info, refusal.reason)},
      parsed,
      refusal.status,
      refusal.headers,
      refusal.text,
      :draft_not_accepted
    )
  end

  defp serve_sign_in_refusal(state, parsed, status, extra_headers, body, reason) do
    keep_alive? = parsed.keep_alive? and not request_has_body?(parsed)

    parsed =
      put_request_head(parsed, ReverseSignIn.strip_credentials(state.reverse, parsed.headers))

    headers = extra_headers ++ [{"content-type", "text/plain; charset=utf-8"}]
    wire_body = if answer_has_body?(parsed.method, status), do: body, else: <<>>
    bytes = build_mock_response_bytes(parsed, status, headers, wire_body, keep_alive?)
    sent = send_inbound(state, bytes)

    acc =
      state
      |> start_mock_recording(parsed)
      |> Recording.capture_response_headers([{":status", Integer.to_string(status)} | headers])
      |> Recording.put_response_sent_headers(
        mock_sent_headers(parsed, status, wire_body, keep_alive?)
      )
      |> Recording.capture_response_data(wire_body)

    emit_failure_recording_with_status(state, parsed, acc, {:proxy_refused, reason},
      termination_phase: :awaiting_response_head
    )

    # Answered here, not in `forward/2`, so the connection is looped (or
    # ended) here as `forward_transformed/2` does for a forwarded request.
    incr_counter(state, @ctr_requests, 1)

    case sent do
      :ok when keep_alive? ->
        loop(state)

      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("[H1PoolForwarder] #{status} send failed: #{inspect(reason)}")
        :ok
    end
  end

  # A request with no framing header has no body; one with
  # `Content-Length: 0` has an empty one (`body_mode` is `:none` for both,
  # since nothing is read or forwarded).
  defp declares_empty_body?(parsed),
    do: parsed.body_mode == :none and request_header(parsed, "content-length") != nil

  defp request_has_body?(%{body_mode: :none}), do: false
  defp request_has_body?(%{body_mode: :content_length, content_length: 0}), do: false
  defp request_has_body?(_parsed), do: true

  defp refuse_empty_host(state) do
    case send_error(state, 400) do
      {:error, reason} ->
        Logger.error("[H1PoolForwarder] failed to send 400 (empty host): #{inspect(reason)}")

      _ ->
        :ok
    end

    {:ok, :close, state}
  end

  # A plugin's own call to a name it claims (`ForwardCall`'s `upstream:`)
  # speaks the protocol the plugin's processes speak and no other: the
  # tenant's outbound settings and a Configuration step's preference are
  # about upstreams, and would only fail the call.
  defp forward_with_bridge_decision(state, parsed) do
    case reserved_target(state, parsed) do
      %{http2?: http2?} ->
        outbound_protocol = resolve_outbound_protocol(state, parsed, http2?)
        claim_and_forward(state, parsed, :auto, http2?, outbound_protocol)

      nil ->
        decide_bridge(state, parsed)
    end
  end

  defp decide_bridge(state, parsed) do
    bridge_setting = bridge_h1_to_h2_setting(state.tenant_id)

    # Would the bridge be the selected path for this request? These are
    # the auto-engage conditions (#2/#3 in the dispatch comment below):
    # the operator prefers H2 outbound (a matched rule's
    # `protocol_preference` override replaces the tenant setting for this
    # request), or the allowed-outbound list excludes H1 so only the
    # bridge can serve.
    bridge_required? = bridge_required?(state, parsed)

    # T110: :disabled → refuse the H1→H2 bridge without even attempting
    # upstream — but ONLY when the bridge would actually be the selected
    # path. Plain H1→H1 traffic must proceed normally for a :disabled
    # tenant (a blanket `bridge_setting == :disabled` refusal here used
    # to 403 EVERY H1 request for such tenants). Note the dispatch gate
    # in HttpProxyServer lets h2c-only-outbound tenants through to this
    # forwarder expecting the bridge — `h1_outbound_disallowed?` makes
    # `bridge_required?` true for those, so they still get refused.
    if bridge_setting == :disabled and bridge_required? do
      refuse_disabled_bridge(state, parsed)
    else
      # When bridge_setting == :disabled we only reach here with
      # `bridge_required?` false (the refusal branch above caught the
      # rest), so `bridging?` correctly evaluates false and the plain
      # H1→H1 pool path serves the request.
      bridging? = bridge_setting == :force_on or bridge_required?
      outbound_protocol = resolve_outbound_protocol(state, parsed, bridging?)
      dispatch_after_policy(state, parsed, bridge_setting, bridging?, outbound_protocol)
    end
  end

  defp bridge_required?(state, parsed),
    do: h2_outbound_preferred?(state, parsed) or h1_outbound_disallowed?(state.tenant_id)

  # Whether the request will go through the H1→H2 bridge
  # (`forward_with_bridge_decision/2`'s `bridging?`).
  defp bridging?(state, parsed) do
    case {reserved_target(state, parsed), bridge_h1_to_h2_setting(state.tenant_id)} do
      {%{http2?: http2?}, _setting} -> http2?
      {nil, :force_on} -> true
      {nil, :disabled} -> false
      {nil, :auto} -> bridge_required?(state, parsed)
    end
  end

  # T110/T111: bridge is required but the operator disabled it — refuse without
  # contacting upstream. :retry_on_h1 (bridge_refusal_action) has no meaning for
  # H1 inbound (no RST_STREAM mechanism), so warn and downgrade to :error.
  defp refuse_disabled_bridge(state, parsed) do
    refusal_action = tenant_setting(state.tenant_id, :bridge_refusal_action) || :error

    if refusal_action == :retry_on_h1 do
      Logger.warning(
        "[H1PoolForwarder] bridge_refusal_action: :retry_on_h1 is not applicable " <>
          "for H1 inbound connections (no RST_STREAM mechanism). " <>
          "Downgrading to :error (502 + close). tenant_id=#{inspect(state.tenant_id)}"
      )
    end

    outbound_protocol = resolve_outbound_protocol(state, parsed, true)

    emit_bridge_decided(state, parsed, outbound_protocol, {:refused, :bridge_not_allowed},
      setting_source: :tenant_flag
    )

    # FR-012: record the refused exchange so operators see a row in the
    # monitor, not just `[:bridge, :decided]` telemetry. No upstream was
    # contacted; `emit_failure_recording` synthesizes the response. Status
    # and body are the ones every door uses (`BridgePolicy.refusal_status/0`),
    # the body naming the refusal so it is told apart from an unreachable
    # upstream on the wire and in the monitor.
    status = BridgePolicy.refusal_status()
    failure_body = BridgePolicy.refusal_body(:bridge_not_allowed)
    report_failure(state, "blocked", failure_body)

    emit_failure_recording(state, parsed, start_recording(state, parsed), status, failure_body,
      termination: BridgePolicy.refusal_termination()
    )

    send_error(state, status, failure_body)
    {:ok, :close, state}
  end

  defp dispatch_after_policy(state, parsed, bridge_setting, bridging?, outbound_protocol) do
    case check_outbound_policy(state, outbound_protocol) do
      :ok ->
        claim_and_forward(state, parsed, bridge_setting, bridging?, outbound_protocol)

      {:error, reason} ->
        # `BridgePolicy` already logged the warning.
        emit_bridge_decided(state, parsed, outbound_protocol, {:refused, reason})
        # FR-012: record the refused exchange (row in the monitor, not
        # just telemetry). No upstream contacted; synthesize the answer
        # every door gives (`BridgePolicy.refusal_status/0`), the body
        # naming the refusal so it is told apart from an unreachable
        # upstream on the wire and in the monitor.
        status = BridgePolicy.refusal_status()
        failure_body = BridgePolicy.refusal_body(reason)
        report_failure(state, "blocked", failure_body)

        emit_failure_recording(
          state,
          parsed,
          start_recording(state, parsed),
          status,
          failure_body,
          termination: BridgePolicy.refusal_termination()
        )

        send_error(state, status, failure_body)
        {:ok, :close, state}
    end
  end

  # FR-016a parity: claim a per-tenant StreamBudget slot before contacting
  # upstream. H2 inbound claims one slot per stream in `H2HolderCodec`; H1 is
  # one request-at-a-time per connection, so we claim once per in-flight
  # upstream request here and release it on completion (success, failure, or
  # crash via `after`). This makes the per-tenant concurrency cap span BOTH
  # protocols — a tenant saturating its H2 budget can no longer push unlimited
  # concurrent H1 requests. The H1 pool already bounds real upstream
  # concurrency, so this is the tenant-fairness ceiling, the H1 analog of H2's
  # REFUSED_STREAM. `claim_stream(nil)` is a no-op, so untenanted (IP-auth-miss)
  # traffic is unaffected. Note: H1 does not feed AIMD (no timeout/pressure
  # reports, no SETTINGS broadcast — those are H2-only); it only
  # consumes/releases slots against the shared budget.
  defp claim_and_forward(state, parsed, bridge_setting, bridging?, outbound_protocol) do
    parsed = reconcile_absolute_form_host(state, parsed)

    case StreamBudget.claim_stream(state.tenant_id) do
      :ok ->
        try do
          if bridging? do
            # Feature 024 Phase C (T044): H1-in/H2-out bridge dispatch.
            setting_source =
              if bridge_setting == :force_on, do: :tenant_flag, else: :auto_engage

            emit_bridge_decided(state, parsed, outbound_protocol, :allowed,
              setting_source: setting_source
            )

            do_forward_via_bridge(state, parsed, outbound_protocol)
          else
            do_forward(state, parsed)
          end
        after
          StreamBudget.release_stream(state.tenant_id)
          # A response cache's fill that no path stored or gave up by now
          # (the upstream failed before its head, a crash on the way) ends
          # here: its waiters go upstream now, not at the flight's timeout.
          # A no-op for one already stored or abandoned.
          PipelineHook.abandon_response_fills(exchange_of(parsed))
        end

      {:error, :budget_exhausted} ->
        # Per-tenant concurrency cap reached. 503 + close is the H1
        # analog of H2's RST_STREAM(REFUSED_STREAM); no upstream is
        # contacted. We deliberately do NOT emit `[:bridge, :decided]`
        # here — budget exhaustion is an orthogonal capacity gate that
        # also fires for plain H1→H1 traffic, so routing it through
        # bridge telemetry would inflate "bridge refusal" counts. The
        # canonical signal is `[:alternera, :stream_budget,
        # :exhausted]`, already emitted by `claim_stream/1`. FR-012:
        # record the refused exchange so operators see a row in the
        # monitor, mirroring the policy-refusal legs above and the
        # `:pool_full` 503 in `run_transaction/4`.
        failure_body =
          "Service unavailable - tenant concurrent-stream budget exhausted, retry shortly"

        emit_failure_recording(state, parsed, start_recording(state, parsed), 503, failure_body)
        send_error(state, 503, failure_body)
        {:ok, :close, state}
    end
  end

  # The outbound protocol of the dial this request will make: the scheme
  # `upstream_scheme_for/2` dials (a step's rewritten scheme included), not
  # the connection's or the site's configured one, so the tenant's outbound
  # policy judges what goes on the wire, as on the HTTP/2 door
  # (`H2HolderCodec.resolve_h2_policy_atom/2`).
  defp resolve_outbound_protocol(state, parsed, bridging?),
    do: outbound_protocol_for(upstream_scheme_for(state, parsed), bridging?)

  defp outbound_protocol_for(:https, true), do: :h2
  defp outbound_protocol_for(_scheme, true), do: :h2c
  defp outbound_protocol_for(:https, false), do: :https1
  defp outbound_protocol_for(_scheme, false), do: :http1

  # Skip policy enforcement when we have no tenant context — IP auth missed
  # and the legacy parse-reserialize path will run its own checks.
  defp check_outbound_policy(%{tenant_id: nil}, _outbound), do: :ok

  defp check_outbound_policy(state, outbound_protocol) do
    opts = [
      allowed_outbound_protocols_set:
        Alternera.Settings.get_allowed_outbound_protocols_set(state.tenant_id),
      inbound_protocol: "HTTP/1.1",
      protocol_bridging: Alternera.Settings.get_protocol_bridging(state.tenant_id),
      allowed_protocol_bridges: Alternera.Settings.get_allowed_protocol_bridges(state.tenant_id)
    ]

    BridgePolicy.check_outbound_policy(
      outbound_protocol,
      opts,
      state.tenant_id
    )
  end

  ## ── T043/T044/T110: H1-in/H2-out bridge dispatch ──────────────────────

  # Engage the H1→H2 bridge when any of these fires:
  #   1. Tenant set streaming_bridge_h1_to_h2: :force_on  (T110 explicit override)
  #   2. Tenant's `outbound_protocol_preference` is `:http2` / `:h2c` /
  #      `:h2` (operator wants H2 upstream)
  #   3. Allowed-outbound list excludes H1 (`:http1` / `:https1`) — H1→H1
  #      can't serve, only the bridge can
  #
  # :disabled refuses the bridge (502 + close) without auto-engage.
  # :auto (default) preserves the original auto-engage semantics (conditions 2–3).
  #
  # Mirrors `H2HolderCodec`'s auto-engage logic so operators don't need separate
  # flags per direction.

  @doc """
  Resolve the effective H1→H2 bridge control for a tenant: `:auto`,
  `:force_on`, or `:disabled`.

  - `:auto` preserves legacy auto-engage behaviour.
  - `:force_on` always routes through the H1→H2 bridge when protocols mismatch.
  - `:disabled` refuses the bridge; for H1 inbound, `bridge_refusal_action
    :retry_on_h1` is asymmetric (no RST_STREAM on H1) and silently downgrades
    to `:error` (`BridgePolicy.refusal_status/0`, 502, + close).

  Legacy boolean DB values map `true → :force_on`, `false → :auto`; nil/unknown
  fall back to app-env then `:auto`.

  Public so the H1-inbound dispatch gate (`HttpProxyServer`) and this forwarder
  share a single source of truth for whether the bridge is available — the gate
  must not 403 H2-only-outbound H1 traffic that this module would otherwise
  bridge (FR-020 / condition #3 in `forward/2`).
  """
  @spec bridge_h1_to_h2_setting(binary() | nil) :: :auto | :force_on | :disabled
  def bridge_h1_to_h2_setting(tenant_id) do
    Alternera.Settings.get_bridge_setting(tenant_id, :h1_to_h2)
  end

  # A rule's `protocol_preference` override stands in for the tenant's
  # `outbound_protocol_preference` and nothing else: the allowed-outbound
  # set, the bridge control and `BridgePolicy` still apply downstream, so an
  # override naming HTTP/2 on a tenant whose outbound set has no H2 variant
  # is refused with the same 502 the tenant setting would earn, never
  # granted. `:force_on` still bridges over an `http1` override, as it does
  # over the tenant preference.
  defp h2_outbound_preferred?(state, parsed) do
    case request_override(parsed, :protocol_preference) do
      :http2 -> true
      :http1 -> false
      nil -> tenant_h2_outbound_preferred?(state.tenant_id)
    end
  end

  defp tenant_h2_outbound_preferred?(tenant_id) when is_binary(tenant_id) do
    tenant_setting(tenant_id, :outbound_protocol_preference) in [:http2, :h2, :h2c]
  end

  defp tenant_h2_outbound_preferred?(_), do: false

  defp h1_outbound_disallowed?(tenant_id) when is_binary(tenant_id) do
    allowed = Alternera.Settings.get_allowed_outbound_protocols(tenant_id)
    is_list(allowed) and not Enum.any?([:http1, :https1], &(&1 in allowed))
  rescue
    error ->
      # Fail CLOSED for a policy check: treating "unknown" as "H1 allowed"
      # would silently bypass an operator's H2-only outbound policy. In
      # practice this rescue is defensive-only (the settings cache returns
      # %{} on miss rather than raising).
      Logger.error(
        "[H1PoolForwarder] allowed_outbound_protocols lookup failed for tenant " <>
          "#{tenant_id}: #{inspect(error)} — treating H1 outbound as disallowed"
      )

      true
  end

  defp h1_outbound_disallowed?(_), do: false

  defp h1_outbound_allowed?(tenant_id) when is_binary(tenant_id) do
    not h1_outbound_disallowed?(tenant_id)
  end

  defp h1_outbound_allowed?(_), do: true

  defp tenant_setting(nil, _key), do: nil

  defp tenant_setting(tenant_id, key) when is_binary(tenant_id) do
    if function_exported?(Alternera.SettingsCache, :get_setting, 3) do
      try do
        Alternera.SettingsCache.get_setting(tenant_id, key, nil)
      rescue
        e ->
          # A swallowed cache crash degrades the setting to `nil`, which the
          # bridge logic promotes to `:auto` — i.e. an operator's explicit
          # `:disabled` would be silently overridden. Surface it.
          Logger.error(
            "[H1PoolForwarder] SettingsCache lookup failed for tenant=#{tenant_id} " <>
              "key=#{inspect(key)} (falling back to default): #{Exception.message(e)}"
          )

          nil
      end
    end
  end

  defp emit_bridge_decided(state, parsed, outbound_protocol, outcome, opts \\ []) do
    base_meta = %{
      tenant_id: state.tenant_id,
      bridge_key: BridgePolicy.bridge_key("HTTP/1.1", outbound_protocol),
      outcome: outcome,
      host: parsed.host,
      port: parsed.port
    }

    meta =
      case Keyword.get(opts, :setting_source) do
        nil -> base_meta
        src -> Map.put(base_meta, :setting_source, src)
      end

    :telemetry.execute(
      [:alternera, :streaming, :bridge, :decided],
      %{system_time: System.system_time()},
      meta
    )
  end

  defp do_forward_via_bridge(state, parsed, _outbound_protocol) do
    # The bridge dials the scheme the pool path would (`do_forward/2`): an
    # absolute-form target's, a step's rewritten one, else the connection's
    # or the site's. The dial tuple, the recorded ALPN and the telemetry
    # all read it from `state.upstream_scheme` from here on.
    state = %{state | upstream_scheme: upstream_scheme_for(state, parsed)}

    # The bridge sends `parsed.headers`, with the reverse site's forwarded
    # and trace headers put in below; the reverse Host policy is not
    # applied on this leg.
    parsed = put_forwarded_target(state, parsed, :bridge)

    # H2's `:path` pseudo-header MUST be the origin-form path-and-query
    # (RFC 7540 §8.1.2.3). Proxy-form request lines (`GET
    # http://h:p/abs HTTP/1.1`) arrive on the inbound socket as
    # `parsed.target == "http://h:p/abs"` — forwarding that verbatim
    # would put the absolute URI into `:path` and break every H2
    # upstream.
    h2_path =
      case parsed.target do
        "http://" <> _ -> uri_path_and_query(parsed.target)
        "https://" <> _ -> uri_path_and_query(parsed.target)
        other -> other
      end

    owner = self()
    has_body? = parsed.body_mode != :none

    # Build the recording accumulator with the request side captured;
    # the translator captures the response side and signals it back
    # on `:exchange_done` so we can emit a complete `http_exchanges`
    # row with `upstream_protocol = HTTP/2`.
    rec_acc = start_recording(state, parsed)

    # Same pending row as the plain H1 path — a bridged exchange is if anything
    # longer-lived, so it benefits more.
    Recording.emit_pending(rec_acc, pending_recording_ctx(state, parsed))

    # The request leaves the proxy through the translator: the secret
    # references the steps left in the head are resolved now, after the
    # recording took the head as the steps left it (`Pipelines.WireSecrets`).
    token = Map.get(parsed, :secret_token)

    secrets = secret_owner(state)

    with {:ok, h2_path} <- PipelineHook.resolve_url(h2_path, secrets, token),
         {:ok, headers} <- PipelineHook.resolve_headers(parsed.headers, secrets, token) do
      start_bridge(
        state,
        parsed,
        {parsed.method, h2_path, "HTTP/1.1"},
        with_reserved_headers(
          reserved_headers(state, parsed),
          headers
          |> bridge_connection_headers(parsed)
          |> reverse_twinless_header_list(Map.get(state, :reverse))
          |> reverse_forwarded_header_list(state, parsed, Map.get(state, :reverse))
          |> reverse_trace_header_list(parsed, Map.get(state, :reverse))
          |> reverse_correlation_header_list(state, parsed)
        ),
        owner,
        has_body?,
        rec_acc
      )
    else
      {:error, reason} ->
        Logger.error(
          "[H1PoolForwarder] secret reference in the request to " <>
            "#{parsed.host}:#{parsed.port}: #{reason}"
        )

        failure_body =
          "Bad gateway - a secret reference in the request could not be resolved: #{reason}"

        emit_bridge_failure_recording(state, parsed, rec_acc, 502, failure_body,
          termination: {:proxy_error, :internal_error}
        )

        send_error(state, 502, failure_body)
        {:ok, :close, state}
    end
  end

  defp start_bridge(state, parsed, request_line, headers, owner, has_body?, rec_acc) do
    case H1ToH2Translator.start(
           state.inbound_socket,
           request_line,
           headers,
           {parsed.host, parsed.port, state.upstream_scheme},
           tenant_id: state.tenant_id,
           owner_pid: owner,
           request_body: <<>>,
           request_end_stream?: not has_body?,
           transport: state.inbound_transport,
           # Feature 026: a reverse H1→H2 bridge that dials the site's fixed
           # upstream gets the guard's reverse check (key-isolated in the H2
           # holder); a rule-rewritten target gets the client check.
           reverse_trusted?: dial_trust(state, parsed),
           # The site, for its own HTTP/2 connections to its upstream; the
           # translator keys them on it only with `reverse_trusted?: true`.
           reverse_site_id: get_in(state, [:reverse, :site_id]),
           # Tune the translator's per-event idle guard to the tenant's
           # `read_timeout_ms` (was the translator's hardcoded 60s default) so
           # slow-uplink tenants can raise it, and so the owner's completion
           # backstop below can be derived from the same value.
           recv_timeout_ms: state.effective_read_timeout_ms,
           # A Request step's call: the translator's start and waits end at
           # its deadline (`:call_deadline`), so the exchange is answered and
           # recorded before the caller stops this handler.
           deadline: call_deadline(state),
           # T103 bridge spy parity. `parsed.spy_info` is populated by
           # `maybe_serve_url_header_mock/2` when a URL/header spy matched
           # but no mock fired; thread it (and the request seq) into the
           # translator so it can inject result lines on the H1 response head.
           spy_info: Map.get(parsed, :spy_info),
           request_seq: request_test_seq(parsed),
           # FR-020 bridge parity. Pass the matched rules so the translator
           # can apply response-header transformations on the way back to
           # inbound. Only rules with `:response_transformations` need to
           # flow — but cheaper to forward the full list and let the
           # translator filter than to filter here twice.
           applied_pipelines: meta_of(parsed).pipelines,
           # What the response phases share with the request's
           # (`Pipelines.Runner.exchange/1`), after the request body phase.
           exchange: exchange_of(parsed),
           # Where a response body the steps hold spools (`Proxy.BodySpool`).
           spool: spool_opts(state, parsed, :response),
           # A 401 to an Authorize step's token is renewed for in the
           # translator (`Proxy.AuthRenewal`); the fetch joins the trace.
           auth_renewal: AuthRenewal.entry(meta_of(parsed).directives, headers),
           trace_id: Map.get(parsed, :trace_id) || Map.get(parsed, :exchange_record_id),
           # A reverse site's `Server-Timing`, written by the translator,
           # which sends the response head on this leg.
           server_timing: bridge_server_timing(state, parsed),
           answer_fields: Map.get(parsed, :answer_fields, [])
         ) do
      {:ok, handle} ->
        if has_body? do
          stream_request_body_via_bridge(state, parsed, handle, rec_acc)
        else
          wait_for_bridge_completion(state, parsed, handle, rec_acc)
        end

      {:error, reason} ->
        bridge_start_failed(state, parsed, rec_acc, reason)
    end
  end

  # A Request step's call whose deadline ended the bridge's start (the
  # HTTP/2 connection's dial, bounded by it, or the wait for a stream on
  # it), or passed while it failed: 504 and type `timeout`, as on the H1
  # path, never the H1 fallback, whose time is gone.
  defp bridge_start_failed(state, parsed, rec_acc, reason) do
    if reason == :call_deadline or past_call_deadline?(state) do
      _ =
        past_call_deadline_answer(state, parsed, rec_acc, :dial, &emit_bridge_failure_recording/5)

      {:ok, :close, state}
    else
      bridge_start_failed_in_time(state, parsed, rec_acc, reason)
    end
  end

  # A bridge that could not be started: fall back to the H1 pool, refuse, or
  # answer 502 — see the comment on each arm.
  defp bridge_start_failed_in_time(state, parsed, rec_acc, reason) do
    # Bridge couldn't reach upstream over HTTP/2 — e.g. h2c
    # cleartext upstream is actually H1-only, so the H2 preface
    # bounces — or every HTTP/2 connection to the host is at its
    # connection limit and full (`:h2_connections_exhausted`).
    # When the tenant allows H1 outbound, fall back to the regular H1
    # pool path so the request still completes; for the exhausted
    # case the tenant's `http2_fallback_to_http1` decides. Bodied
    # requests can fall back too: the body bytes are still on the
    # inbound socket (nothing was consumed beyond the head, since the
    # translator hadn't asked for chunks yet), and `do_forward` will
    # drain them via the regular H1 path.
    cond do
      h1_outbound_allowed?(state.tenant_id) and
          bridge_fallback_allowed?(state.tenant_id, reason) ->
        Logger.info(
          "[H1PoolForwarder] H1→H2 bridge start failed (#{inspect(reason)}); " <>
            "falling back to H1 pool"
        )

        do_forward(state, parsed)

      h2_connections_exhausted?(reason) ->
        # Nothing was sent upstream and the condition is transient, so
        # this is a 503 the client may retry, not a 502 about the host.
        limit_name = h2_limit_name(state, parsed)

        Logger.warning(
          "[H1PoolForwarder] every HTTP/2 connection to #{parsed.host}:#{parsed.port} " <>
            "is at #{limit_name} and full; HTTP/1.1 fallback is disabled"
        )

        failure_body =
          "Service unavailable - every HTTP/2 connection to #{parsed.host}:#{parsed.port} " <>
            "is at #{limit_name} and full"

        emit_bridge_failure_recording(state, parsed, rec_acc, 503, failure_body,
          termination: reason
        )

        send_error(state, 503, failure_body)
        {:ok, :close, state}

      true ->
        Logger.warning("[H1PoolForwarder] H1→H2 bridge start failed: #{inspect(reason)}")

        # A TLS handshake failure on the bridge's holder dial was
        # previously invisible to the Certificate Errors monitor (the
        # H2-inbound path records these; this H1-inbound bridge leg did
        # not). Classify + record for parity, and carry the concrete
        # reason on the wire and in the exchange row.
        maybe_record_bridge_tls_error(state, parsed, reason)
        failure_body = UpstreamFailure.dial_failure_body(parsed.host, parsed.port, reason)

        emit_bridge_failure_recording(state, parsed, rec_acc, 502, failure_body,
          termination: reason
        )

        send_error(state, 502, failure_body)
        {:ok, :close, state}
    end
  end

  # The limit an exhausted acquire hit, named in the 503: a site's own
  # upstream is capped by the site when it sets one (`H2ConnectionHolder`).
  defp h2_limit_name(state, parsed) do
    with true <- dial_trust(state, parsed),
         site_id when is_binary(site_id) <- get_in(state, [:reverse, :site_id]),
         n when is_integer(n) <- SiteCache.upstream_http2_connections(site_id) do
      "the site's HTTP/2 connection limit (#{n})"
    else
      _ -> "the tenant's HTTP/2 connections per host"
    end
  end

  # `H2ConnectionHolder.acquire/5` found the key at its limit (the tenant's
  # `http2_max_connections_per_host`, or a site's `upstream_http2_connections`)
  # with no free stream slot anywhere; the translator wraps it as a
  # holder-acquire failure.
  defp h2_connections_exhausted?({:holder_acquire_failed, :h2_connections_exhausted}), do: true
  defp h2_connections_exhausted?(_), do: false

  # `http2_fallback_to_http1` only governs the exhausted case: an upstream
  # that does not speak HTTP/2 falls back under the outbound-protocol policy
  # alone, as before.
  defp bridge_fallback_allowed?(tenant_id, reason) do
    if h2_connections_exhausted?(reason) do
      Alternera.Settings.get_pool_setting(tenant_id, :http2_fallback_to_http1) == true
    else
      true
    end
  end

  # Drives the request body forwarding loop. The translator already
  # opened the outbound H2 stream and is waiting for `{:feed_body, …}`
  # messages; we drain inbound H1 body bytes (length-framed or chunked-
  # decoded), call `feed_body/3` per chunk, then `feed_body(<<>>, true)`
  # to signal EOF. The translator's own loop receives `feed_body`
  # interleaved with H2 holder events, so reading bytes here doesn't
  # block its response-side handling.
  defp stream_request_body_via_bridge(state, parsed, handle, rec_acc) do
    case feed_request_body_to_bridge(state, parsed, handle, rec_acc) do
      {:ok, state, rec_acc} ->
        wait_for_bridge_completion(state, parsed, handle, rec_acc)

      {:done_early, state, rec_acc, summary} ->
        # Translator finalized while we were still draining the inbound
        # body (e.g. upstream RST_STREAM closed the H2 stream). Emit
        # the recording with whatever the translator captured. We MUST
        # close the inbound connection — leftover request body bytes
        # are still in the socket and would corrupt the next request's
        # parse on a keep-alive reuse.
        emit_bridge_recording(state, parsed, rec_acc, summary)
        {:ok, :close, state}

      {:error, reason, state, rec_acc} ->
        Logger.warning(
          "[H1PoolForwarder] H1→H2 bridge body forwarding failed: #{inspect(reason)}"
        )

        H1ToH2Translator.abort(handle, reason)
        bridge_body_failed(state, parsed, rec_acc, reason)
    end
  end

  # A Request step's call past its deadline: the upload's failure came too
  # late for it, so it is answered and reported as cut off there, as the
  # translator's own end would be (`report_bridge_call_deadline/2`).
  defp bridge_body_failed(state, parsed, rec_acc, reason) do
    if past_call_deadline?(state) do
      _ =
        past_call_deadline_answer(state, parsed, rec_acc, :upload, fn s, p, a, status, body ->
          emit_bridge_failure_recording(s, p, a, status, body, termination_phase: :request_body)
        end)

      {:ok, :close, state}
    else
      bridge_body_failed_in_time(state, parsed, rec_acc, reason)
    end
  end

  defp bridge_body_failed_in_time(state, parsed, rec_acc, reason) do
    status = bridge_body_error_status(reason)

    # A floor expiry is the client's doing: its body names the client's
    # drip, never the upstream (which was never at fault and whose
    # address the 502 body would quote).
    failure_body =
      cond do
        reason in [:inbound_body_timeout, :inbound_body_too_slow] ->
          BodyRateFloor.refusal_body(reason)

        status == 400 ->
          "Bad request - failed to read the request body from the client"

        status == 504 ->
          "Gateway timeout - bridged upstream stalled (backpressure timeout)"

        true ->
          upstream_502_body(parsed, reason)
      end

    emit_bridge_failure_recording(state, parsed, rec_acc, status, failure_body,
      termination: bridge_body_termination(reason),
      termination_phase: :request_body
    )

    send_error_safe(state, status, failure_body)
    {:ok, :close, state}
  end

  # Feed the inbound request body to the H1→H2 translator, either from an
  # inspection-prebuffered copy or by draining the socket.
  defp feed_request_body_to_bridge(state, parsed, handle, rec_acc) do
    case parsed do
      %{prebuffered_body: raw_body} ->
        # Body inspection already consumed the body off the socket into
        # `prebuffered_body` (exact wire bytes) — the socket holds only
        # pipelined bytes now, so draining it would stall waiting for a
        # body that was already read. Feed the buffered bytes instead,
        # the same way `continue_exchange/5` replays them on H1→H1.
        feed_prebuffered_body_to_translator(state, parsed, handle, rec_acc, raw_body)

      _ ->
        feed_init =
          case parsed.body_mode do
            :content_length ->
              {:content_length, parsed.content_length}

            :chunked ->
              {:chunked, H1ChunkedDecoder.new(unwrap: true)}
          end

        drain_inbound_body_to_translator(
          start_body_floor(state),
          handle,
          rec_acc,
          feed_init,
          %{paused?: false}
        )
    end
  end

  # A backpressure timeout is a proxy-side gateway stall (translator never
  # resumed flow) → 504, not 400 which would wrongly blame the client.
  # A translator crash mid-drain is a pure proxy-side failure → 502, same
  # as `wait_for_bridge_completion/4`'s DOWN path. Inbound read/parse
  # errors (client closed / malformed body) stay 400.
  # Upstream certificate failures on the H1-in→H2-out bridge dial were a
  # Certificate Errors monitor blind spot — the H2-inbound path records
  # them (H2HolderCodec.maybe_record_upstream_tls_error/4); this is the
  # H1-inbound bridge's twin.
  defp maybe_record_bridge_tls_error(state, parsed, {:tls_alert, _} = reason) do
    if state.tenant_id do
      {error_type, error_message} = UpstreamFailure.classify_tls_error(reason)

      # Async: the retry ladder sleeps, and this is the forwarder process
      # the inbound client is waiting on for its 502.
      _ =
        CertificateErrorRecorder.create_async(%{
          tenant_id: state.tenant_id,
          host: parsed.host,
          port: parsed.port,
          error_direction: :upstream,
          error_type: error_type,
          error_message: error_message,
          inbound_connection_id: state.inbound_connection_id,
          occurred_at: DateTime.utc_now()
        })
    end

    :ok
  end

  defp maybe_record_bridge_tls_error(_state, _parsed, _reason), do: :ok

  defp bridge_body_error_status(:backpressure_timeout), do: 504
  defp bridge_body_error_status(:inbound_body_timeout), do: BodyRateFloor.refusal_status()
  defp bridge_body_error_status(:inbound_body_too_slow), do: BodyRateFloor.refusal_status()
  defp bridge_body_error_status({:translator_down, _}), do: 502
  defp bridge_body_error_status(_), do: 400

  # Length-framed: drain `remaining` body bytes from the recv buffer
  # (and additional reads), forwarding each to the translator. EOF is
  # signaled with an empty `feed_body(<<>>, true)` after the last byte —
  # except when chunked trailers arrived, which end the stream via
  # `feed_trailers/2` instead. `bp` carries the backpressure state — on
  # `:flow_paused` from the translator we suspend inbound reads until
  # `:flow_resumed` (T045).
  #
  # Public (`@doc false`) so the unit tests can pin the drain dispatch
  # (body chunks vs trailers vs EOF messages to the translator) against a
  # stub handle without standing up a real H2 upstream.
  @doc false
  def drain_inbound_body_to_translator(
        state,
        handle,
        rec_acc,
        {:content_length, 0},
        _bp
      ) do
    :ok = feed_body(handle, <<>>, true)
    {:ok, state, rec_acc}
  end

  def drain_inbound_body_to_translator(state, handle, rec_acc, feed_state, bp) do
    case check_translator_backpressure(handle, bp) do
      {:halt, summary, bp} ->
        # Translator finalized early — stop draining and let the caller
        # finish recording from the summary.
        _ = bp
        {:done_early, state, rec_acc, summary}

      {:cont, %{paused?: true} = _bp} ->
        # A flow-control pause is the upstream's time, not the client's.
        {waited, state} =
          timed_upstream(state, fn ->
            wait_for_resume_or_done(handle, state.effective_read_timeout_ms)
          end)

        case waited do
          {:resumed, bp} ->
            drain_inbound_body_to_translator(state, handle, rec_acc, feed_state, bp)

          {:done_early, summary} ->
            {:done_early, state, rec_acc, summary}

          {:error, reason} ->
            {:error, reason, state, rec_acc}
        end

      {:cont, bp} ->
        do_drain_step(state, handle, rec_acc, feed_state, bp)
    end
  end

  # Non-blocking peek for translator backpressure events. Pulls all
  # pending events out of the mailbox so we can collapse a flapping
  # paused/resumed pair into the final state.
  defp check_translator_backpressure(handle, bp) do
    ref = handle.ref

    receive do
      {:h1_to_h2_translator, ^ref, :flow_paused} ->
        check_translator_backpressure(handle, %{bp | paused?: true})

      {:h1_to_h2_translator, ^ref, :flow_resumed} ->
        check_translator_backpressure(handle, %{bp | paused?: false})

      {:h1_to_h2_translator, ^ref, {:exchange_done, summary}} ->
        {:halt, summary, bp}
    after
      0 -> {:cont, bp}
    end
  end

  defp wait_for_resume_or_done(handle, timeout_ms) do
    # The translator is unlinked (plain `spawn`), so a crash while we're
    # flow-paused would otherwise leave us blocking for the full read
    # timeout and misreporting `:backpressure_timeout` (a 504) for what is
    # really a translator death (a 502). Monitor it for the duration of the
    # wait — mirrors `wait_for_bridge_completion/4`.
    mon = Process.monitor(handle.pid)

    try do
      do_wait_for_resume_or_done(handle, mon, timeout_ms)
    after
      Process.demonitor(mon, [:flush])
    end
  end

  defp do_wait_for_resume_or_done(handle, mon, timeout_ms) do
    ref = handle.ref

    receive do
      {:h1_to_h2_translator, ^ref, :flow_resumed} ->
        {:resumed, %{paused?: false}}

      {:h1_to_h2_translator, ^ref, :flow_paused} ->
        # Spurious — already paused. Keep waiting.
        do_wait_for_resume_or_done(handle, mon, timeout_ms)

      {:h1_to_h2_translator, ^ref, {:exchange_done, summary}} ->
        {:done_early, summary}

      {:DOWN, ^mon, :process, _pid, reason} ->
        # Translator died while flow was paused. Drain an `:exchange_done`
        # that raced ahead of the DOWN before treating this as a crash —
        # same race handling as `wait_for_bridge_completion/4`.
        receive do
          {:h1_to_h2_translator, ^ref, {:exchange_done, summary}} ->
            {:done_early, summary}
        after
          0 ->
            Logger.error(
              "[H1PoolForwarder] H1→H2 bridge translator died while flow-paused: " <>
                inspect(reason)
            )

            {:error, {:translator_down, reason}}
        end
    after
      # Honour the read timeout in force for this request,
      # `state.effective_read_timeout_ms` (was a hardcoded 60s) — the rest of
      # the bridge drain reads the same field.
      timeout_ms -> {:error, :backpressure_timeout}
    end
  end

  defp do_drain_step(state, handle, rec_acc, {:content_length, remaining}, bp)
       when remaining > 0 and byte_size(state.recv_buffer) > 0 do
    take = min(remaining, byte_size(state.recv_buffer))
    chunk = binary_part(state.recv_buffer, 0, take)
    rest = binary_part(state.recv_buffer, take, byte_size(state.recv_buffer) - take)
    end_stream? = remaining - take == 0
    :ok = feed_body(handle, chunk, end_stream?)
    rec_acc = Recording.capture_request_data(rec_acc, chunk)

    drain_inbound_body_to_translator(
      %{state | recv_buffer: rest},
      handle,
      rec_acc,
      {:content_length, remaining - take},
      bp
    )
  end

  defp do_drain_step(state, handle, rec_acc, {:content_length, remaining}, bp)
       when remaining > 0 do
    # Length 0 (see `read_n_raw/3`): every byte of progress must reach the
    # floor; the clause above splits off exactly `remaining`.
    case recv_body(state, 0) do
      {:ok, bytes, state} ->
        drain_inbound_body_to_translator(
          %{state | recv_buffer: bytes},
          handle,
          rec_acc,
          {:content_length, remaining},
          bp
        )

      {:error, reason} ->
        {:error, reason, state, rec_acc}
    end
  end

  # Chunked: feed bytes through `H1ChunkedDecoder`, send each decoded
  # body chunk to the translator. `:done` flushes the rest and EOF;
  # `:more` waits for more inbound bytes.
  defp do_drain_step(state, handle, rec_acc, {:chunked, decoder}, bp) do
    case H1ChunkedDecoder.feed(decoder, state.recv_buffer) do
      {:done, body, leftover, request_trailers} ->
        rec_acc =
          if byte_size(body) > 0 do
            :ok = feed_body(handle, body, false)
            Recording.capture_request_data(rec_acc, body)
          else
            rec_acc
          end

        case request_trailers do
          [] ->
            :ok = feed_body(handle, <<>>, true)

          trailers ->
            # Chunked request trailers ride to the upstream as an H2
            # trailing HEADERS frame. The translator's `send_trailers`
            # carries END_STREAM itself, so the usual final
            # `feed_body(<<>>, true)` must NOT also run — that would
            # double-END_STREAM the upstream stream. Hop-by-hop trailer
            # filtering happens inside the translator
            # (`TrailerTranslator.chunked_trailers_to_h2/1`).
            :ok = feed_trailers(handle, trailers)
        end

        {:ok, %{state | recv_buffer: leftover}, rec_acc}

      {:more, body, new_decoder} ->
        rec_acc =
          if byte_size(body) > 0 do
            :ok = feed_body(handle, body, false)
            Recording.capture_request_data(rec_acc, body)
          else
            rec_acc
          end

        case recv_body(%{state | recv_buffer: <<>>}, 0) do
          {:ok, bytes, state} ->
            drain_inbound_body_to_translator(
              %{state | recv_buffer: bytes},
              handle,
              rec_acc,
              {:chunked, new_decoder},
              bp
            )

          {:error, reason} ->
            {:error, reason, state, rec_acc}
        end

      {:error, reason} ->
        {:error, reason, state, rec_acc}
    end
  end

  # The whole body was prebuffered for inspection. Content-length bytes carry
  # no transfer framing and feed straight through; chunked wire bytes are
  # re-decoded (the translator expects entity bytes — H2 DATA has no chunked
  # framing) with trailers riding via `feed_trailers/2` exactly like the
  # socket-drain path.
  #
  # Either way the body goes in 64 KiB pieces at the pace the upstream takes
  # it (`feed_entity/5`): a held body can be far larger than the holder's
  # per-stream send queue (`:h2_max_pending_send_per_stream`, 16 MiB), and
  # fed all at once it overflowed that queue and the stream was aborted
  # (divergence D-13).
  defp feed_prebuffered_body_to_translator(
         state,
         %{body_mode: :content_length} = parsed,
         handle,
         rec_acc,
         raw_body
       ) do
    # Upload finished at prebuffer time; the upstream dial that preceded
    # this feed is not upload time.
    at = Map.get(parsed, :body_received_mono)

    case feed_entity({:ok, state, rec_acc, %{paused?: false}}, handle, raw_body, at) do
      {:ok, state, rec_acc, _bp} ->
        :ok = feed_body(handle, <<>>, true)
        {:ok, state, rec_acc}

      stopped ->
        stopped
    end
  end

  defp feed_prebuffered_body_to_translator(
         state,
         %{body_mode: :chunked} = parsed,
         handle,
         rec_acc,
         raw_body
       ) do
    at = Map.get(parsed, :body_received_mono)

    result =
      raw_body
      |> prebuffered_chunks()
      |> Enum.reduce_while(
        {H1ChunkedDecoder.new(unwrap: true), {:ok, state, rec_acc, %{paused?: false}}},
        fn chunk, {dec, fed} -> feed_prebuffered_chunk(dec, fed, chunk, handle, at) end
      )

    case result do
      {:done, state, rec_acc, request_trailers} ->
        :ok = finish_prebuffered_chunked(handle, request_trailers)
        {:ok, state, rec_acc}

      {:done_early, _state, _rec_acc, _summary} = stopped ->
        stopped

      {:error, _reason, _state, _rec_acc} = stopped ->
        stopped

      other ->
        # `prebuffer_request_body/3` and `read_request_entity/3` only keep
        # complete chunked bodies, so a body that does not re-decode to its
        # end was corrupted in flight.
        Logger.error(
          "[H1PoolForwarder] prebuffered chunked body failed to re-decode " <>
            "for bridge: #{inspect(other, limit: 5)}"
        )

        {:error, :invalid_prebuffered_body, state, rec_acc}
    end
  end

  # One re-chunked piece of a prebuffered chunked body through the decoder
  # and on to the translator, as a `reduce_while` step.
  defp feed_prebuffered_chunk(dec, fed, chunk, handle, at) do
    case H1ChunkedDecoder.feed(dec, chunk) do
      {:more, body, dec} ->
        case feed_entity(fed, handle, body, at) do
          {:ok, _, _, _} = fed -> {:cont, {dec, fed}}
          stopped -> {:halt, stopped}
        end

      {:done, body, _leftover, trailers} ->
        case feed_entity(fed, handle, body, at) do
          {:ok, state, rec_acc, _bp} -> {:halt, {:done, state, rec_acc, trailers}}
          stopped -> {:halt, stopped}
        end

      other ->
        {:halt, {:decode_error, other}}
    end
  end

  defp finish_prebuffered_chunked(handle, []), do: feed_body(handle, <<>>, true)
  defp finish_prebuffered_chunked(handle, trailers), do: feed_trailers(handle, trailers)

  # Entity bytes of a prebuffered body to the translator, 64 KiB at a time,
  # each piece only once the translator is not holding the upload paused:
  # the same `:flow_paused` / `:flow_resumed` the socket drain honours
  # (`drain_inbound_body_to_translator/5`). `fed` is
  # `{:ok, state, rec_acc, bp}`; a translator that finished early or a pause
  # that outlasts the read timeout stops the feed with the drain's own
  # `{:done_early, …}` / `{:error, …}` results.
  defp feed_entity(fed, _handle, <<>>, _at), do: fed

  defp feed_entity(fed, handle, body, at) do
    body
    |> bridge_pieces()
    |> Enum.reduce_while(fed, fn piece, {:ok, state, rec_acc, bp} ->
      case feed_entity_piece(state, handle, rec_acc, piece, at, bp) do
        {:ok, _, _, _} = fed -> {:cont, fed}
        stopped -> {:halt, stopped}
      end
    end)
  end

  defp feed_entity_piece(state, handle, rec_acc, piece, at, bp) do
    case check_translator_backpressure(handle, bp) do
      {:halt, summary, _bp} ->
        {:done_early, state, rec_acc, summary}

      {:cont, %{paused?: true}} ->
        {waited, state} =
          timed_upstream(state, fn ->
            wait_for_resume_or_done(handle, state.effective_read_timeout_ms)
          end)

        case waited do
          {:resumed, bp} -> feed_entity_piece(state, handle, rec_acc, piece, at, bp)
          {:done_early, summary} -> {:done_early, state, rec_acc, summary}
          {:error, reason} -> {:error, reason, state, rec_acc}
        end

      {:cont, bp} ->
        :ok = feed_body(handle, piece, false)
        rec_acc = Recording.capture_request_data(rec_acc, piece, at)

        # Read from memory or a file, the pieces come faster than the
        # translator hands them on; without the barrier the whole body
        # would wait in its mailbox before its `:flow_paused` got here.
        case H1ToH2Translator.barrier(handle, state.effective_read_timeout_ms) do
          :ok ->
            {:ok, state, rec_acc, bp}

          {:down, reason} ->
            translator_gone(state, handle, rec_acc, reason)

          :timeout ->
            Logger.error(
              "[H1PoolForwarder] H1→H2 bridge translator did not take a request " <>
                "body piece within #{state.effective_read_timeout_ms}ms"
            )

            {:error, :backpressure_timeout, state, rec_acc}
        end
    end
  end

  # The translator finished while the body was being fed: with its summary
  # when it sent one before exiting, else as a crash.
  defp translator_gone(state, handle, rec_acc, reason) do
    ref = handle.ref

    receive do
      {:h1_to_h2_translator, ^ref, {:exchange_done, summary}} ->
        {:done_early, state, rec_acc, summary}
    after
      0 ->
        Logger.error(
          "[H1PoolForwarder] H1→H2 bridge translator died while the request body " <>
            "was fed: #{inspect(reason)}"
        )

        {:error, {:translator_down, reason}, state, rec_acc}
    end
  end

  # A binary in 64 KiB pieces as well, not whole: one piece larger than the
  # holder's per-stream send queue would overflow it however it is paced.
  defp bridge_pieces(body) when is_binary(body), do: Body.stream({:inline, body})
  defp bridge_pieces(body), do: Body.stream(body)

  # A prebuffered body in the pieces it is sent in: a binary whole, a held
  # body (`Plugin.Body`) 64 KiB at a time, read as it is sent.
  defp prebuffered_chunks(<<>>), do: []
  defp prebuffered_chunks(body) when is_binary(body), do: [body]
  defp prebuffered_chunks(body), do: Body.stream(body)

  defp send_prebuffered(conn, body) do
    body
    |> prebuffered_chunks()
    |> Enum.reduce_while({:ok, conn}, fn chunk, {:ok, conn} ->
      case H1Connection.send_body_chunk(conn, chunk) do
        {:ok, conn} -> {:cont, {:ok, conn}}
        {:error, _reason, _conn} = error -> {:halt, error}
      end
    end)
  end

  defp feed_body(handle, bytes, end_stream?) do
    H1ToH2Translator.feed_body(handle, bytes, end_stream?)
  end

  defp feed_trailers(handle, trailers) do
    H1ToH2Translator.feed_trailers(handle, trailers)
  end

  # Owner-side backstop for a bridge translator that never sends
  # `:exchange_done`. The translator's own per-event idle guard
  # (`recv_timeout_ms`, set to `state.effective_read_timeout_ms` above) is the
  # normal completion signal; this only catches a translator that is alive but
  # silently stuck. Derived from `effective_read_timeout_ms` + slack so it
  # always outlives the translator's idle guard and honours a tenant that
  # raised its timeout, or a rule's `timeout_ms` (the old hardcoded 120s
  # undercut tenants configured above ~60s).
  defp bridge_completion_backstop_ms(state) do
    state.effective_read_timeout_ms + 60_000
  end

  defp wait_for_bridge_completion(state, parsed, handle, rec_acc) do
    ref = handle.ref

    # The translator is unlinked (`spawn`), so a crash inside `finalize/2`
    # itself (after its try/rescue already fired) would otherwise leave us
    # blocking for the full backstop with the inbound connection + a
    # StreamBudget slot held. Monitor it so death surfaces immediately.
    mon = Process.monitor(handle.pid)

    receive do
      {:h1_to_h2_translator, ^ref, {:exchange_done, summary}} ->
        Process.demonitor(mon, [:flush])
        # Translator already wrote the H1 response to the inbound
        # socket; finish recording with the response side it captured.
        # Without this the bridge produces a working response on the
        # wire but leaves no row in `http_exchanges` for the monitor /
        # tests to consult.
        emit_bridge_recording(state, parsed, rec_acc, summary)

        # The translator can veto reuse (e.g. it wrote a best-effort 502
        # with `Connection: close` after an aborted spy-buffered exchange).
        if parsed.keep_alive? and Map.get(summary, :keep_alive?, true) do
          {:ok, :keep_alive, state}
        else
          {:ok, :close, state}
        end

      {:DOWN, ^mon, :process, _pid, reason} ->
        # Translator died without sending `:exchange_done` — a pure
        # proxy-side failure. Recover now instead of degrading to a 504
        # after the full backstop. Drain any `:exchange_done` that raced
        # ahead of the DOWN before giving up on it.
        receive do
          {:h1_to_h2_translator, ^ref, {:exchange_done, summary}} ->
            emit_bridge_recording(state, parsed, rec_acc, summary)
            {:ok, :close, state}
        after
          0 ->
            Logger.warning("[H1PoolForwarder] H1→H2 bridge translator died: #{inspect(reason)}")

            failure_body = "Bad gateway - proxy bridge translator failed"

            emit_bridge_failure_recording(state, parsed, rec_acc, 502, failure_body,
              termination: {:crash, reason}
            )

            send_error_safe(state, 502, failure_body)
            {:ok, :close, state}
        end
    after
      bridge_completion_backstop_ms(state) ->
        Process.demonitor(mon, [:flush])
        Logger.warning("[H1PoolForwarder] H1→H2 bridge translator timeout")
        # Abort the still-running translator so it finalizes and exits now,
        # which triggers the holder's caller-down monitor to release its H2
        # stream slot immediately — otherwise the orphaned translator holds
        # the slot until its own idle timer (~recv_timeout_ms) fires. Mirrors
        # the body-forwarding error path's abort/2 call.
        H1ToH2Translator.abort(handle, :owner_timeout)

        # Best-effort 504 to the client — previously nothing was sent and
        # the connection just closed while the recorded row claimed a 504
        # response was served. The translator may have partially written a
        # response to the inbound socket (same accepted risk as the
        # translator-died arm's best-effort 502 above).
        failure_body =
          "Gateway timeout - bridged upstream did not complete within the backstop timeout"

        send_error_safe(state, 504, failure_body)
        emit_bridge_failure_recording(state, parsed, rec_acc, 504, failure_body)
        {:ok, :close, state}
    end
  end

  # A Request step's call the translator ended at its deadline
  # (`:call_deadline`): the caller gets type `timeout` with the 504's words,
  # as on the H1 path, unless an On error step answered in its place (a
  # stop marked `upstream_failure`; a response step's earlier answer is not
  # one, and its body was still cut).
  defp report_bridge_call_deadline(state, %{reason: :call_deadline} = summary) do
    unless match?(%{upstream_failure: true}, Map.get(summary, :pipeline_stop)) do
      report_failure(state, "timeout", summary.call_deadline_message)
    end
  end

  defp report_bridge_call_deadline(_state, _summary), do: :ok

  # The translator renewed the token of an Authorize step on a 401, or
  # could not (`Proxy.AuthRenewal`).
  defp put_bridge_auth_renewal(parsed, state, summary) do
    case Map.get(summary, :auth_renewal) do
      nil ->
        parsed

      outcome ->
        # An unrenewable call is the Request step's to renew.
        if outcome != :unrenewable, do: report_auth_renewal(state, outcome)
        update_meta(parsed, &ExchangeMetadata.put(&1, :auth_renewal, outcome))
    end
  end

  defp emit_bridge_recording(state, parsed, rec_acc, summary) do
    # Every way the translator's end reaches the owner records here, the
    # body upload's early end among them, so a call's deadline is reported
    # here once.
    report_bridge_call_deadline(state, summary)

    # The upstream spoke HTTP/2, whose header names are lowercase by spec:
    # there is no wire casing to restore (`restore_response_header_case/2`,
    # which `recv_phase/4` feeds on the H1 path and this path never reaches).
    parsed = Map.put(parsed, :response_header_case, %{})

    # The translator applied the rules' response body transformations in its
    # own process; what became of them rides home on the summary.
    parsed =
      case Map.get(summary, :response_body_rewrite) do
        nil -> parsed
        outcome -> record_body_outcome(parsed, :response, outcome)
      end

    parsed =
      parsed
      |> record_step_outcomes(:response, Map.get(summary, :response_step_outcomes, %{}))
      |> update_meta(&ExchangeMetadata.add(&1, :secrets, Map.get(summary, :response_secrets, [])))
      |> update_meta(&ExchangeMetadata.put_phase_us(&1, Map.get(summary, :pipeline_phase_us)))

    parsed =
      case Map.get(summary, :response_original_h1_headers) do
        nil ->
          parsed

        original ->
          put_original_response(parsed, original, Map.get(summary, :response_h1_headers))
      end

    # A rewritten body the translator held in a file comes as a link of its
    # own (`H1ToH2Translator`): the recording links it again, and the
    # exchange releases this name with its other held files.
    parsed =
      case Map.get(summary, :response_rewritten_body) do
        %{body: body, content_type: content_type} ->
          parsed
          |> hold_body(body)
          |> put_rewritten_meta(:response, body, content_type)

        _ ->
          parsed
      end

    parsed = put_bridge_stop(parsed, summary)

    parsed = put_bridge_auth_renewal(parsed, state, summary)

    # nil when the client left before any head existed (feature 038): the
    # translator sent nothing, so nothing is recorded as sent.
    status = summary.status

    # The translator's `finalize/2` reason is `:complete` only when the
    # exchange ran to a clean end (`finalize_reason || :complete`); every
    # other value ({:crash, _}, :idle_timeout, {:upstream_closed, _},
    # {:goaway_refused, _}, {:aborted, _}, {:send_error, _},
    # {:inbound_closed, _}, {:rst_stream, _}) marks a failed exchange whose
    # status the translator defaulted to 502. Flag those so
    # `Recording.emit/2` bypasses the rate-limit/pause gate — failure rows
    # must always reach the monitor (same contract as `failure_ctx/2` on
    # the H1→H1 path).
    failure? = summary.reason != :complete
    passthrough? = passthrough_host?(state, parsed)

    result =
      if passthrough? and not failure? do
        # Same `ignored_hosts` gate as the H1→H1 `emit_recording/4`: no
        # `http_exchanges` row for passthrough hosts, aggregate stats only.
        # No recording links what the exchange held, the translator's link
        # to a rewritten body among it: its files go now.
        emit_passthrough_stats(state, parsed, rec_acc, status || 0)
        tell_redaction(parsed)
        release_held_bodies(parsed)
      else
        do_emit_bridge_recording(state, parsed, rec_acc, summary, status, failure?, passthrough?)
      end

    result
  end

  # A pipeline's answer or failure replaced the upstream's response in the
  # translator (`H1ToH2Translator.answer_in_place/4`): the stop goes on the
  # executions and the upstream's head is kept whole. When On error
  # answered an upstream failure the upstream sent no response, so there
  # is none to keep.
  defp put_bridge_stop(parsed, summary) do
    meta = meta_of(parsed)

    case Map.get(summary, :pipeline_stop) do
      %{upstream_failure: true} = stop ->
        Map.put(parsed, :metadata, LocalAnswer.put_recording(meta, stop))

      %{} = stop ->
        original =
          OriginalResponse.replaced(
            upstream_headers_of(meta) || Map.get(summary, :response_original_h1_headers) || [],
            Map.get(summary, :upstream_status)
          )

        Map.put(parsed, :metadata, %{
          LocalAnswer.put_recording(meta, stop)
          | original_response: original
        })

      # An On error that ran on the upstream failure and did not answer.
      nil ->
        case Map.get(summary, :on_error_stop) do
          nil -> parsed
          stop -> Map.put(parsed, :metadata, LocalAnswer.put_recording(meta, stop))
        end
    end
  end

  defp do_emit_bridge_recording(state, parsed, rec_acc, summary, status, failure?, passthrough?) do
    response_headers = bridge_response_headers(summary, status)
    ctx = build_bridge_recording_ctx(state, parsed, summary, failure?)

    # FR-020 bridge parity: feed the translator-captured body prefix into
    # the recording tee. When the upstream body exceeded
    # `body_inspect_max_bytes`, `response_body_recorded` is a strict
    # prefix of the full upstream bytes — we then bump `tee.total_size`
    # via `append_response_size/2` for the un-captured remainder so the
    # http_exchange row shows the full size with a truncated body
    # content (matches BodyTee threshold-overflow behavior on H1→H1).
    captured = Map.get(summary, :response_body_recorded, <<>>) || <<>>
    recorded_size = byte_size(captured)
    total_size = summary.response_body_size || 0
    remainder = max(total_size - recorded_size, 0)

    result =
      rec_acc
      |> capture_bridge_response_head(response_headers)
      |> put_bridge_sent_headers(Map.get(summary, :response_sent_headers))
      |> Recording.capture_response_data(captured)
      |> append_response_size(remainder)
      |> append_response_trailers(summary.response_h2_trailers)
      |> emit_exchange(ctx, parsed)

    # Failure rows are recorded even for `ignored_hosts` passthrough (the
    # gate above only short-circuits successes) — operators need to
    # diagnose bridge failures from the monitor regardless of routine-
    # recording opt-out. Aggregate passthrough stats still fire for the
    # rollup view, same as `emit_failure_recording/4` on the H1→H1 path.
    if failure? and passthrough? do
      emit_passthrough_stats(state, parsed, rec_acc, status || 0)
    end

    # A pipeline's answer is not the upstream's: no mock or spy capture, but
    # a pipeline test may be captured from it (spec 067).
    case Map.get(summary, :pipeline_stop) do
      nil -> dispatch_auto_mock(result, state, parsed)
      stop -> capture_pipeline_answer(result, state, parsed, stop)
    end

    result
  end

  # The headers the translator wrote itself on the head it sent, in place
  # of what the list declares (`H1ToH2Translator`'s
  # `response_sent_headers`): the row carries what the client got.
  defp put_bridge_sent_headers(acc, nil), do: acc

  defp put_bridge_sent_headers(acc, sent) when is_list(sent),
    do: Recording.put_response_sent_headers(acc, sent)

  # No head ⇒ nothing to capture: `capture_response_headers/2` would stamp
  # the first-byte moment for a head that never existed.
  defp capture_bridge_response_head(acc, nil), do: acc

  defp capture_bridge_response_head(acc, headers),
    do: Recording.capture_response_headers(acc, headers)

  # FR-020 bridge parity: when the translator applied response-header
  # rule transformations, prefer the post-transformation H1 list so
  # the recording reflects what the client actually saw. Prepend
  # `:status` to mimic the H2-decoded shape the recorder expects.
  defp bridge_response_headers(_summary, nil), do: nil

  defp bridge_response_headers(summary, status) do
    cond do
      is_list(Map.get(summary, :response_h1_headers)) and
          summary.response_h1_headers != [] ->
        [{":status", Integer.to_string(status)} | summary.response_h1_headers]

      is_list(summary.response_h2_headers) and summary.response_h2_headers != [] ->
        summary.response_h2_headers

      true ->
        [{":status", Integer.to_string(status)}]
    end
  end

  # Bridge-path recording ctx threads three optional bookkeeping fields
  # alongside `bridge_ctx`, mirroring the H1→H1 `do_emit_recording`
  # path:
  #
  #   * `:metadata` — the exchange's `ExchangeMetadata` (the applied
  #     pipelines, the secret parts…) from `parsed.metadata`, so bridged exchanges
  #     show the same rule-engine bookkeeping in `http_exchanges` as
  #     the regular pool path.
  #   * `:spy_test_info` — built from `summary.spy_result` (the
  #     translator evaluates the spy in its own process, so the result
  #     rides home on the `:exchange_done` summary rather than on the
  #     owner-side recording acc). Drives T098 `test_executions`
  #     persistence.
  defp build_bridge_recording_ctx(state, parsed, summary, _failure?) do
    ctx = bridge_ctx(state, parsed)

    ctx = Map.put(ctx, :metadata, recording_meta(parsed))

    ctx =
      case Map.get(summary, :spy_result) do
        nil -> ctx
        result -> Map.put(ctx, :spy_test_info, spy_test_info_from_result(result))
      end

    # Feature 038: the translator's summary reason IS the termination —
    # `:complete` is delivered, everything else classifies 1:1.
    Map.put(ctx, :termination, bridge_termination(summary.reason))
  end

  # No termination: the bridge ran to completion.
  defp bridge_termination(:complete), do: nil
  defp bridge_termination(nil), do: nil

  # A call's deadline ended the wait: the upstream's time ran out, as when
  # the H1 path answers it (`termination_for_status(504)`).
  defp bridge_termination(:call_deadline), do: {:upstream_aborted, :upstream_timeout}

  # The translator's `{:rst_stream, code}` is set only by
  # `handle_rst_stream_abort/2` — an UPSTREAM reset. The inbound client here
  # speaks HTTP/1.1 and has no way to reset a stream, so it must not go
  # through `Termination`'s client-side RST clause; re-tag it for the side
  # that actually sent it.
  defp bridge_termination({:rst_stream, code}) when is_integer(code),
    do: Termination.classify({:upstream_rst_stream, code})

  defp bridge_termination(reason), do: Termination.classify(reason)

  # A failure while the bridge was still forwarding the CLIENT's request
  # body (`bridge_body_error_status/1` picks the status, this picks the side).
  defp bridge_body_termination(:backpressure_timeout), do: {:upstream_aborted, :upstream_timeout}
  defp bridge_body_termination({:translator_down, _}), do: {:proxy_error, :internal_error}
  defp bridge_body_termination(reason), do: body_read_termination(reason)

  defp emit_bridge_failure_recording(state, parsed, rec_acc, status, body_override, opts \\ []) do
    body = body_override || http_status_body(status)
    termination = Keyword.get_lazy(opts, :termination, fn -> termination_for_status(status) end)
    phase = Keyword.get(opts, :termination_phase, :awaiting_response_head)

    synthesized = [
      {":status", Integer.to_string(status)},
      {"content-type", "text/plain; charset=utf-8"},
      {"content-length", Integer.to_string(byte_size(body))}
    ]

    acc =
      rec_acc
      |> Recording.capture_response_headers(synthesized)
      |> Recording.capture_response_data(body)

    # Always record a row on failure, even for `ignored_hosts` passthrough
    # — mirrors `emit_failure_recording/4` on the H1→H1 path: operators
    # need upstream/bridge failures in the monitor regardless of routine-
    # recording opt-out, and the aggregate passthrough stats still fire
    # for the rollup view.
    ctx =
      bridge_ctx(state, parsed)
      |> Map.put(:termination, Termination.classify(termination))
      |> Map.put(:termination_phase, phase)

    result = emit_exchange(acc, ctx, parsed)

    if passthrough_host?(state, parsed) do
      emit_passthrough_stats(state, parsed, acc, status)
    end

    result
  end

  defp append_response_size(acc, size) do
    # The translator already forwarded body bytes to the inbound socket;
    # we don't have them buffered, but we do have the total count, which
    # is all the recorder needs for `response_body_size`. Recording owns
    # the invariant: bump the tee's `total_size` (marking the inline
    # capture truncated, same as a capture that crossed the tee
    # threshold) AND the wire tally its emit reports — the tee total
    # alone under-reports when the captured prefix was decompressed.
    Recording.append_uncaptured_response_size(acc, size)
  end

  defp append_response_trailers(acc, list) when is_list(list) and list != [] do
    Recording.capture_response_trailers(acc, list)
  end

  defp append_response_trailers(acc, _), do: acc

  defp bridge_ctx(state, parsed) do
    %{
      tenant_id: state.tenant_id,
      client_ip: state.client_ip,
      client_protocol: parsed.version,
      # The whole point of the bridge: upstream side is H2 even though
      # the inbound was H1. This drives the recorded `upstream_protocol`
      # (and the Observatory "Protocol Flow" H1 → H2 / bridge tag).
      upstream_protocol: "HTTP/2",
      alpn_protocol: if(state.upstream_scheme == :https, do: "h2", else: nil),
      inbound_connection_id: state.inbound_connection_id,
      outbound_connection_id: nil,
      auth_method: get_in(state.auth_info || %{}, [:method]),
      client_id: get_in(state.auth_info || %{}, [:client_id]),
      client: RecordedClient.fields(state.auth_info),
      environment: RequestEnvironment.fetch(state.auth_info),
      draft: DraftCall.recorded(state.auth_info),
      simulation: Simulated.of(state.auth_info),
      draft_run?: DraftCall.runs_draft?(state.auth_info),
      record_exchange: recording(state),
      redact_credentials: redact_credentials?(state),
      assistant_traffic: assistant_traffic?(state)
    }
    |> put_reverse_recording_ctx(state, parsed)
  end

  defp do_forward(state, parsed) do
    parsed = put_forwarded_target(state, parsed, :pool)

    # When the inbound request used the absolute-URI proxy form (e.g.
    # `GET https://h/p HTTP/1.1`), the URL's scheme is authoritative for
    # upstream — we MUST honor it regardless of `state.upstream_scheme`
    # (which defaults to the inbound socket's transport-derived scheme:
    # `:http` for plaintext inbound, `:https` for TLS/CONNECT-MITM). Without
    # this, `https://` proxy-form requests open a plaintext upstream socket
    # to a TLS-only peer and silently fail with `:closed`.
    pool_key_scheme = upstream_scheme_for(state, parsed)
    state = %{state | upstream_scheme: pool_key_scheme}

    started_us = System.monotonic_time(:microsecond)
    emit_request_start(state, parsed)

    # Feature 028: select the upstream client identity ONCE, here — the
    # same selection feeds the pool key (via acquire opts) and the dial
    # (H1Connection re-derives and VERIFIES the fingerprint), so
    # connections under different identities can never be interchanged
    # (FR-010). Poisoned identity ⇒ fail closed like any dial failure.
    case acquire_pool(state, parsed, pool_key_scheme) do
      {:ok, pool} ->
        # The pool checkout latency (the Metrics tab's "HTTP/1.1 Pool
        # Checkout" tile, the load-test report's "H1 pool checkout") is
        # emitted by `H1ConnectionPool.transaction/4` from the
        # `checkout_meta` `transact/4` passes: the wait for a worker, not
        # `acquire/5`'s registry lookup, which took microseconds while
        # requests queued for hundreds of milliseconds behind a full pool.
        run_transaction(state, pool, parsed, started_us, pool_key_scheme)

      {:error, reason} ->
        Logger.warning(
          "[H1PoolForwarder] pool acquire failed for #{parsed.host}:#{parsed.port} (#{inspect(reason)})"
        )

        # Recording parity with the success path: operators need to see
        # the failed exchange in the monitor (status, URL, headers) when
        # diagnosing 502s, not just a log line. Drain the inbound body
        # before recording so `request_body_size` reflects what the
        # client actually sent — otherwise an upload that fails at
        # upstream-connect time records a 502 with body_size=0, which
        # masks bandwidth-vs-availability incidents in the monitor.
        {_outcome, acc, state} =
          drain_request_body_to_acc(state, parsed, start_recording(state, parsed))

        # Both the wire and the row carry the concrete dial failure
        # (connection refused / DNS / timeout) instead of a bare
        # "Bad Gateway" — parity with handle_tls_failure/4.
        failure_body = UpstreamFailure.dial_failure_body(parsed.host, parsed.port, reason)
        report_failure(state, failure_type(reason), failure_body)

        emit_failure_recording(state, parsed, acc, 502, failure_body, termination: reason)
        send_error(state, 502, failure_body)
        emit_request_stop(state, parsed, started_us, nil, {:error, {:pool_acquire, reason}})
        {:ok, :close, state}
    end
  end

  # Drain the inbound request body (content-length or chunked) into the
  # recording accumulator without forwarding upstream. Used on early-
  # failure paths (pool acquire / TLS handshake / retry-exhausted) so the
  # recorded `request_body_size` reflects what the client sent, and by
  # the mock-served path (which must consume the body before writing the
  # mock response on a keep-alive socket). Best-effort: socket errors
  # abort the drain — the partial-size in acc is still better than zero.
  #
  # Returns `{outcome, acc, state}`:
  #
  #   * `:complete` — every request-body byte was consumed. Any bytes
  #     remaining in `state.recv_buffer` are PIPELINED next-request bytes
  #     (legal HTTP/1.1) and are preserved for the next loop iteration.
  #   * `:incomplete` — the drain budget expired or the socket errored:
  #     unconsumed body bytes may still be on the wire. A caller that
  #     keeps the connection alive after `:incomplete` would parse
  #     leftover body bytes as the next request line (request smuggling)
  #     — it MUST close instead.
  #   * `:refused` — the chunked framing was malformed. The connection
  #     must close AND the caller should answer 400 rather than a
  #     synthesized success, matching the forward path's refusal for the
  #     same bytes.
  #
  # The previous heuristic (`recv_buffer == <<>>` ⇒ drained) was wrong in
  # both directions: a budget-expired partial drain ends with an empty
  # buffer (false success → smuggling), while a fully-drained body with
  # pipelined bytes ends non-empty (false failure → killed pipelining).
  #
  # Total wall-clock budget is `@drain_budget_ms` (currently 1500ms). The
  # early-failure path holds an inbound socket and (for the retry path)
  # a NimblePool worker; a stalled client that opened the socket, sent
  # headers, then stopped sending would otherwise pin both resources at
  # `@recv_timeout_default` (30s). 1.5s is well within the proxy's
  # outer client-recv budgets while preventing a slow-client DoS that
  # exhausts the H1 pool or accept-worker capacity.
  @drain_budget_ms 1_500

  # The drain budget defaults to `@drain_budget_ms` but may be overridden per
  # call via `state.drain_budget_ms`. Production never sets it (so the 1.5s
  # default stands); the unit test that exercises the budget-expiry outcome
  # sets a tiny value so it doesn't have to wall-clock the full 1.5s.
  defp drain_budget_ms(state), do: Map.get(state, :drain_budget_ms) || @drain_budget_ms

  # Bound on ONE blocking write to the client, the response side of the
  # `@drain_budget_ms` above.
  #
  # That budget stops a client that stops SENDING from pinning a pool worker.
  # A client that stops READING was unbounded: neither listener sets a
  # `send_timeout`, and an accepted socket inherits the listener's options, so
  # `:gen_tcp.send` / `:ssl.send` blocked for ever. `do_proxy_exchange/3` runs
  # INSIDE the NimblePool checkout function, so that writer holds an upstream
  # worker the whole time — 16 such clients (the default pool size) exhaust a
  # pool key. The handler does not trap exits, so the ConnectionTracker sweep
  # did eventually kill it, but only after `connection_idle_timeout_s` (300 s).
  #
  # `send_timeout_close: true` because after a send timeout the number of bytes
  # actually written is unknown: the socket cannot be reused, only closed. The
  # recv path then sees `{:error, :closed}` and takes the normal client-gone
  # route, exactly as `H2HolderCodec.bound_inbound_sends/3` arranges.
  defp bound_inbound_sends(socket, transport) do
    timeout_ms = ProxyHelpers.get_inbound_timeout(:send_timeout_ms, 30_000)
    opts = [send_timeout: timeout_ms, send_timeout_close: true]

    result =
      case transport do
        :tls -> :ssl.setopts(socket, opts)
        :tcp -> :inet.setopts(socket, opts)
      end

    # Not silently discarded, but not fatal either: the TLS-in-TLS transport
    # ignores every option but `:active` (its own callback bounds a send), and
    # a socket the client has already closed answers `{:error, :einval}`.
    if result != :ok do
      Logger.debug("[H1PoolForwarder] could not bound inbound sends: #{inspect(result)}")
    end

    :ok
  end

  # Public (`@doc false`) so the unit tests can pin the outcome semantics
  # (budget expiry ⇒ :incomplete, pipelined leftover ⇒ :complete) without
  # standing up the full mock-serving loop.
  @doc false
  @spec drain_request_body_to_acc(map(), map(), term()) ::
          {:complete | :incomplete | :refused, term(), map()}
  def drain_request_body_to_acc(state, %{body_mode: :none}, acc), do: {:complete, acc, state}

  def drain_request_body_to_acc(state, %{body_mode: :content_length} = parsed, acc) do
    deadline = System.monotonic_time(:millisecond) + drain_budget_ms(state)
    do_drain_cl(state, parsed.content_length, acc, deadline)
  end

  def drain_request_body_to_acc(state, %{body_mode: :chunked}, acc) do
    deadline = System.monotonic_time(:millisecond) + drain_budget_ms(state)

    do_drain_chunked(
      state,
      H1ChunkedDecoder.new(unwrap: true),
      acc,
      deadline
    )
  end

  defp drain_remaining_ms(deadline) do
    max(deadline - System.monotonic_time(:millisecond), 0)
  end

  defp do_drain_cl(state, 0, acc, _deadline), do: {:complete, acc, state}

  defp do_drain_cl(state, remaining, acc, deadline) when remaining > 0 do
    case state.recv_buffer do
      <<>> ->
        case drain_remaining_ms(deadline) do
          0 ->
            {:incomplete, acc, state}

          budget ->
            case do_recv_inbound(state, 0, budget) do
              {:ok, bytes} ->
                do_drain_cl(%{state | recv_buffer: bytes}, remaining, acc, deadline)

              {:error, _} ->
                {:incomplete, acc, state}
            end
        end

      buf ->
        take = min(byte_size(buf), remaining)
        {chunk, rest} = {binary_part(buf, 0, take), binary_part(buf, take, byte_size(buf) - take)}
        acc = Recording.capture_request_data(acc, chunk)
        do_drain_cl(%{state | recv_buffer: rest}, remaining - take, acc, deadline)
    end
  end

  defp do_drain_chunked(state, decoder, acc, deadline) do
    case H1ChunkedDecoder.feed(decoder, state.recv_buffer) do
      {:done, decoded, leftover, _trailers} ->
        acc =
          if byte_size(decoded) > 0,
            do: Recording.capture_request_data(acc, decoded),
            else: acc

        # `leftover` is pipelined next-request bytes — keep them buffered.
        {:complete, acc, %{state | recv_buffer: leftover}}

      {:more, decoded, new_decoder} ->
        acc =
          if byte_size(decoded) > 0,
            do: Recording.capture_request_data(acc, decoded),
            else: acc

        case drain_remaining_ms(deadline) do
          0 ->
            {:incomplete, acc, %{state | recv_buffer: <<>>}}

          budget ->
            case do_recv_inbound(%{state | recv_buffer: <<>>}, 0, budget) do
              {:ok, more} ->
                do_drain_chunked(%{state | recv_buffer: more}, new_decoder, acc, deadline)

              {:error, reason} ->
                Logger.debug(
                  "[H1PoolForwarder] stopped draining a chunked request body for recording: " <>
                    "#{inspect(reason)}"
                )

                {:incomplete, acc, %{state | recv_buffer: <<>>}}
            end
        end

      {:error, reason} ->
        # Malformed chunked framing — a refusal, not a mere partial drain:
        # the forward path answers 400 for these same bytes, and the mock
        # path must not serve a 200 over them (F10 status parity between
        # the mocked and unmocked doors). The caller answers 400 and closes,
        # so this log line is the only record of WHICH framing rule the
        # client broke.
        Logger.warning(
          "[H1PoolForwarder] malformed chunked request body while draining for a " <>
            "mocked response: #{inspect(reason)} — refusing with 400"
        )

        {:refused, acc, state}
    end
  end

  # Selects the upstream client identity and acquires the pool keyed on it.
  # Re-run in full on a `:noproc` re-acquire: the settings save that stopped
  # the pool may have changed the pool size or identity, and a re-acquire with
  # the pre-save options would spawn the replacement pool with stale settings.
  defp acquire_pool(state, parsed, pool_key_scheme) do
    with {:ok, pool_opts} <- select_client_identity(state, parsed, pool_key_scheme) do
      H1ConnectionPool.acquire(
        state.tenant_id,
        parsed.host,
        parsed.port,
        pool_key_scheme,
        pool_opts
      )
    end
  end

  defp run_transaction(state, pool, parsed, started_us, pool_key_scheme) do
    pool
    |> transact(state, parsed, pool_key_scheme)
    |> transaction_result(state, pool, parsed, started_us, pool_key_scheme)
  end

  defp transact(pool, state, parsed, pool_key_scheme) do
    H1ConnectionPool.transaction(
      pool,
      fn %H1Connection{} = conn -> do_proxy_exchange(state, conn, parsed) end,
      # The tenant's `http1_pool_timeout_ms`, else the installation's.
      tenant_pool_checkout_timeout_ms(state.tenant_id),
      # The pool can be torn down between `acquire/5` and the checkout
      # (`stop_tenant/1` on a settings save); the pool re-acquires once
      # through this and runs the exchange exactly once.
      reacquire: fn -> acquire_pool(state, parsed, pool_key_scheme) end,
      checkout_meta: base_meta(state, parsed),
      # A Request step's call's checkouts wait no longer than its deadline:
      # past it the caller stops this handler, and the exchange its step
      # names is never recorded. Ended there, the wait answers 504 and is
      # recorded (`answer_checkout_past_deadline/3`).
      deadline: call_deadline(state)
    )
  end

  # The upstream rejected an Authorize step's token: renewed, the request
  # goes out once more on a transaction of its own (with its own pre-send
  # retry); not, the client gets the held 401 (`hold_for_renewal/7`).
  defp transaction_result(
         {:ok, {:renew_authorization, held, state}},
         _state,
         pool,
         parsed,
         started_us,
         pool_key_scheme
       ) do
    trace_id = Map.get(parsed, :trace_id) || Map.get(parsed, :exchange_record_id)

    case AuthRenewal.renew(state.tenant_id, held.entry, parsed.headers, trace_id: trace_id) do
      {:ok, headers, directive} ->
        report_auth_renewal(state, :renewed)
        AuthRenewal.resent(state.tenant_id, held.entry)
        parsed = with_renewed_token(parsed, headers, directive)
        run_transaction(state, pool, parsed, started_us, pool_key_scheme)

      {:error, _detail} ->
        report_auth_renewal(state, :failed)

        state
        |> answer_held_response(parsed, held)
        |> transaction_result(state, pool, parsed, started_us, pool_key_scheme)
    end
  end

  defp transaction_result(result, state, _pool, parsed, started_us, _pool_key_scheme) do
    case result do
      {:ok, {decision, state, status}} ->
        emit_request_stop(state, parsed, started_us, status, :ok)
        {:ok, decision, state}

      {:error, :pool_full} ->
        if past_call_deadline?(state),
          do: answer_checkout_past_deadline(state, parsed, started_us),
          else: answer_pool_full(state, parsed, started_us)

      {:error, {:retry_exhausted, inner} = reason} ->
        answer_retry_exhausted(state, parsed, started_us, reason, inner)

      {:error, reason} ->
        answer_transaction_error(state, parsed, started_us, reason)
    end
  end

  defp answer_checkout_past_deadline(state, parsed, started_us) do
    acc = start_recording(state, parsed)

    # As `answer_pool_full/3`: an On error step's answer is a served request.
    case past_call_deadline_answer(state, parsed, acc, :checkout) do
      {:answered, status} ->
        emit_request_stop(state, parsed, started_us, status, :ok)

      {:sent, status} ->
        emit_request_stop(state, parsed, started_us, status, {:error, :call_deadline})
    end

    {:ok, :close, state}
  end

  # `checkout_full` is counted by `H1ConnectionPool.transaction/4` itself,
  # from the `checkout_meta` `transact/4` passes.
  defp answer_pool_full(state, parsed, started_us) do
    # Name WHICH capacity gate fired — pool-full, stream-budget, and
    # connect-gate 503s were previously indistinguishable on the wire
    # and in the monitor.
    failure_body =
      "Service unavailable - HTTP/1.1 connection pool for " <>
        "#{parsed.host}:#{parsed.port} is exhausted, retry shortly"

    acc = start_recording(state, parsed)

    case on_error_answer(
           state,
           parsed,
           acc,
           "unavailable",
           503,
           failure_body,
           termination_for_status(503)
         ) do
      {:answered, status} ->
        emit_request_stop(state, parsed, started_us, status, :ok)

      {:none, parsed} ->
        emit_failure_recording(state, parsed, acc, 503, failure_body)
        send_error(state, 503, failure_body)
        emit_request_stop(state, parsed, started_us, nil, {:error, :pool_full})
    end

    {:ok, :close, state}
  end

  defp answer_retry_exhausted(state, parsed, started_us, reason, inner) do
    # Every attempt hit a transient transport error at send-request
    # time (e.g. H1 forced against an H2-only upstream — socket
    # closes immediately). Inner phases returned `:retry` without
    # emitting a recording, expecting the next attempt to succeed.
    # When retries run out, no row was ever written — fill that gap
    # here so operators see the 502 in the monitor.
    Logger.warning("[H1PoolForwarder] transaction failed: #{failure_text(reason)}")
    failure_body = upstream_502_body(parsed, inner)
    acc = start_recording(state, parsed)

    case on_error_answer(state, parsed, acc, failure_type(inner), 502, failure_body, inner) do
      {:answered, status} ->
        emit_request_stop(state, parsed, started_us, status, :ok)
        {:ok, :close, state}

      {:none, parsed} ->
        emit_failure_recording(state, parsed, acc, 502, failure_body, termination: inner)
        send_error_safe(state, 502, failure_body)
        emit_request_stop(state, parsed, started_us, nil, {:error, reason})
        {:error, reason}
    end
  end

  defp answer_transaction_error(state, parsed, started_us, reason) do
    # Keep at warning. If upstream goes from "1% transient closes"
    # to "30% closes", operators need to see that — the rate is the
    # signal, not the absence of warnings. Aggregation belongs in
    # telemetry, not in log filtering.
    Logger.warning("[H1PoolForwarder] transaction failed: #{failure_text(reason)}")
    # Inner phase functions emit the failure recording with the
    # captured-so-far accumulator (headers + any partial body) before
    # returning the error here. Do NOT re-emit at this layer — that
    # would double-record. The body matches what the inner phase
    # recorded: both derive from the same `reason` via
    # `request_failure_status/1` + `request_failure_body/2`.
    case request_failure_answer(state, parsed, reason) do
      :none -> :ok
      {status, headers, body} -> send_error_safe(state, status, body, headers)
    end

    emit_request_stop(state, parsed, started_us, nil, {:error, reason})
    {:error, reason}
  end

  # Client-facing 502 body carrying the concrete upstream failure. Inner
  # exchange phases record this string into the exchange row and
  # `run_transaction`'s error arm sends the same string on the wire —
  # deriving both from the same `reason` keeps the monitor's view equal
  # to what the client received.
  defp upstream_502_body(parsed, reason) do
    "Upstream request failed for #{parsed.host}:#{parsed.port} - " <>
      UpstreamFailure.describe(reason)
  end

  # `H1ChunkedDecoder` framing errors, tagged with the side of the exchange
  # they came from. The SAME reasons arise reading the client's request body
  # and reading the upstream's response body, and they mean opposite things:
  # the request side is the client's fault (400), the response side is the
  # upstream's (502). Only the request-body pump calls this, so an untagged
  # reason reaching `request_failure_status/1` is by construction not a client
  # framing error.
  @client_framing_reasons [
    :invalid_chunk_size,
    :invalid_chunk_ext,
    :chunk_size_line_too_long,
    :missing_chunk_crlf,
    :malformed_trailer,
    # A field forbidden in a trailer section (RFC 9110 §6.5.1). Request-side
    # that is the client's fault (400); the same reason off the response body
    # is the upstream's (502), which the untagged path already answers.
    :forbidden_trailer_field,
    :trailer_section_too_long
  ]

  defp classify_request_body_error(reason) when reason in @client_framing_reasons do
    {:client_framing, reason}
  end

  defp classify_request_body_error(reason), do: reason

  defp request_failure_status({:client_framing, _}), do: 400
  # A streaming step could not go on with the client's body: its bytes.
  defp request_failure_status({:stream_filter_failed, _}), do: 400
  # The request body never completed — the client went silent or dripped
  # under the tenant's rate floor. Its fault, on THIS hop: 408, shared with
  # the other doors through `BodyRateFloor` so they cannot drift.
  defp request_failure_status(:inbound_body_timeout), do: BodyRateFloor.refusal_status()
  defp request_failure_status(:inbound_body_too_slow), do: BodyRateFloor.refusal_status()
  # The client went away mid-upload (feature 038, FR-006): nothing to send,
  # nothing to blame the upstream for. `:none` = no status line at all.
  defp request_failure_status({:inbound_recv_failed, _}), do: :none
  defp request_failure_status(_), do: 502

  # Two things were wrong with answering `502 upstream unreachable` here, and
  # they are separable (F10 in docs/CONFORMANCE_FINDINGS.md). The request
  # should have been refused — that is the chunk-size grammar, fixed in
  # `H1ChunkedDecoder.parse_chunk_size/1`. But even with a malformed body we
  # forwarded, blaming a named backend for bytes the CLIENT sent is misleading
  # in a log — it makes a client-side defect look like an infrastructure
  # incident, which is how real outages get misdiagnosed — and the 502 body
  # quotes the upstream's address, a small information leak on a failure the
  # upstream had no part in.
  defp request_failure_body(_parsed, {:client_framing, reason}) do
    "Bad request - invalid chunked message framing (#{reason})"
  end

  defp request_failure_body(_parsed, {:stream_filter_failed, error}) do
    "Bad request - a pipeline step could not read the request body (#{error.message})"
  end

  defp request_failure_body(_parsed, reason)
       when reason in [:inbound_body_timeout, :inbound_body_too_slow],
       do: BodyRateFloor.refusal_body(reason)

  defp request_failure_body(parsed, reason), do: upstream_502_body(parsed, reason)

  # What the client gets for a request that failed while its body was
  # forwarded: `{status, headers, body}`, or `:none` when the client is
  # gone. A streaming step's own failure fails closed as a held body's does,
  # with the pipeline error answer (`Runner.fail_closed_answer/3`); anything
  # else is a text body naming the reason.
  defp request_failure_answer(state, parsed, {:pipeline_failed, error}) do
    request = %{
      id: Map.get(parsed, :exchange_record_id),
      tenant_id: state.tenant_id,
      headers: headers_list_to_map(parsed.headers)
    }

    type = PipelineHook.fail_closed_type(request, request, nil)
    answer = PipelineHook.fail_closed_answer(error, request, type)
    {answer.status, answer.headers, answer.body}
  end

  defp request_failure_answer(_state, parsed, reason) do
    case request_failure_status(reason) do
      :none -> :none
      status -> {status, @text_error_headers, request_failure_body(parsed, reason)}
    end
  end

  # Runs inside the NimblePool checkout fn — this IS the codec process.
  # Threads the H1Connection struct through every operation; socket I/O
  # is direct (no GenServer.call). Returns one of the contracted shapes
  # for `H1ConnectionPool.transaction/3`:
  #
  #   {:ok, {decision, state, status}, conn}  — keep conn in pool
  #   {:close, {decision, state, status}, conn} — drop conn (close-delim, drain failed);
  #                                              the pool closes it and its row
  #   {:retry, reason, conn}                   — drop conn, run once more on a fresh worker
  #   {:error, reason, conn}                   — drop conn, codec sends 502
  #
  # Every drop returns the conn: a worker checked out unconnected is dialed
  # here, so only this copy of it can close the socket and its
  # `outbound_connections` row (`H1ConnectionPool.run_checked_out/3`).
  defp do_proxy_exchange(state, conn, parsed) do
    acc = start_recording(state, parsed)

    # Put the row on the monitor before a single byte goes upstream — the
    # completed exchange replaces it under the same id. A retry re-enters here
    # and re-broadcasts that same id, which updates the row rather than adding
    # a second one (see `read_request_head/1`).
    Recording.emit_pending(acc, pending_recording_ctx(state, parsed))

    # Feature 026 (T023): reverse-mode Host rewrite + X-Forwarded-*
    # injection, applied to the wire bytes at the last moment before the
    # upstream send. Pure function of (state, parsed) — the `{:retry, _}`
    # path re-enters here with the same `parsed`, recomputing an identical
    # block. Identity when `state.reverse` is nil.
    #
    # Before it, the client's `Connection`, `Keep-Alive` and the upgrade
    # offer are dropped (`strip_hop_lines/1`; the fields `Connection` names
    # left at parse); otherwise the forward path sends the client's
    # `parsed.headers_block` bytes as they came.
    reserved = reserved_headers(state, parsed)

    upstream_headers_block =
      state
      |> reverse_upstream_headers_block(%{
        parsed
        | headers_block: strip_hop_lines(parsed.headers_block)
      })
      |> strip_reserved_lines(reserved)

    # The request leaves the proxy here: the secret references the
    # pipeline steps left in the head are resolved now, after the recording
    # took the head as the steps left it (`Pipelines.WireSecrets`). A
    # retry re-enters with the same `parsed` and resolves again.
    case PipelineHook.resolve_head(
           parsed.request_line,
           upstream_headers_block,
           secret_owner(state),
           Map.get(parsed, :secret_token)
         ) do
      {:ok, request_line, upstream_headers_block} ->
        reserved_lines = for {name, value} <- reserved, do: [name, ": ", value, "\r\n"]

        head = [reserved_lines | upstream_headers_block]
        send_request_head(state, conn, parsed, acc, request_line, head)

      {:error, reason} ->
        secret_reference_failure(state, conn, parsed, acc, reason)
    end
  end

  # A secret reference the head holds could not be resolved: nothing was
  # sent; the exchange is recorded as a 502 and the client told so. The
  # message names the reference, never a value.
  defp secret_reference_failure(state, conn, parsed, acc, reason) do
    Logger.error(
      "[H1PoolForwarder] secret reference in the request to " <>
        "#{parsed.host}:#{parsed.port}: #{reason}"
    )

    failure_body =
      "Bad gateway - a secret reference in the request could not be resolved: #{reason}"

    emit_failure_recording(state, parsed, acc, 502, failure_body,
      termination: {:proxy_error, :internal_error}
    )

    send_error(state, 502, failure_body)
    {:close, {:close, state, 502}, conn}
  end

  # The dial failures a dial deadline ends with (`H1Connection.put_dial_deadline/2`):
  # the TCP connect, the TLS connect gate's wait, the handshake.
  @dial_timeouts [
    {:connect_failed, :timeout},
    {:tls_connect_failed, :connect_gate_timeout},
    {:tls_connect_failed, :timeout}
  ]

  defp send_request_head(state, conn, parsed, acc, request_line, upstream_headers_block) do
    # The first `send_request_head` is the canonical "is this socket
    # still alive?" probe. If it fails with a transient transport
    # error (mostly :closed / :tls_closed from a stale keep-alive
    # connection that the upstream silently dropped), we haven't
    # consumed any inbound bytes yet — safe to ask the pool to retry
    # with a fresh worker. Mirrors legacy `:retry_with_fresh_upstream`.
    #
    # A Request step's call dials under its deadline (`call_deadline/1`): a
    # dial the deadline ended answers 504 and is recorded, where its own
    # timeouts (the connect timeout, the TLS connect gate's wait) outlasted
    # the call and the caller stopped this handler first, with nothing
    # recorded of the exchange its step named.
    conn = H1Connection.put_dial_deadline(conn, call_deadline(state))

    # A retry finds the same body bytes again: they stay in `parsed` or in
    # the state's `recv_buffer`, which a `{:retry, _}` leaves as it was.
    body = request_body_in_hand(state, parsed)

    case H1Connection.send_request_head(conn, request_line, upstream_headers_block, body) do
      {:error, reason, conn} when reason in @dial_timeouts ->
        if past_call_deadline?(state),
          do: answer_past_call_deadline(state, conn, parsed, acc, :dial),
          else: dial_timeout_failure(state, conn, parsed, acc, reason)

      {:ok, conn} ->
        # The upstream's wait in a reverse site's `Server-Timing` runs from here.
        parsed = Map.put(parsed, :upstream_sent_mono, System.monotonic_time(:microsecond))
        continue_exchange(state, conn, parsed, acc, body)

      {:error, reason, conn}
      when reason in [:closed, :tls_closed, :enotconn, :ehostunreach, :epipe, :econnreset] ->
        # T105: :epipe / :econnreset close the BFF parity gap — a stale
        # pooled socket whose first write surfaces these (rather than
        # :closed) must retry on a fresh worker, not 502. No inbound
        # bytes consumed yet, so the retry is safe.
        {:retry, reason, conn}

      {:error, {:tls_alert, _} = reason, conn} ->
        {:retry, reason, conn}

      {:error, {:tls_connect_failed, _} = reason, conn} ->
        handle_tls_failure(state, conn, parsed, acc, reason)

      {:error, reason, conn} ->
        answer_upstream_send_failure(state, conn, parsed, acc, reason)
    end
  end

  # The start of the request body the proxy already has when the head goes
  # out, sent in the head's own write (`H1Connection.send_request_head/4`):
  # a body held in memory, whole, or what of a Content-Length body was read
  # along with its head. Nothing is waited for. A body in a file, one the
  # steps stream and a chunked one follow the head in writes of their own.
  defp request_body_in_hand(_state, %{prebuffered_body: body}) when is_binary(body), do: body
  defp request_body_in_hand(_state, %{prebuffered_body: {:inline, body}}), do: body
  defp request_body_in_hand(_state, %{prebuffered_body: _file}), do: <<>>
  defp request_body_in_hand(_state, %{streamed_request: _plan}), do: <<>>

  defp request_body_in_hand(state, %{body_mode: :content_length, content_length: length}),
    do: binary_part(state.recv_buffer, 0, min(length, byte_size(state.recv_buffer)))

  defp request_body_in_hand(_state, _parsed), do: <<>>

  # A dial that ran out of its own time, not the call's: as before.
  defp dial_timeout_failure(
         state,
         conn,
         parsed,
         acc,
         {:tls_connect_failed, :connect_gate_timeout}
       ),
       do: answer_connect_gate_shed(state, conn, parsed, acc)

  defp dial_timeout_failure(state, conn, parsed, acc, {:tls_connect_failed, _} = reason),
    do: handle_tls_failure(state, conn, parsed, acc, reason)

  defp dial_timeout_failure(state, conn, parsed, acc, reason),
    do: answer_upstream_send_failure(state, conn, parsed, acc, reason)

  # Whether the forward side's deadline for a Request step's call has
  # passed (`call_deadline/1`); never on a client's connection.
  defp past_call_deadline?(state) do
    case call_deadline(state) do
      deadline when is_integer(deadline) -> deadline - System.monotonic_time(:millisecond) <= 0
      nil -> false
    end
  end

  # A Request step's call whose deadline ended the dial (`:dial`) or the
  # wait for a pool worker (`:checkout`): 504 and type `timeout`, as when
  # it ends the wait for a response head, recorded with the exchange's
  # pipelines before the caller stops this handler.
  defp answer_past_call_deadline(state, conn, parsed, acc, wait) do
    {_how, status} = past_call_deadline_answer(state, parsed, acc, wait)
    {:close, {:close, state, status}, conn}
  end

  # `{:answered, status}` when an On error step answered, `{:sent, 504}`
  # when the proxy's own 504 went out, recorded by `record` (the bridge's
  # `emit_bridge_failure_recording/5` when its start was cut).
  defp past_call_deadline_answer(state, parsed, acc, wait, record \\ &emit_failure_recording/5) do
    failure_body =
      "Gateway timeout - upstream #{parsed.host}:#{parsed.port} " <>
        "#{deadline_wait_words(wait)} before the deadline of the step that made this call"

    Logger.warning(
      "[H1PoolForwarder] #{failure_body} (tenant=#{state.tenant_id}, " <>
        "method=#{parsed.method})"
    )

    # The deadline has passed and the caller stops this handler shortly:
    # a body still on the socket is not drained (it could outlast that and
    # lose the recording); only a prebuffered one is kept.
    acc = capture_prebuffered_request_body(parsed, acc)

    case on_error_answer(
           state,
           parsed,
           acc,
           "timeout",
           504,
           failure_body,
           termination_for_status(504)
         ) do
      {:answered, status} ->
        {:answered, status}

      {:none, parsed} ->
        record.(state, parsed, acc, 504, failure_body)
        send_error(state, 504, failure_body)
        {:sent, 504}
    end
  end

  defp deadline_wait_words(:dial), do: "could not be reached"
  defp deadline_wait_words(:upload), do: "did not take the request body"
  defp deadline_wait_words(:checkout), do: "had no free connection"

  defp answer_connect_gate_shed(state, conn, parsed, acc) do
    # TLS connect gate shed — the node is at its outbound-handshake
    # concurrency bound. A load-shed, not a TLS/certificate failure:
    # no certificate_errors row, and the client gets the SAME retryable
    # 503 the pool_full path sends — send_error/2 carries the
    # Retry-After header (retry_after_headers/1 is its single source;
    # send_inbound_status would silently omit it). A 502 via
    # handle_tls_failure would read as an upstream fault and file a
    # bogus cert error.
    failure_body =
      "Service unavailable - outbound TLS handshake concurrency " <>
        "limit reached, retry shortly"

    case on_error_answer(
           state,
           parsed,
           acc,
           "unavailable",
           503,
           failure_body,
           termination_for_status(503)
         ) do
      {:answered, status} ->
        {:close, {:close, state, status}, conn}

      {:none, parsed} ->
        emit_failure_recording(state, parsed, acc, 503, failure_body)
        send_error(state, 503, failure_body)
        {:close, {:close, state, 503}, conn}
    end
  end

  defp answer_upstream_send_failure(state, conn, parsed, acc, reason) do
    # Drain the request body before recording so `request_body_size`
    # reflects what the client uploaded — early-failure paths
    # (connect refused, etc.) otherwise record body_size=0 even
    # when the client streamed megabytes. For the prebuffer path the
    # body is already in `parsed.prebuffered_body` (NOT on the socket
    # anymore) — draining would consume the next pipelined request, so
    # capture the buffered bytes directly instead.
    acc = capture_failed_request_body(state, parsed, acc)

    failure_body = upstream_502_body(parsed, reason)

    case on_error_answer(state, parsed, acc, failure_type(reason), 502, failure_body, reason) do
      {:answered, status} ->
        {:close, {:close, state, status}, conn}

      {:none, parsed} ->
        # `run_transaction`'s error arm sends the same string on the wire.
        emit_failure_recording(state, parsed, acc, 502, failure_body, termination: reason)
        {:error, reason, conn}
    end
  end

  defp capture_failed_request_body(state, parsed, acc) do
    case parsed do
      %{prebuffered_body: _} ->
        capture_prebuffered_request_body(parsed, acc)

      _ ->
        {_outcome, acc, _state} = drain_request_body_to_acc(state, parsed, acc)
        acc
    end
  end

  defp capture_prebuffered_request_body(%{prebuffered_body: raw_body} = parsed, acc) do
    capture_request_body(
      acc,
      recordable_request_body(parsed, raw_body),
      # Upload finished at prebuffer time; the failed dial that
      # brought us here is not upload time.
      Map.get(parsed, :body_received_mono)
    )
  end

  defp capture_prebuffered_request_body(_parsed, acc), do: acc

  # The error type an upstream failure has in On error.
  defp failure_type({:tls_connect_failed, _}), do: "tls"
  defp failure_type({:tls_alert, _}), do: "tls"
  # The SSRF guard reports a name it could not resolve under the same tag
  # as an address it refused; only the refusal is `blocked`.
  defp failure_type({:ssrf_blocked, :dns_resolution_failed}), do: "connection"
  defp failure_type({:ssrf_blocked, _}), do: "blocked"
  defp failure_type({:self_loop, _host, _port}), do: "blocked"
  defp failure_type(:timeout), do: "timeout"
  defp failure_type({:timeout, _}), do: "timeout"
  defp failure_type(_reason), do: "connection"

  # Upstream TLS handshake failed (self-signed cert, bad CA, hostname
  # mismatch, etc.). Record into `certificate_errors` so operators see
  # the failure in the monitor with `host`/`port`/`error_type` context,
  # and send the inbound client a 502 with a TLS-specific body so the
  # client can tell "verification failed" from a generic upstream 502.
  defp handle_tls_failure(state, conn, parsed, acc, {:tls_connect_failed, ssl_reason}) do
    {error_type, error_message} = classify_upstream_tls_error(ssl_reason)

    if state.tenant_id do
      # Async: the retry ladder sleeps, and this is the forwarder process
      # the inbound client is waiting on for its 502.
      _ =
        CertificateErrorRecorder.create_async(%{
          tenant_id: state.tenant_id,
          host: parsed.host,
          port: parsed.port,
          error_direction: :upstream,
          error_type: error_type,
          error_message: error_message,
          inbound_connection_id: state.inbound_connection_id,
          occurred_at: DateTime.utc_now()
        })
    end

    body = "TLS handshake failed for #{parsed.host}:#{parsed.port} - #{error_message}"

    case on_error_answer(
           state,
           parsed,
           acc,
           "tls",
           502,
           body,
           {:upstream_aborted, :upstream_tls_error}
         ) do
      {:answered, status} ->
        {:close, {:close, state, status}, conn}

      {:none, parsed} ->
        emit_failure_recording(state, parsed, acc, 502, body,
          termination: {:upstream_aborted, :upstream_tls_error}
        )

        send_inbound_status(state, 502, body)
        {:close, {:close, state, 502}, conn}
    end
  end

  # Classification moved to the shared `UpstreamFailure` module (the
  # WebSocket upgrade path needs it too and must not depend on an HTTP
  # forwarder). Kept as a delegate because `H2HolderCodec` and tests
  # reach it through this module's public (`@doc false`) API.
  @doc false
  defdelegate classify_upstream_tls_error(reason),
    to: Alternera.Proxy.UpstreamFailure,
    as: :classify_tls_error

  # Send a custom-body error response to the inbound client. Mirrors the
  # canned `send_error/2` wire format but lets callers supply a status-
  # specific body (e.g. TLS handshake details) so the client can
  # discriminate failure modes without parsing the proxy's logs.
  defp send_inbound_status(state, code, body) do
    response =
      "HTTP/1.1 #{code} #{http_status_reason(code)}\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n" <>
        "Content-Type: text/plain; charset=utf-8\r\n" <>
        draft_lines(state) <>
        "Connection: close\r\n\r\n" <> body

    _ = send_inbound(state, response)
    :ok
  end

  # T103: body-inspection prebuffer path. The matcher already ran in
  # `inspect_body_then_forward/2` against the buffered body and fired no
  # mock, so the buffered raw body is replayed to upstream verbatim. No
  # inspection buffer here — it was completed (and telemetry emitted)
  # before this point.
  # The request body could not be forwarded. These bytes came from the
  # CLIENT: a framing error in them is a 400, and `run_transaction`'s error
  # arm has to know that too — it is what puts the status on the wire, and
  # the same decoder reasons arise on the RESPONSE side, where they genuinely
  # are a 502. Wrapping (`classify_request_body_error/1`) is what tells the
  # two apart; a bare reason there is indistinguishable from an upstream that
  # framed badly.
  defp record_request_body_failure(state, conn, parsed, acc, reason) do
    reason = classify_request_body_error(reason)
    termination = Termination.classify(reason)

    case request_failure_answer(state, parsed, reason) do
      :none ->
        # The client is gone: nothing is sent, so the row carries no
        # status — only who left and when (feature 038, FR-006).
        emit_failure_recording_with_status(state, parsed, acc, termination,
          termination_phase: :request_body
        )

      {status, _headers, body} ->
        emit_failure_recording(
          state,
          parsed,
          acc,
          status,
          body,
          termination: termination,
          termination_phase: :request_body
        )
    end

    {:error, reason, conn}
  end

  # `sent` is what of the body went out with the head
  # (`request_body_in_hand/2`): of a held body all or nothing.
  defp continue_exchange(state, conn, %{prebuffered_body: raw_body} = parsed, acc, sent) do
    case send_prebuffered(conn, if(sent == <<>>, do: raw_body, else: <<>>)) do
      {:ok, conn} ->
        acc =
          capture_request_body(
            acc,
            recordable_request_body(parsed, raw_body),
            # Upload finished at prebuffer time; the upstream dial + send
            # that just happened are not upload time.
            Map.get(parsed, :body_received_mono)
          )

        recv_phase(state, conn, parsed, acc)

      {:error, reason, conn} ->
        # The whole body is buffer-resident (no inbound bytes consumed from
        # the client socket), so replaying it on a fresh worker is safe —
        # same rationale as the non-prebuffered clause's `body_mode == :none`
        # retry below, where replayability comes from body-absence instead.
        if transient_transport_error?(reason) do
          {:retry, reason, conn}
        else
          emit_failure_recording(state, parsed, acc, 502, upstream_502_body(parsed, reason),
            termination: reason
          )

          {:error, reason, conn}
        end
    end
  end

  # A body whose steps all stream (`stream_request/3`): each decoded piece
  # the client sends goes through the steps' filters to the upstream as a
  # chunk. The upstream has the body as it arrives; it is never re-sent.
  defp continue_exchange(state, conn, %{streamed_request: plan} = parsed, acc, _sent) do
    case pump_streamed_request(start_body_floor(state), conn, parsed, acc, plan) do
      {:ok, state, conn, parsed, acc} ->
        recv_phase(state, conn, parsed, acc)

      {:error, {:stream_filter_failed, failure}, conn} ->
        {parsed, reason} = streamed_failed(parsed, plan, :request, failure)
        record_request_body_failure(state, conn, parsed, acc, reason)

      {:error, reason, conn} ->
        record_request_body_failure(state, conn, parsed, acc, reason)
    end
  end

  # The body streams to the upstream as it arrives. A body that decides
  # which test matches never gets here unread: `dispatch_after_pipelines/2` read
  # it first, and the clause above replays it.
  defp continue_exchange(state, conn, parsed, acc, sent) do
    {state, acc, unsent} = past_sent_body(state, parsed, acc, sent)

    case stream_request_body(state, conn, unsent, acc) do
      {:ok, state, conn, acc} ->
        recv_phase(state, conn, parsed, acc)

      {:error, reason, conn} ->
        # Body streaming failed — if it was a transient transport error
        # AND we hadn't started consuming inbound (body_mode :none),
        # safe to retry. For body requests, partial inbound may have
        # been read so retry isn't safe.
        if parsed.body_mode == :none and transient_transport_error?(reason) do
          {:retry, reason, conn}
        else
          record_request_body_failure(state, conn, parsed, acc, reason)
        end
    end
  end

  # The exchange after `sent` left `recv_buffer` with the head: recorded,
  # and `stream_request_body/4` sends what remains of the length.
  defp past_sent_body(state, parsed, acc, <<>>), do: {state, acc, parsed}

  defp past_sent_body(state, parsed, acc, sent) do
    size = byte_size(sent)
    rest = binary_part(state.recv_buffer, size, byte_size(state.recv_buffer) - size)

    {%{state | recv_buffer: rest}, Recording.capture_request_data(acc, sent),
     %{parsed | content_length: parsed.content_length - size}}
  end

  defp pump_streamed_request(state, conn, parsed, acc, plan) do
    out_spool = streamed_request_spool(state, parsed)

    reader =
      case parsed.body_mode do
        :content_length -> {:length, parsed.content_length}
        :chunked -> {:chunked, H1ChunkedDecoder.new(unwrap: true)}
      end

    # Every failure carries the spool as it last stood (`out`): one that
    # has spilled to a file since it was opened is discarded with its file.
    with {:ok, first, filters} <- streamed_start(plan) |> with_spool(conn, out_spool),
         {:ok, conn, out} <-
           state |> send_streamed_upstream(conn, out_spool, first) |> aborting(filters),
         {:ok, state, conn, acc, filters, out, trailers} <-
           pump_streamed_pieces(state, conn, reader, acc, filters, out),
         {:ok, last, summaries} <- streamed_finish(filters) |> with_spool(conn, out),
         {:ok, conn, out} <- send_streamed_upstream(state, conn, out, last),
         {:ok, conn} <- send_streamed_eof(conn, trailers, out) do
      type = plan.content_type || request_header(parsed, "content-type")
      {parsed, rewritten} = record_streamed(parsed, {plan, summaries, out}, :request, type)
      {:ok, state, conn, hold_body(parsed, rewritten), acc}
    else
      {:error, reason, conn, out} ->
        discard_streamed_spool(out)
        {:error, reason, conn}
    end
  end

  # A filter failure in the request pump's error shape, with the spool.
  defp with_spool({:error, reason}, conn, out), do: {:error, reason, conn, out}
  defp with_spool(result, _conn, _out), do: result

  defp send_streamed_eof(conn, trailers, out) do
    case H1Connection.send_body_eof(conn, trailer_lines(trailers)) do
      {:ok, conn} -> {:ok, conn}
      {:error, reason, conn} -> {:error, reason, conn, out}
    end
  end

  # The client's body, decoded, a piece at a time: by its Content-Length,
  # or through the chunked decoder (its trailers go on after the last
  # chunk). Bytes past the body stay in `recv_buffer` for the next request.
  defp pump_streamed_pieces(state, conn, {:length, 0}, acc, filters, out),
    do: {:ok, state, conn, acc, filters, out, []}

  defp pump_streamed_pieces(state, conn, {:length, left}, acc, filters, out) do
    case take_request_bytes(state, left) do
      {:ok, piece, state} ->
        with {:ok, conn, acc, filters, out} <-
               stream_piece(state, conn, piece, acc, filters, out) do
          pump_streamed_pieces(state, conn, {:length, left - byte_size(piece)}, acc, filters, out)
        end

      {:error, reason} ->
        aborting({:error, reason, conn, out}, filters)
    end
  end

  defp pump_streamed_pieces(state, conn, {:chunked, decoder}, acc, filters, out) do
    case buffered_or_recv(state) do
      {:ok, bytes, state} ->
        bytes
        |> then(&H1ChunkedDecoder.feed(decoder, &1))
        |> pump_decoded(state, conn, acc, filters, out)

      {:error, reason} ->
        aborting({:error, reason, conn, out}, filters)
    end
  end

  defp pump_decoded({:more, piece, decoder}, state, conn, acc, filters, out) do
    with {:ok, conn, acc, filters, out} <- stream_piece(state, conn, piece, acc, filters, out) do
      pump_streamed_pieces(state, conn, {:chunked, decoder}, acc, filters, out)
    end
  end

  defp pump_decoded({:done, piece, leftover, trailers}, state, conn, acc, filters, out) do
    state = %{state | recv_buffer: leftover}

    with {:ok, conn, acc, filters, out} <- stream_piece(state, conn, piece, acc, filters, out) do
      {:ok, state, conn, acc, filters, out, trailers}
    end
  end

  defp pump_decoded({:error, reason}, _state, conn, _acc, filters, out),
    do: aborting({:error, reason, conn, out}, filters)

  # At most `left` bytes of the body: from `recv_buffer`, else read.
  defp take_request_bytes(%{recv_buffer: buffer} = state, left) when byte_size(buffer) > 0 do
    take = min(left, byte_size(buffer))

    {:ok, binary_part(buffer, 0, take),
     %{state | recv_buffer: binary_part(buffer, take, byte_size(buffer) - take)}}
  end

  defp take_request_bytes(state, left) do
    with {:ok, bytes, state} <- recv_body(state, 0) do
      take_request_bytes(%{state | recv_buffer: bytes}, left)
    end
  end

  defp buffered_or_recv(%{recv_buffer: buffer} = state) when byte_size(buffer) > 0,
    do: {:ok, buffer, %{state | recv_buffer: <<>>}}

  defp buffered_or_recv(state), do: recv_body(state, 0)

  # One decoded piece: recorded as the client sent it, then through the
  # filters to the upstream.
  defp stream_piece(state, conn, piece, acc, filters, out) do
    acc = Recording.capture_request_data(acc, piece)

    with {:ok, bytes, filters} <- streamed_chunk(filters, piece) |> with_spool(conn, out),
         {:ok, conn, out} <-
           state |> send_streamed_upstream(conn, out, bytes) |> aborting(filters) do
      {:ok, conn, acc, filters, out}
    end
  end

  # A streamed body dropped before its filters finished, for a reason of
  # its own (a client gone, an upstream that broke off): the filters free
  # what they hold (`Runner.stream_abort/2`). One that failed was aborted
  # where it failed.
  defp aborting({:error, {:stream_filter_failed, _failure}, _conn, _out} = error, _filters),
    do: error

  defp aborting({:error, reason, _conn, _out} = error, filters) do
    PipelineHook.stream_abort(filters, abort_reason(reason))
    error
  end

  defp aborting(result, _filters), do: result

  # The collector's error, unwrapped from `recv_body_to/4`'s
  # `:inbound_send_failed` and its own `:head_sent` tag: a filter's
  # failure, a send whose filters were aborted in the collector, or the
  # send failure itself.
  defp streamed_body_error({:inbound_send_failed, {:head_sent, inner}}),
    do: streamed_body_error({:head_sent, inner})

  defp streamed_body_error({:head_sent, {:filters_aborted, inner}}),
    do: {:filters_aborted, {:inbound_send_failed, inner}}

  defp streamed_body_error({:head_sent, {:stream_filter_failed, _} = inner}), do: inner
  defp streamed_body_error({:head_sent, inner}), do: {:inbound_send_failed, inner}
  defp streamed_body_error(other), do: other

  # The response side's piece that the client did not take: the filters
  # that took it are aborted, and the reason says so.
  defp aborting_sent({:error, reason}, filters) do
    PipelineHook.stream_abort(filters, abort_reason({:inbound_send_failed, reason}))
    {:error, {:filters_aborted, reason}}
  end

  defp aborting_sent(result, _filters), do: result

  # The same before the response body: its head, or the filters' first
  # piece, could not go out.
  defp aborting_head({:error, reason} = error, filters) do
    PipelineHook.stream_abort(filters, abort_reason(reason))
    error
  end

  defp aborting_head(result, _filters), do: result

  defp abort_reason(reason), do: "the body broke off: #{failure_text(reason)}"

  # One piece to the upstream as a chunk (the head said chunked), and into
  # the spool for the recording. A piece the filters let nothing out of
  # still keeps the spool's file fresh (`feed_streamed/2`).
  defp send_streamed_upstream(_state, conn, out, <<>>) do
    {:ok, out} = feed_streamed(out, <<>>)
    {:ok, conn, out}
  end

  defp send_streamed_upstream(state, conn, out, bytes) do
    {sent, _state} =
      timed_upstream(state, fn ->
        H1Connection.send_body_chunk(conn, IO.iodata_to_binary(chunk_frame(bytes)))
      end)

    case sent do
      {:ok, conn} ->
        {:ok, out} = feed_streamed(out, bytes)
        {:ok, conn, out}

      {:error, reason, conn} ->
        {:error, reason, conn, out}
    end
  end

  defp trailer_lines([]), do: nil
  defp trailer_lines(trailers), do: Enum.map(trailers, fn {k, v} -> [k, ": ", v, "\r\n"] end)

  defp streamed_request_spool(state, parsed) do
    if recording_possible?(state),
      do: BodySpool.open(recorded_spool_opts(state, parsed, "streamed-request"))
  end

  # Complete the InspectionBuffer `prebuffer_for_match/2` fed: the decoded
  # body, or `:unavailable` for a body the buffer could not decode (over the
  # cap once decompressed, an unsupported encoding, out of time). Such a body
  # was not read as far as matching goes: body conditions fail rather than
  # being evaluated against nothing.
  defp complete_match_body(state, parsed, inspection_buf) do
    # Snapshot wire_size BEFORE complete/1, which releases the decompressor
    # and may discard internal state. Used for the :over_cap telemetry event.
    wire_size = inspection_buf.wire_size

    case InspectionBuffer.complete(inspection_buf) do
      {:ok, decoded} ->
        {:ok, decoded}

      {:skip, :over_cap} ->
        # Cap exceeded once decoded — emit overflow telemetry (mirrors
        # `H2HolderCodec.emit_spy_body_truncated/3`).
        emit_spy_body_truncated(state, parsed, wire_size)
        :unavailable

      {:skip, _} ->
        :unavailable
    end
  end

  # Run TestExecutor against the body `complete_match_body/3` produced.
  # Returns the (possibly updated) `parsed` map: `spy_info` set when a spy
  # matched, and a mock's response stashed in `parsed.body_mock` for
  # `serve_or_forward_read_body/3` to serve before any upstream contact.
  defp run_body_match(state, parsed, body) do
    exchange_record_id = exchange_record_id(parsed)

    pipeline_request =
      case body do
        {:ok, decoded} -> state |> head_pipeline_request(parsed) |> Map.put(:body, decoded)
        :unavailable -> state |> head_pipeline_request(parsed) |> TestHook.unavailable()
      end

    try do
      # Timed: this second pass belongs to the request's test decision
      # window as much as the head match did.
      {result, lookup_us, mode} = TestHook.execute_timed(pipeline_request, state.tenant_id)
      parsed = add_test_matching(parsed, lookup_us, mode)

      case result do
        {:ok, mock_response} ->
          # Body-matcher mock fired. Stash on parsed for
          # `serve_or_forward_read_body/3` to serve pre-upstream, with the
          # spy that watches its answer.
          state
          |> put_watching_spy(parsed, pipeline_request)
          |> Map.put(:body_mock, mock_response)
          |> Map.put(:mock_exchange_record_id, exchange_record_id)

        {:spy_and_continue, spy_info} ->
          # Body-matcher spy: upgrade spy_info (or replace the HEADERS-
          # time spy) with the version that saw the request body.
          parsed
          |> Map.put(:spy_info, Map.put(spy_info, :pipeline_request, pipeline_request))
          |> put_test_kind(:spy, spy_test_id(spy_info))

        _ ->
          parsed
      end
    rescue
      e ->
        Logger.warning(
          "[H1PoolForwarder] TestExecutor body-inspection error: " <>
            Exception.format(:error, e, __STACKTRACE__)
        )

        parsed
    end
  end

  defp recv_phase(state, conn, parsed, acc) do
    # Interim (1xx) heads are skipped, not forwarded: an unsolicited 100 or
    # a 103 Early Hints treated as final would leave the REAL response in
    # the conn's recv_buffer and smuggle it to the NEXT request on this
    # pooled worker. We never send `Expect` upstream without handling the
    # 100 locally (`maybe_handle_100_continue/2` strips it), so upstream
    # 1xx here is always unsolicited; 103 is droppable per RFC 8297. Too
    # many interim heads → {:error, :too_many_interim_responses} → the
    # generic error leg below records a 502 and the worker is dropped.
    case H1Connection.recv_response_head_skipping_interim(conn, response_recv_timeout(state)) do
      {:ok, status, resp_headers, raw_resp_head, conn} ->
        # A 401 to an Authorize step's token is held, before a step or the
        # client sees it, so the token can be renewed (`hold_for_renewal/7`).
        case hold_for_renewal(state, conn, parsed, acc, status, resp_headers, raw_resp_head) do
          {:pass, parsed} ->
            on_response_head(state, conn, parsed, acc, status, resp_headers, raw_resp_head)

          held ->
            held
        end

      {:error, :timeout, conn} ->
        handle_recv_head_timeout(state, conn, parsed, acc)

      {:error, reason, conn} ->
        handle_recv_head_error(state, conn, parsed, acc, reason)
    end
  end

  # The response from its head on: the response steps, the recording, and
  # the body to the client. A 401 held for a renewal that failed comes
  # here from `answer_held_response/3`, its body read from the buffer.
  defp on_response_head(state, conn, parsed, acc, status, resp_headers, raw_resp_head) do
    # `resp_headers` names are lowercased by the parse; the recording,
    # and a head rebuilt from them, take the upstream's own casing back
    # from the map that parse built (`H1Connection`'s
    # `response_header_case`, `lowercased_name => name_as_sent`).
    parsed = Map.put(parsed, :response_header_case, conn.response_header_case)

    # The upstream connection's key exchange, for a `key_exchange` condition
    # on the `upstream` connection in the response phases.
    parsed =
      put_exchange(
        parsed,
        ResponsePipelineTransforms.with_upstream_key_exchange(
          exchange_of(parsed),
          conn.key_exchange
        )
      )

    # T102 (response side): apply rule response-header transformations
    # before capture so the recording AND every response path (spy
    # buffered + streaming) see the transformed headers.
    upstream_headers = resp_headers

    upstream_status = status

    {parsed, status, resp_headers, raw_resp_head} =
      maybe_apply_response_transformations(parsed, status, resp_headers, raw_resp_head)

    {resp_headers, raw_resp_head} = add_answer_fields(parsed, resp_headers, raw_resp_head)

    # The fills and body observers the response steps left are in this
    # exchange, not in the request's that `claim_and_forward/5` abandons,
    # and the copy they feed lives in `acc`, lost if the process raises
    # on the way. They end here on every way out, a raise included; one a
    # path stored or aborted is not called again.
    try do
      acc =
        acc
        |> open_cache_fill(parsed, upstream_status, upstream_headers)
        |> Recording.capture_response_headers(
          status_pseudo(status) ++ restore_response_header_case(parsed, resp_headers)
        )
        |> Recording.put_response_names(response_names(parsed))

      case PipelineHook.stop(exchange_of(parsed)) do
        nil ->
          recv_phase_continue(state, conn, parsed, acc, status, resp_headers, raw_resp_head)

        stop ->
          answer_response(state, conn, parsed, acc, upstream_status, upstream_headers, stop)
      end
    after
      PipelineHook.abandon_response_fills(exchange_of(parsed))
    end
  end

  # A response cache keeping this response (spec 062 S3, S4) keeps it as
  # the upstream sent it, before the response steps: its status and headers
  # in their own case, and its body as each path relays it (the recording
  # tees feed the copy, `Recording.capture_response_data/2`). The paths
  # that end the body cleanly store it (`Recording.finish_cache_fill/1`);
  # every other end gives it up.
  defp open_cache_fill(acc, parsed, status, headers) do
    case PipelineHook.response_fills(exchange_of(parsed)) do
      [] ->
        acc

      fills ->
        head = %{status: status, headers: restore_response_header_case(parsed, headers)}
        Recording.open_cache_fill(acc, PipelineHook.open_fill(fills, head))
    end
  end

  # A 401 to the token an Authorize step wrote (`Proxy.AuthRenewal`) is
  # read whole into memory, up to `AuthRenewal.hold_bytes/0`, and handed to
  # `run_transaction/5` with the connection, drained, back to the pool:
  # the token is renewed outside the checkout (a token endpoint behind the
  # same pool must not wait for a worker this exchange holds), and the
  # request goes out again. When the renewal fails the client gets this
  # 401, read from memory through the same response path
  # (`answer_held_response/3`). Once per exchange, and only for a request
  # that can go out again unchanged: no body, or its body held whole. A 401
  # to any other request is passed on unrenewed and recorded as
  # `:unrenewable` (`AuthRenewal.unrenewable/3`), so the exchange says why.
  defp hold_for_renewal(state, conn, parsed, acc, 401 = status, resp_headers, raw_resp_head) do
    with nil <- Map.get(parsed, :auth_renewal),
         {:ok, entry, _rejected} <-
           AuthRenewal.renewable(meta_of(parsed).directives, parsed.headers, status) do
      if renewal_replayable?(parsed),
        do: hold_rejected(state, conn, parsed, acc, entry, {status, resp_headers, raw_resp_head}),
        else: {:pass, unrenewable(state, parsed, entry)}
    else
      _ -> {:pass, parsed}
    end
  end

  defp hold_for_renewal(_state, _conn, parsed, _acc, _status, _headers, _raw),
    do: {:pass, parsed}

  defp renewal_replayable?(parsed) do
    Map.has_key?(parsed, :prebuffered_body) or
      (parsed.body_mode == :none and not Map.has_key?(parsed, :streamed_request))
  end

  # Not reported to a Request step's call (`report_auth_renewal/2`): the
  # step still has its call whole and renews it itself.
  defp unrenewable(state, parsed, entry) do
    AuthRenewal.unrenewable(
      state.tenant_id,
      entry,
      "its body went on to the upstream as it arrived"
    )

    parsed
    |> Map.put(:auth_renewal, :unrenewable)
    |> update_meta(&ExchangeMetadata.put(&1, :auth_renewal, :unrenewable))
  end

  defp hold_rejected(state, conn, parsed, acc, entry, {status, resp_headers, raw_head} = head) do
    # A HEAD response has no body whatever its framing says.
    conn = if parsed.method == "HEAD", do: H1Connection.mark_response_bodyless(conn), else: conn

    sink = fn bytes, {size, parts} ->
      size = size + byte_size(bytes)

      if size > AuthRenewal.hold_bytes(),
        do: {:error, :renewal_hold_exceeded},
        else: {:ok, {size, [parts | bytes]}}
    end

    case H1Connection.recv_body_to(conn, sink, {0, []}, timeout_ms: response_recv_timeout(state)) do
      {:ok, _total, {_size, parts}, drained} ->
        held = %{
          entry: entry,
          conn: H1Connection.held(conn, IO.iodata_to_binary(parts)),
          status: status,
          headers: resp_headers,
          raw_head: raw_head
        }

        result = {:renew_authorization, held, state}

        case H1Connection.confirm_drain(drained) do
          :ok -> {:ok, result, drained}
          _discard -> {:close, result, drained}
        end

      {:error, reason, _acc, conn} ->
        renewal_hold_failed(state, conn, parsed, acc, entry, head, reason)
    end
  end

  # The 401 could not be held: too large, or its body did not arrive. Part
  # of it has been read, so it cannot be passed on: the exchange is a 502.
  defp renewal_hold_failed(state, conn, parsed, acc, entry, {status, _headers, _raw}, reason) do
    AuthRenewal.not_resent(
      state.tenant_id,
      entry,
      "its response could not be held for the renewal (#{inspect(reason)}); the client gets a 502"
    )

    report_auth_renewal(state, :failed)

    parsed = update_meta(parsed, &ExchangeMetadata.put(&1, :auth_renewal, :failed))

    failure_body =
      "Bad gateway - the upstream rejected the request's token (#{status}) and its " <>
        "response could not be held to renew the token"

    case on_error_answer(state, parsed, acc, "auth_failed", 502, failure_body, reason) do
      {:answered, status} ->
        {:close, {:close, state, status}, conn}

      {:none, parsed} ->
        emit_failure_recording(state, parsed, acc, 502, failure_body,
          termination: termination_for_status(502)
        )

        send_error(state, 502, failure_body)
        {:close, {:close, state, 502}, conn}
    end
  end

  # The request with a renewed token: its `Authorization` replaced in the
  # head the door sends (`headers_block`) and in the one the steps and the
  # recording read, and the directive moved to the new value. The renewal
  # hands back the list an Authorize step wrote, which may spell a name its
  # own way; `parsed.headers` holds the names lower case, as the recording
  # and every lookup expect, while the block keeps the client's spelling.
  defp with_renewed_token(parsed, headers, directive) do
    value = AuthRenewal.authorization(headers)

    parsed =
      case AuthRenewal.replace_in_block(parsed.headers_block, value) do
        {:ok, block} ->
          case_map = request_header_case(parsed)
          lower = Enum.map(headers, fn {name, v} -> {request_header_key(name, case_map), v} end)
          %{parsed | headers: lower, headers_block: block}

        :not_found ->
          put_request_head(parsed, headers)
      end

    parsed
    |> Map.put(:auth_renewal, :renewed)
    |> update_meta(fn meta ->
      %{meta | directives: Map.merge(meta.directives, directive)}
      |> ExchangeMetadata.put(:auth_renewal, :renewed)
    end)
  end

  # The renewal failed: the client gets the 401 the upstream sent, through
  # the response steps and the recording like any response, its body read
  # from memory. Runs outside the pool: the connection it came on is back
  # there.
  defp answer_held_response(state, parsed, held) do
    parsed =
      parsed
      |> Map.put(:auth_renewal, :failed)
      |> update_meta(&ExchangeMetadata.put(&1, :auth_renewal, :failed))

    acc = start_recording(state, parsed)
    Recording.emit_pending(acc, pending_recording_ctx(state, parsed))

    acc =
      case parsed do
        %{prebuffered_body: raw_body} ->
          capture_request_body(
            acc,
            recordable_request_body(parsed, raw_body),
            Map.get(parsed, :body_received_mono)
          )

        _bodyless ->
          acc
      end

    state
    |> on_response_head(held.conn, parsed, acc, held.status, held.headers, held.raw_head)
    |> case do
      {:ok, result, _conn} -> {:ok, result}
      {:close, result, _conn} -> {:ok, result}
      {:error, reason, _conn} -> {:error, reason}
    end
  end

  defp recv_phase_continue(state, conn, parsed, acc, status, resp_headers, raw_resp_head) do
    # T103: spy with a response-body assertion. Hold the response
    # head, buffer the decoded body (to the per-tenant cap), then
    # evaluate against the real bytes — mirrors H2HolderCodec's
    # `begin_spy_buffering`/`flush_spy_buffer` path.
    #
    # A pipeline's response body transformation holds the body the same
    # way (`response_body_rewrite/5`). The response steps run before the
    # spy: the spy, if any, evaluates the rewritten body the client gets.
    {parsed, rewrite} = response_body_rewrite(state, parsed, conn, status, resp_headers)

    # The body steps' exchange, for what they left (`on_response_head/7`
    # ends the head steps').
    try do
      recv_phase_body(state, conn, parsed, acc, status, resp_headers, raw_resp_head, rewrite)
    after
      PipelineHook.abandon_response_fills(exchange_of(parsed))
    end
  end

  defp recv_phase_body(state, conn, parsed, acc, status, resp_headers, raw_resp_head, rewrite) do
    cond do
      # A step that requires the body failed because it could not be held.
      stop = PipelineHook.stop(exchange_of(parsed)) ->
        PipelineHook.abandon_response_fills(exchange_of(parsed))
        answer_response(state, conn, parsed, acc, status, resp_headers, stop)

      plan = Map.get(parsed, :response_stream) ->
        recv_streamed_body(
          state,
          conn,
          Map.delete(parsed, :response_stream),
          acc,
          status,
          resp_headers,
          plan
        )

      rewrite != [] or spy_needs_response_body?(parsed, conn, status, parsed.method) ->
        try do
          recv_spy_buffered_body(
            state,
            conn,
            Map.put(parsed, :response_rewrite, rewrite),
            acc,
            status,
            resp_headers
          )
        after
          HeldBytesBudget.release(Map.get(parsed, :response_held_claim))
        end

      # T103: a spy matched but asserts only on URL/headers (or no
      # spy at all). Inject the `alternera-test-*` result headers
      # into `raw_resp_head` BEFORE sending it so the client sees them
      # as part of the response head — matches the H2HolderCodec
      # `inject_spy_result_headers/4` flow — then stream the body.
      true ->
        do_recv_phase_streaming(state, conn, parsed, acc, status, resp_headers, raw_resp_head)
    end
  end

  defp handle_recv_head_timeout(state, conn, parsed, acc) do
    # Backstop for a reused connection silently reaped INSIDE the
    # `http1_idle_timeout_ms` window (a race the checkout staleness
    # guard can't catch): a half-open keep-alive swallows the request
    # and never answers, timing out at `effective_read_timeout_ms`. For an
    # idempotent method with no forwarded body (RFC 9110 §9.2.2 — safe
    # to repeat, and nothing on the inbound pipe was consumed) retry
    # ONCE on a fresh worker rather than surfacing a 120s 504. A FRESH
    # connection timing out is a genuinely slow upstream → 504.
    if H1Connection.reused?(conn) and retry_permitted?(state, parsed) and
         parsed.body_mode == :none do
      Logger.warning(
        "[H1PoolForwarder] read timeout on reused upstream connection " <>
          "(#{parsed.method} #{parsed.host}) — retrying once on a fresh connection"
      )

      {:retry, :timeout_on_reused_conn, conn}
    else
      # Upstream took longer than `effective_read_timeout_ms` (the tenant's
      # `read_timeout_ms`, or a matched rule's `timeout_ms`) to
      # produce a response head. Report as 504 Gateway Timeout (not
      # 502) so monitors can distinguish "upstream slow" from
      # "upstream broken". Return the `{:close, ...}` shape so the
      # outer `run_transaction` records status 504 and drops the
      # upstream worker without re-sending a generic 502 error
      # (which would double-write on the inbound socket).
      failure_body =
        "Gateway timeout - upstream #{parsed.host}:#{parsed.port} did not " <>
          "produce a response head #{head_wait_limit(state)}"

      case on_error_answer(
             state,
             parsed,
             acc,
             "timeout",
             504,
             failure_body,
             termination_for_status(504)
           ) do
        {:answered, status} ->
          {:close, {:close, state, status}, conn}

        {:none, parsed} ->
          emit_failure_recording(state, parsed, acc, 504, failure_body)
          send_error(state, 504, failure_body)
          {:close, {:close, state, 504}, conn}
      end
    end
  end

  # Which limit ended the wait for a response head: the read timeout, or
  # the deadline of the Request step's call this exchange is
  # (`response_recv_timeout/1`). A wait the deadline cut ends at it, so
  # nothing is left of it; one the read timeout ended leaves time.
  defp head_wait_limit(state) do
    case call_deadline(state) do
      deadline when is_integer(deadline) ->
        if deadline - System.monotonic_time(:millisecond) <= 0,
          do: "before the deadline of the step that made this call",
          else: "within the read timeout"

      nil ->
        "within the read timeout"
    end
  end

  defp handle_recv_head_error(state, conn, parsed, acc, reason) do
    # Upstream RST after we sent the request but before responding.
    # Whether the method may be re-sent is the retry policy's call
    # (`retry_permitted?/2`; the tenant default `:safe` is RFC 9110 §9.2.1's
    # safe methods). We still require body_mode :none — if we forwarded a
    # body, the inbound pipe is partially consumed and we can't repeat
    # without buffering.
    if retry_permitted?(state, parsed) and parsed.body_mode == :none and
         transient_transport_error?(reason) do
      {:retry, reason, conn}
    else
      failure_body = upstream_502_body(parsed, reason)

      case on_error_answer(state, parsed, acc, failure_type(reason), 502, failure_body, reason) do
        {:answered, status} ->
          {:close, {:close, state, status}, conn}

        {:none, parsed} ->
          emit_failure_recording(state, parsed, acc, 502, failure_body, termination: reason)
          {:error, reason, conn}
      end
    end
  end

  # Non-buffered response path: send the (possibly spy-annotated) head as
  # raw bytes, then stream the body straight through to inbound. Used for
  # everything except spies whose assertions touch the response body.
  defp do_recv_phase_streaming(state, conn, parsed, acc, status, resp_headers, raw_resp_head) do
    {acc, raw_resp_head} =
      maybe_inject_spy_headers(state, parsed, acc, resp_headers, raw_resp_head, status)

    raw_resp_head =
      put_server_timing_line(raw_resp_head, reverse_server_timing(state, parsed, acc))

    {parsed, acc, raw_resp_head} = dechunk_for_http10(parsed, conn, acc, status, raw_resp_head)

    if conn.recv_buffer != <<>> and response_carries_body?(conn, status, parsed.method) do
      # Body bytes came with the head: one write takes both
      # (`H1Connection.recv_body_to/4`'s `:head`). A body still to come
      # does not hold the head back.
      incr_counter(state, @ctr_bytes_out, byte_size(raw_resp_head))
      recv_body_phase(state, conn, parsed, acc, status, resp_headers, raw_resp_head)
    else
      case send_inbound(state, raw_resp_head) do
        :ok -> recv_body_phase(state, conn, parsed, acc, status, resp_headers, nil)
        {:error, reason} -> response_head_unsent(state, conn, parsed, acc, reason)
      end
    end
  end

  # Inbound write failed after we got the upstream response — record what
  # we have (real upstream status + headers) so the operator can see the
  # exchange in the monitor. The client never saw the head: from its side we
  # were still awaiting it.
  defp response_head_unsent(state, conn, parsed, acc, reason) do
    emit_failure_recording_with_status(state, parsed, acc, {:inbound_send_failed, reason},
      termination_phase: :awaiting_response_head
    )

    {:error, reason, conn}
  end

  # RFC 9112 §6.1: a server MUST NOT send Transfer-Encoding in a response
  # to an HTTP/1.0 request; such a client cannot parse chunked (§7.1). Every
  # head this door writes for one therefore carries a Content-Length when
  # the body is in hand, and otherwise none: the body goes out
  # close-delimited (§6.3 rule 8), with `Connection: close`, and the
  # connection closes after its last byte. The upstream's trailers are
  # dropped from the wire (§7.1.2 lets a recipient discard them) and kept in
  # the recording. D-11 (CONFORMANCE_FINDINGS F38).
  defp http10_client?(parsed), do: Map.get(parsed, :version) == "HTTP/1.0"

  # The relayed head of a chunked upstream response, for an HTTP/1.0
  # client: its framing (`Transfer-Encoding`, and a `Content-Length` the
  # chunking overrides) and its `Connection`/`Keep-Alive` go, `Connection:
  # close` is written, and the body is relayed decoded
  # (`recv_response_body_with_capture/7`, keyed on `:dechunk_response`).
  # The recording keeps the upstream's head and names what was sent. A
  # response that carries no body (HEAD, 204, 304) loses only the
  # `Transfer-Encoding` line and keeps its connection.
  defp dechunk_for_http10(parsed, conn, acc, status, raw_head) do
    cond do
      not http10_client?(parsed) or conn.response_body_mode != :chunked ->
        {parsed, acc, raw_head}

      response_carries_body?(conn, status, parsed.method) ->
        [status_line, block] = :binary.split(raw_head, HeaderUtils.crlf())

        block =
          Enum.reduce(
            ["transfer-encoding", "content-length", "connection", "keep-alive"],
            block,
            &strip_header_line(&2, &1)
          )

        parsed = %{parsed | keep_alive?: false} |> Map.put(:dechunk_response, true)
        acc = Recording.put_response_sent_headers(acc, [{"Connection", "close"}])
        {parsed, acc, status_line <> "\r\nConnection: close\r\n" <> block}

      true ->
        {parsed, acc, strip_header_line(raw_head, "transfer-encoding")}
    end
  end

  # T103: True when a spy matched this request, asserts on the response
  # body, and the response actually carries a body. Mirrors
  # `H2HolderCodec.spy_needs_body_buffering?/2` gated on response framing.
  defp spy_needs_response_body?(parsed, conn, status, method) do
    case Map.get(parsed, :spy_info) do
      %{assertions: assertions} = spy_info when map_size(spy_info) > 0 ->
        SpyInjection.assertions_touch_body?(assertions) and
          response_carries_body?(conn, status, method)

      _ ->
        false
    end
  end

  # A HEAD response, a 204/304, or a `:none` body mode carries no body —
  # there is nothing to buffer, so the spy evaluates against `<<>>` on the
  # streaming path (same as the H2 end_stream fast path).
  defp response_carries_body?(_conn, _status, "HEAD"), do: false
  defp response_carries_body?(_conn, status, _method) when status in [204, 304], do: false
  defp response_carries_body?(%{response_body_mode: :none}, _status, _method), do: false
  defp response_carries_body?(_conn, _status, _method), do: true

  # T103: spy body-assertion path. Hold the response head, buffer the
  # decoded upstream body up to the per-tenant cap, evaluate the spy
  # assertions against the real bytes, then emit the response to inbound
  # re-framed as chunked (uniform output for content-length AND chunked
  # upstreams; lets the over-cap case stream the tail without dropping
  # bytes — the H1 analogue of `H2HolderCodec.flush_spy_buffer/7`).
  #
  # The recording tee captures the decoded body independent of the eval
  # cap — incrementally, straight into the acc's threshold-capped BodyTee
  # — so `response_body`/`response_body_size` stay accurate without ever
  # buffering the full body for the recording.
  defp recv_spy_buffered_body(state, conn, parsed, acc, status, resp_headers) do
    # One buffer serves the spy and the pipelines' response steps: the
    # tenant's cap, raised to the largest body limit of the pipelines that
    # take the response body (`BodyRewrite.hold_cap/3`). A spy on such an
    # exchange evaluates the body the pipelines held.
    hold = response_hold(state, parsed)
    parsed = Map.put(parsed, :response_hold, hold)
    cap = hold.cap

    # One fold accumulator for both callbacks: the sink maintains the
    # eval buffer (`buf`/`size`/`head_sent?`, capped at `cap`), the tee
    # feeds the decoded bytes into the recording acc (`rec`) per chunk.
    #
    # A body the pipelines hold goes into a spool (`Proxy.BodySpool`, the
    # hold's `spool` options): in memory up to the threshold, past it in a
    # file; `buf` is then unused.
    fold0 = %{
      buf: [],
      size: 0,
      head_sent?: false,
      rec: acc,
      spool: response_spool(parsed, hold),
      skip_reason: nil,
      past: nil
    }

    # Bytes arriving from the upstream are liveness here as well: while the
    # body is being buffered for the spy nothing reaches `send_inbound/2`.
    collector = fn bytes, fold ->
      touch_tracker_activity()
      spy_collect_chunk(state, parsed, resp_headers, status, cap, bytes, fold)
    end

    # `unwrap_chunked: true` means the tee sees the DECODED view — exactly
    # what the recorder stores. Skipped entirely when no recording can
    # possibly happen for this exchange (zero per-chunk capture work).
    rec_tee =
      if response_tee?(state, acc) do
        fn bytes, fold -> %{fold | rec: Recording.capture_response_data(fold.rec, bytes)} end
      else
        nil
      end

    recv =
      H1Connection.recv_body_to(conn, collector, fold0,
        tee: rec_tee,
        unwrap_chunked: true,
        timeout_ms: response_recv_timeout(state)
      )

    case recv do
      {:ok, _total, fold, conn} ->
        acc = append_response_trailers(fold.rec, conn.response_trailers)
        finalize_spy_buffered(state, conn, parsed, acc, resp_headers, status, fold)

      {:error, {:response_body_refused, past}, fold, conn} ->
        answer_past_hold(state, conn, past, fold, status, resp_headers)

      {:error, {:inbound_send_failed, {:response_body_refused, past}}, fold, conn} ->
        answer_past_hold(state, conn, past, fold, status, resp_headers)

      {:error, reason, fold, conn} ->
        discard_spool(fold)

        # `{:head_sent, _}` is spy_collect_chunk's overflow-leg signal that the
        # chunked head hit the wire in the same collector call that then
        # failed — `fold.head_sent?` is stale (pre-call) in that case.
        #
        # It arrives NESTED: `H1Connection.recv_body_to/4` wraps every sink
        # error as `{:inbound_send_failed, reason}` before returning it (all
        # six of its sink-error sites do), so the bare shape never reaches
        # here. Matching only the bare one left the guard dead — `head_sent?`
        # stayed false and `run_transaction` spliced a 502 after a head and
        # body chunks that were already on the wire, the exact outcome the
        # tag exists to prevent. Unwrap to the plain send failure so the
        # recording still classifies as `client_aborted/inbound_send_failed`.
        {head_sent?, reason} =
          case reason do
            {:inbound_send_failed, {:head_sent, inner}} -> {true, {:inbound_send_failed, inner}}
            {:head_sent, inner} -> {true, inner}
            other -> {fold.head_sent?, other}
          end

        # `fold.rec` carries the upstream status/headers plus whatever
        # body prefix was captured before the failure.
        emit_failure_recording_with_status(state, parsed, fold.rec, reason)

        if head_sent? do
          # The overflow leg already put the chunked head + leading chunks on
          # the inbound socket. A bare {:error, _} would make run_transaction
          # splice a 502 after them — return the close shape instead (no
          # post-response error write). See recv_body_phase for the rationale.
          Logger.warning(
            "[H1PoolForwarder] spy response body failed after head sent " <>
              "(#{parsed.method} #{parsed.host}, status #{status}): #{inspect(reason)}"
          )

          {:close, {:close, state, status}, conn}
        else
          # Nothing on the wire yet (still buffering under cap) — a 502 is the
          # correct client-visible error.
          {:error, reason, conn}
        end
    end
  end

  # A response whose body steps all stream (`stream_response/6`): the head
  # goes out at once, re-framed as chunked (its length is not known yet),
  # and each decoded piece of the upstream's body goes through the steps'
  # filters to the client as it arrives. Nothing is held. The recording
  # keeps the body as it came (the tee) and, past it, the body as sent,
  # teed into a spool (`streamed-response`).
  defp recv_streamed_body(state, conn, parsed, acc, status, resp_headers, plan) do
    {parsed, acc, headers} = streamed_response_type(parsed, acc, resp_headers, plan.content_type)
    exchange = exchange_of(parsed)
    parsed = put_response_head_changes(parsed, exchange, plan.exchange)

    {parsed, acc, eval_headers, headers} =
      apply_response_head_changes(parsed, acc, headers, headers)

    {head_headers, acc, spied?} = evaluate_buffered_spy(parsed, acc, eval_headers, status, <<>>)

    acc =
      Recording.put_response_sent_headers(
        acc,
        buffered_sent_headers(parsed, head_headers, status, {:as_is, nil}, [])
      )

    out_spool = streamed_spool(state, parsed, headers)

    with {:ok, first, filters} <- streamed_start(plan),
         :ok <-
           state
           |> send_inbound(build_buffered_response_head(parsed, status, head_headers))
           |> aborting_head(filters),
         {:ok, out_spool} <- state |> send_streamed(out_spool, first) |> aborting_head(filters) do
      if spied?, do: _ = emit_spy_eval_telemetry(state, parsed)
      fold0 = %{rec: acc, filters: filters, out: out_spool}

      # A piece the filters took but the client did not: they are aborted
      # here, with the state that took it. The error goes back with the
      # fold from before this call (`H1Connection.recv_body_to/4`), whose
      # filters do not hold what this piece opened, so it is tagged
      # `:filters_aborted` for `finish_streamed_body/6` not to abort again.
      collector = fn bytes, fold ->
        touch_tracker_activity()

        with {:ok, out, filters} <- streamed_chunk(fold.filters, bytes),
             {:ok, out_spool} <-
               state |> send_streamed(fold.out, out) |> aborting_sent(filters) do
          {:ok, %{fold | filters: filters, out: out_spool}}
        else
          {:error, reason} -> {:error, {:head_sent, reason}}
        end
      end

      rec_tee =
        if response_tee?(state, acc) do
          fn bytes, fold -> %{fold | rec: Recording.capture_response_data(fold.rec, bytes)} end
        end

      conn
      |> H1Connection.recv_body_to(collector, fold0,
        tee: rec_tee,
        unwrap_chunked: true,
        timeout_ms: response_recv_timeout(state)
      )
      |> finish_streamed_body(state, parsed, status, resp_headers, plan)
    else
      {:error, {:stream_filter_failed, failure}} ->
        discard_streamed_spool(out_spool)
        {parsed, reason} = streamed_failed(parsed, plan, :response, failure)

        emit_failure_recording_with_status(state, parsed, acc, reason,
          termination_phase: :awaiting_response_head
        )

        {:error, reason, conn}

      {:error, reason} ->
        discard_streamed_spool(out_spool)

        emit_failure_recording_with_status(state, parsed, acc, {:inbound_send_failed, reason},
          termination_phase: :awaiting_response_head
        )

        {:error, reason, conn}
    end
  end

  # The steps' filters, with a failure tagged as theirs: a body they cannot
  # go on with (`Runner.stream_chunk/2`) is cut off where it is.
  # Tagged `{:ok, …}`: the runner's own results are bare 2-tuples, which a
  # `with` clause would confuse with `{:error, reason}`.
  defp streamed_start(plan), do: tag_stream(PipelineHook.stream_start(plan.filters))
  defp streamed_chunk(filters, bytes), do: tag_stream(PipelineHook.stream_chunk(filters, bytes))
  defp streamed_finish(filters), do: tag_stream(PipelineHook.stream_finish(filters))

  defp tag_stream({:error, failure}), do: {:error, {:stream_filter_failed, failure}}
  defp tag_stream({out, rest}), do: {:ok, out, rest}

  # The failed step and its error on the executions, and the termination
  # that names who is to blame (`BodyRewrite.record_stream_failure/4`).
  # The runner logged the step's failure as an error; the codec's own
  # lines after it name the reason short (`failure_text/1`).
  defp streamed_failed(parsed, plan, side, failure) do
    {meta, termination} = BodyRewrite.record_stream_failure(meta_of(parsed), side, plan, failure)
    {Map.put(parsed, :metadata, meta), termination}
  end

  # A reason for the log: a streamed step's failure by its kind and its
  # error's type and message, not the whole error; anything else as it is.
  defp failure_text({kind, %{type: type, message: message}}),
    do: "#{inspect(kind)} (#{type}: #{message})"

  defp failure_text(reason), do: inspect(reason)

  # The last piece goes out before the chunked terminator. A filter that
  # cannot finish (a body that ended early) leaves the terminator unsent:
  # the client sees the body cut off rather than one that looks complete.
  defp finish_streamed_body({:ok, _total, fold, conn}, state, parsed, status, resp_headers, plan) do
    acc = append_response_trailers(fold.rec, conn.response_trailers)

    with {:ok, last, summaries} <- streamed_finish(fold.filters),
         {:ok, out_spool} <- send_streamed(state, fold.out, last),
         :ok <- send_inbound(state, chunked_terminator(conn.response_trailers)) do
      acc = Recording.finish_cache_fill(acc)
      type = plan.content_type || header_value(resp_headers, "content-type")
      {parsed, rewritten} = record_streamed(parsed, {plan, summaries, out_spool}, :response, type)
      result = finalize_exchange(state, conn, parsed, resp_headers, acc, status)
      release_if_file(rewritten)
      result
    else
      {:error, {:stream_filter_failed, failure}} ->
        discard_streamed_spool(fold.out)
        {parsed, reason} = streamed_failed(parsed, plan, :response, failure)
        streamed_after_head_failed(state, conn, parsed, acc, status, reason)

      {:error, reason} ->
        discard_streamed_spool(fold.out)

        streamed_after_head_failed(
          state,
          conn,
          parsed,
          acc,
          status,
          {:inbound_send_failed, reason}
        )
    end
  end

  defp finish_streamed_body({:error, reason, fold, conn}, state, parsed, status, _headers, plan) do
    discard_streamed_spool(fold.out)

    reason = streamed_body_error(reason)

    # The body ended before the filters finished (an upstream that broke
    # off, a client gone): they free what they hold. A filter that failed
    # was aborted where it failed.
    # One the collector aborted after a failed send was aborted there.
    case reason do
      {:stream_filter_failed, _failure} -> :ok
      {:filters_aborted, _reason} -> :ok
      other -> PipelineHook.stream_abort(fold.filters, abort_reason(other))
    end

    {parsed, reason} =
      case reason do
        {:filters_aborted, reason} -> {parsed, reason}
        {:stream_filter_failed, failure} -> streamed_failed(parsed, plan, :response, failure)
        other -> {parsed, other}
      end

    streamed_after_head_failed(state, conn, parsed, fold.rec, status, reason)
  end

  # The head is on the wire: the response cannot become an error status, so
  # it is recorded and the connection closed mid-body (`recv_body_phase/7`).
  defp streamed_after_head_failed(state, conn, parsed, acc, status, reason) do
    Logger.warning(
      "[H1PoolForwarder] streamed response body failed after head was sent " <>
        "(#{parsed.method} #{parsed.host}, status #{status}): #{failure_text(reason)}"
    )

    emit_failure_recording_with_status(state, parsed, acc, reason)
    {:close, {:close, state, status}, conn}
  end

  # A step that set the content type changes the head sent and recorded, as
  # on the held path (`finalize_spy_body/7`).
  defp streamed_response_type(parsed, acc, headers, nil), do: {parsed, acc, headers}

  defp streamed_response_type(parsed, acc, headers, type) do
    new_headers = BodyRewrite.put_content_type(headers, type)

    {keep_original_response(parsed, headers, new_headers),
     Recording.put_response_content_type(acc, type), new_headers}
  end

  # The body as sent, for the recording's After pipelines: a spool, only
  # when the exchange can be recorded.
  defp streamed_spool(state, parsed, headers) do
    if recording_possible?(state),
      do: BodySpool.open(recorded_spool_opts(state, parsed, "streamed-response", headers))
  end

  # One piece out to the client, chunk-framed, and into the spool.
  defp send_streamed(state, out_spool, bytes) do
    with :ok <- send_chunk_if_any(state, bytes) do
      feed_streamed(out_spool, bytes)
    end
  end

  # Nothing out of a piece: no write moves the file's time, so the spool
  # is kept fresh by hand (`BodySpool.keep_fresh/1`) while the stream is
  # open, or the sweep would take a body still being written.
  defp feed_streamed(nil, _bytes), do: {:ok, nil}
  defp feed_streamed(spool, <<>>), do: {:ok, BodySpool.keep_fresh(spool)}

  defp feed_streamed(spool, bytes) do
    case BodySpool.feed(spool, bytes) do
      {:ok, spool} ->
        {:ok, spool}

      # The client still gets every byte: only the recording loses the body
      # as sent (the spool logged why).
      {:error, _cause, _recovered} ->
        {:ok, nil}
    end
  end

  defp discard_streamed_spool(%BodySpool{} = spool), do: BodySpool.discard(spool)
  defp discard_streamed_spool(_spool), do: :ok

  # The outcomes and the body as sent go on the exchange's pipeline meta, as
  # a held body's do (`rewrite_response_body/4`). Returns the body as sent,
  # for the caller to release once the recording linked it.
  defp record_streamed(parsed, {plan, summaries, out_spool}, side, content_type) do
    outcomes = PipelineHook.stream_outcomes(plan.outcomes, summaries)

    parsed =
      parsed
      |> record_body_outcome(side, {:streamed, outcomes})
      |> put_exchange(plan.exchange)

    case out_spool && BodySpool.to_recorded_body(out_spool) do
      {:ok, body, size} -> {put_rewritten_meta(parsed, side, body, content_type, size), body}
      _none -> {parsed, nil}
    end
  end

  # The response steps of a body that goes past its hold, nothing sent yet:
  # refused over a refusing hold (`BodyRewrite.refused/5`), otherwise run
  # without the body (`skip_reason`, or over the hold), where a step that
  # requires it (Validate) fails (`BodyRewrite.unheld/5`). A stop they leave
  # is answered in place of the response (`answer_past_hold/6`); none means
  # the body goes on as it came (the overflow leg). Run once per response,
  # by `spy_overflow/6`, whose result the fold carries on.
  defp response_past_hold(parsed, resp_headers, skip_reason) do
    case {Map.get(parsed, :response_hold), Map.get(parsed, :response_rewrite, [])} do
      {_hold, []} ->
        parsed

      {%{over_limit: :refuse} = hold, pipelines} when is_nil(skip_reason) ->
        refused_response_body(parsed, pipelines, hold, resp_headers)

      {hold, pipelines} ->
        unheld = skip_reason || Unheld.over_hold(hold, :response)

        Logger.info(
          "[H1PoolForwarder] response body not held (#{parsed.method} #{parsed.host}): " <>
            unheld.reason
        )

        unheld_response_body(parsed, pipelines, unheld, resp_headers)
    end
  end

  defp answer_past_hold(state, conn, parsed, fold, status, resp_headers) do
    discard_spool(fold)
    stop = PipelineHook.stop(exchange_of(parsed))
    answer_response(state, conn, parsed, fold.rec, status, resp_headers, stop)
  end

  # Per-chunk fold sink for the spy body-buffering path. Accumulates into
  # the eval buffer until the cap is crossed; on overflow it switches to
  # pass-through (the H1 analogue of H2's overflow leg): evaluate with
  # `<<>>`, emit the truncation telemetry, send the chunked head plus the
  # buffered-and-current bytes, and stream every subsequent chunk straight
  # through so no upstream bytes are dropped.
  defp spy_collect_chunk(state, parsed, resp_headers, status, cap, bytes, fold) do
    cond do
      fold.head_sent? ->
        # Already overflowed and emitted the head — stream the tail.
        case send_held_piece(state, parsed, bytes) do
          :ok -> {:ok, %{fold | size: fold.size + byte_size(bytes)}}
          {:error, _} = err -> err
        end

      fold.size + byte_size(bytes) > cap ->
        spy_overflow(state, parsed, resp_headers, status, bytes, fold)

      fold.spool != nil ->
        spool_chunk(state, parsed, resp_headers, status, bytes, fold)

      true ->
        {:ok, %{fold | buf: [bytes | fold.buf], size: fold.size + byte_size(bytes)}}
    end
  end

  # A body the pipelines hold: into the spool, nothing kept in `buf` (a spy
  # reads the start of what is sent, `spy_view/2`). A spool that fails at the spill hands back
  # every byte fed: they go out as they came (the overflow leg) and the
  # steps are bypassed; one that lost bytes fails the response before its
  # head is sent (502).
  defp spool_chunk(state, parsed, resp_headers, status, bytes, fold) do
    case BodySpool.feed(fold.spool, bytes) do
      {:ok, spool} ->
        {:ok,
         %{
           fold
           | spool: spool,
             buf: [],
             size: fold.size + byte_size(bytes)
         }}

      {:error, cause, recovered} when is_binary(recovered) ->
        fold = %{fold | spool: nil, buf: [], skip_reason: Unheld.spool(cause)}
        spy_overflow(state, parsed, resp_headers, status, recovered, fold)

      {:error, _cause, nil} ->
        {:error, :spool_failed}
    end
  end

  defp response_spool(parsed, %{spool: opts}) when is_list(opts) do
    if Map.get(parsed, :response_rewrite, []) != [], do: BodySpool.open(opts)
  end

  defp response_spool(_parsed, _hold), do: nil

  defp discard_spool(%{spool: %BodySpool{} = spool}), do: BodySpool.discard(spool)
  defp discard_spool(_fold), do: :ok

  # The chunk that takes the buffer past the cap (or whose spool failed,
  # `fold.skip_reason`). When the response steps, run without the body,
  # leave a stop (`response_past_hold/3`), nothing sent yet: the receive
  # stops here and `recv_spy_buffered_body/6` answers with it. Otherwise the
  # overflow leg below, the steps' result kept in the fold (`past`) for
  # `finalize_spy_overflow/7` to record.
  defp spy_overflow(state, parsed, resp_headers, status, bytes, fold) do
    past = response_past_hold(parsed, resp_headers, fold.skip_reason)

    if PipelineHook.stop(exchange_of(past)) != nil,
      do: {:error, {:response_body_refused, past}},
      else: spy_overflow_leg(state, parsed, resp_headers, status, bytes, %{fold | past: past})
  end

  defp spy_overflow_leg(state, parsed, resp_headers, status, bytes, fold) do
    new_size = fold.size + byte_size(bytes)
    if spied?(parsed), do: emit_spy_body_truncated(state, parsed, new_size)

    {head_headers, rec, _spied?} =
      evaluate_buffered_spy(parsed, fold.rec, resp_headers, status, <<>>)

    head = build_buffered_response_head(parsed, status, head_headers)

    case send_inbound(state, head) do
      {:error, _} = err ->
        discard_spool(fold)
        err

      :ok ->
        # The head is on the wire from here on. On a chunk-send failure
        # the collector's error fold is the PRE-call one (H1Connection
        # contract: "the acc is the value from before the failing
        # call"), i.e. head_sent?: false — so a bare {:error, _} would
        # make the recv error branch misclassify this as "nothing sent
        # yet" and splice a 502 after the head. Tag the reason instead.
        with :ok <- send_buffered(state, parsed, fold),
             :ok <- send_held_piece(state, parsed, bytes) do
          {:ok, %{fold | head_sent?: true, size: new_size, buf: [], rec: rec, spool: nil}}
        else
          {:error, reason} -> {:error, {:head_sent, reason}}
        end
    end
  end

  # What was held before the overflow, as chunks: from the spool (its file
  # read as it is sent, then removed) or the in-memory buffer.
  defp send_buffered(state, parsed, %{spool: %BodySpool{} = spool}) do
    case BodySpool.to_body(spool) do
      {:ok, body} ->
        result =
          body
          |> Body.stream()
          |> Enum.reduce_while(:ok, fn chunk, :ok ->
            case send_held_piece(state, parsed, chunk) do
              :ok -> {:cont, :ok}
              error -> {:halt, error}
            end
          end)

        Body.release(body)
        result

      {:error, :spool_failed} ->
        {:error, :spool_failed}
    end
  end

  defp send_buffered(state, parsed, fold),
    do: send_held_piece(state, parsed, fold.buf |> Enum.reverse() |> IO.iodata_to_binary())

  # Emit the response once the upstream body is fully read.
  #
  #   * overflow leg — head + leading chunks already on the wire; just
  #     terminate the chunked stream.
  #   * buffered leg — full body in hand: evaluate against the real bytes,
  #     then send head + single chunk + terminator in one write.
  defp finalize_spy_buffered(state, conn, parsed, acc, resp_headers, status, bufstate) do
    cond do
      bufstate.head_sent? ->
        finalize_spy_overflow(state, conn, parsed, acc, resp_headers, status, bufstate)

      bufstate.spool != nil ->
        case BodySpool.to_body(bufstate.spool) do
          {:ok, body} ->
            finalize_spy_body(state, conn, parsed, acc, resp_headers, status, body)

          {:error, :spool_failed} ->
            emit_failure_recording_with_status(state, parsed, acc, :spool_failed)
            {:error, :spool_failed, conn}
        end

      true ->
        body = buffered_bytes(bufstate)
        finalize_spy_body(state, conn, parsed, acc, resp_headers, status, body)
    end
  end

  defp buffered_bytes(bufstate), do: bufstate.buf |> Enum.reverse() |> IO.iodata_to_binary()

  # Overflow leg: head and leading chunks are on the wire; end the stream.
  # The response steps ran without the body and left no stop
  # (`spy_overflow/6`); their outcomes, carried in the fold, are recorded
  # with the exchange. For an HTTP/1.0 client the body went out
  # close-delimited: closing the connection ends it.
  defp finalize_spy_overflow(state, conn, _parsed, acc, resp_headers, status, bufstate) do
    parsed = bufstate.past

    {parsed, terminator} =
      if http10_client?(parsed),
        do: {%{parsed | keep_alive?: false}, []},
        else: {parsed, chunked_terminator(conn.response_trailers)}

    case send_inbound(state, terminator) do
      :ok ->
        acc = Recording.finish_cache_fill(acc)
        finalize_exchange(state, conn, parsed, resp_headers, acc, status)

      {:error, reason} ->
        # Head + chunks are already on the wire; only the chunked terminator
        # failed. Don't splice a 502 after them — record + close (no
        # post-response error write).
        Logger.warning(
          "[H1PoolForwarder] spy chunked terminator send failed after head " <>
            "(#{parsed.method} #{parsed.host}, status #{status}): #{inspect(reason)}"
        )

        emit_failure_recording_with_status(state, parsed, acc, {:inbound_send_failed, reason})
        {:close, {:close, state, status}, conn}
    end
  end

  # Buffered leg. The pipelines' response steps run before the spy: the spy
  # evaluates the response the client receives, the rewritten body framed by
  # its new Content-Length, or the body as forwarded when nothing rewrote it.
  #
  # A step that set the content type changes the head the client gets and
  # the headers recorded, the ones before kept as `original_response`
  # unless a response step already kept the upstream's.
  #
  # `body` is a binary, or a `Plugin.Body` the pipelines held in a spool;
  # every held body is released once the response is out.
  defp finalize_spy_body(state, conn, parsed, acc, resp_headers, status, body) do
    {parsed, acc, sent_body, eval_headers, resp_headers} =
      case rewrite_response_body(state, parsed, resp_headers, body) do
        {:rewritten, parsed, new_body, nil} ->
          {parsed, acc, {:rewritten, new_body},
           SpyInjection.with_content_length(resp_headers, body_bytes(new_body)), resp_headers}

        {:rewritten, parsed, new_body, new_type} ->
          headers = BodyRewrite.put_content_type(resp_headers, new_type)
          parsed = keep_original_response(parsed, resp_headers, headers)
          acc = Recording.put_response_content_type(acc, new_type)

          {parsed, acc, {:rewritten, new_body},
           SpyInjection.with_content_length(headers, body_bytes(new_body)), headers}

        {:as_is, parsed} ->
          {parsed, acc, {:as_is, body}, resp_headers, resp_headers}
      end

    {parsed, acc, eval_headers, resp_headers} =
      apply_response_head_changes(parsed, acc, eval_headers, resp_headers)

    # The copy a response cache keeps is the upstream's body, whole by
    # now: stored before the client gets the response. After runs again on
    # every hit (A1), so what its steps block or redact is blocked or
    # redacted on a hit too. A response a step answered in place of is not
    # kept (`Recording.replace_response/4` gives it up).
    result =
      case PipelineHook.stop(exchange_of(parsed)) do
        nil ->
          acc = Recording.finish_cache_fill(acc)
          send_spy_body(state, conn, parsed, acc, eval_headers, resp_headers, status, sent_body)

        stop ->
          answer_response(state, conn, parsed, acc, status, resp_headers, stop)
      end

    Enum.each([body, elem(sent_body, 1) | Map.get(parsed, :held_bodies, [])], &release_if_file/1)
    result
  end

  defp body_bytes(body) when is_binary(body), do: byte_size(body)
  defp body_bytes(body), do: Body.size(body)

  # What a spy evaluates of a body sent from a spool: its first `threshold`
  # bytes, the most of a body the exchange keeps in memory.
  # A body past the exchange's number, held for an all-handle pipeline
  # (`BodyRewrite.past_number?/2`), is one the spy takes as truncated.
  defp spy_body(state, parsed, body) do
    if BodyRewrite.past_number?(Map.get(parsed, :response_hold), body) do
      if Map.get(parsed, :spy_info), do: emit_spy_body_truncated(state, parsed, body_bytes(body))
      <<>>
    else
      spy_view(parsed, body)
    end
  end

  defp spy_view(_parsed, body) when is_binary(body), do: body
  defp spy_view(_parsed, {:inline, body}), do: body

  defp spy_view(%{response_hold: %{spool: opts}}, {:file, _path, _size} = body),
    do: Body.read_prefix(body, Keyword.fetch!(opts, :threshold))

  defp send_spy_body(state, conn, parsed, acc, eval_headers, resp_headers, status, sent_body) do
    {head_headers, acc, spied?} =
      evaluate_buffered_spy(
        parsed,
        acc,
        eval_headers,
        status,
        spy_body(state, parsed, elem(sent_body, 1))
      )

    head_headers =
      case reverse_server_timing(state, parsed, acc) do
        nil -> head_headers
        value -> head_headers ++ [{"Server-Timing", value}]
      end

    # A body as it was goes to an HTTP/1.0 client with its length, framed
    # as a rewritten one is (`http10_client?/1`).
    sent_body =
      case sent_body do
        {:as_is, body} -> if http10_client?(parsed), do: {:rewritten, body}, else: sent_body
        _ -> sent_body
      end

    # The upstream's trailers go on after the body, as the plain relay and
    # the HTTP/2 codec pass them: a rewritten body is then framed chunked
    # rather than by its length. An HTTP/1.0 client, which cannot take
    # chunked, gets the length and no trailers (`buffered_payload/5`).
    trailers = if http10_client?(parsed), do: [], else: conn.response_trailers

    # The head goes out with the framing `buffered_payload/5` writes and the
    # `Connection` decided here, not the upstream's; the recording carries
    # the ones sent.
    acc =
      Recording.put_response_sent_headers(
        acc,
        buffered_sent_headers(parsed, head_headers, status, sent_body, trailers)
      )

    payload = buffered_payload(parsed, status, head_headers, sent_body, trailers)

    case send_payload(state, payload) do
      :ok ->
        if spied?, do: _ = emit_spy_eval_telemetry(state, parsed)
        finalize_exchange(state, conn, parsed, resp_headers, acc, status)

      {:error, reason} ->
        # The head never reached the client.
        emit_failure_recording_with_status(state, parsed, acc, {:inbound_send_failed, reason},
          termination_phase: :awaiting_response_head
        )

        {:error, reason, conn}
    end
  end

  # Header writes of the response body steps go on the head sent and the
  # headers recorded; the ones before are kept as `original_response`
  # unless an earlier step kept the upstream's.
  defp apply_response_head_changes(%{response_head_changes: changes} = parsed, acc, eval, headers) do
    new_headers = ExchangeHeads.apply(headers, changes)

    parsed =
      parsed |> Map.delete(:response_head_changes) |> keep_original_response(headers, new_headers)

    {parsed, Recording.put_response_header_changes(acc, changes),
     ExchangeHeads.apply(eval, changes), new_headers}
  end

  defp apply_response_head_changes(parsed, acc, eval, headers), do: {parsed, acc, eval, headers}

  # A rewritten body goes out with its Content-Length, one as forwarded
  # re-framed as chunked (see `recv_spy_buffered_body/6`); with trailers
  # to send after it, a rewritten body is chunked too, since only chunked
  # framing can carry them, and they follow the last chunk.
  #
  # A body held in a file is `{:stream, head, chunks}`: the head, then the
  # file 64 KiB at a time, read as it is sent.
  defp buffered_payload(parsed, status, head_headers, {:rewritten, new_body}, []) do
    head =
      build_buffered_response_head(parsed, status, head_headers,
        content_length: body_bytes(new_body)
      )

    case new_body do
      {:file, _path, _size} -> {:stream, head, Body.stream(new_body)}
      _ -> [head, payload_bytes(new_body)]
    end
  end

  defp buffered_payload(parsed, status, head_headers, {:rewritten, new_body}, trailers),
    do: buffered_payload(parsed, status, head_headers, {:as_is, new_body}, trailers)

  defp buffered_payload(
         parsed,
         status,
         head_headers,
         {:as_is, {:file, _path, _size} = body},
         trailers
       ) do
    head = build_buffered_response_head(parsed, status, head_headers)
    chunks = body |> Body.stream() |> Stream.map(&chunk_frame/1)
    {:stream, head, Stream.concat(chunks, [chunked_terminator(trailers)])}
  end

  defp buffered_payload(parsed, status, head_headers, {:as_is, body}, trailers) do
    body = payload_bytes(body)
    head = build_buffered_response_head(parsed, status, head_headers)

    [head] ++
      if(byte_size(body) > 0, do: [chunk_frame(body)], else: []) ++
      [chunked_terminator(trailers)]
  end

  # The last chunk and the trailer section, when the upstream sent one.
  defp chunked_terminator([]), do: "0\r\n\r\n"
  defp chunked_terminator(trailers), do: ["0\r\n", trailer_block(trailers), "\r\n"]

  defp payload_bytes({:inline, body}), do: body
  defp payload_bytes(body) when is_binary(body), do: body

  defp send_payload(state, {:stream, head, chunks}) do
    Enum.reduce_while([head] |> Stream.concat(chunks), :ok, fn part, :ok ->
      case send_inbound(state, part) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp send_payload(state, payload), do: send_inbound(state, payload)

  # The headers `build_buffered_response_head/4` writes itself, named as it
  # writes them, for the recording: the `Connection` it decides and the
  # framing `buffered_payload/4` sends the body with.
  defp buffered_sent_headers(parsed, headers, status, sent_body, trailers) do
    framing =
      case sent_body do
        {:rewritten, new_body} when trailers == [] ->
          {"Content-Length", Integer.to_string(body_bytes(new_body))}

        _chunked ->
          {"Transfer-Encoding", "chunked"}
      end

    [{"Connection", buffered_connection(parsed, headers, status)}, framing]
  end

  # Factor the upstream's own `Connection` (via `response_keep_alive?/1`)
  # into the header we advertise, matching `finalize_exchange/6`'s close
  # decision. Deriving it from the client's `keep_alive?` alone told the
  # client `keep-alive` while `finalize_exchange` then closed the socket
  # (upstream sent `Connection: close`), so the client's next reused
  # request hit a reset.
  defp buffered_connection(parsed, headers, status) do
    if parsed.keep_alive? and response_keep_alive?(headers, status),
      do: "keep-alive",
      else: "close"
  end

  ## ── Response body phase (pipeline steps) ──────────────────────────

  # The applied pipelines with a step that asks for the response body, when
  # it is to be rewritten for this response: `{parsed, pipelines}`, with
  # `[]` when there are none or the response is not rewritten (the setting
  # is off; no body; a 206, whose body is a part of a representation; an
  # event stream, which never ends). A skip is noted on the pipeline execution.
  defp response_body_rewrite(state, parsed, conn, status, resp_headers) do
    applied = meta_of(parsed).pipelines

    case BodyRewrite.pipelines_for(applied, :response) do
      [] ->
        {parsed, []}

      pipelines ->
        case response_skip_reason(state, parsed, conn, status, resp_headers) do
          nil ->
            case stream_response(state, parsed, conn, status, resp_headers, pipelines) do
              {:stream, plan} -> {Map.put(parsed, :response_stream, plan), []}
              {:hold, _reason} -> claim_response_hold(state, parsed, pipelines, resp_headers)
            end

          # A response without a body by the protocol has nothing to check;
          # only a Respond or Fail after a body step runs.
          %Unheld{kind: :absent} = unheld ->
            {bodiless_response_body(parsed, pipelines, unheld, resp_headers), []}

          unheld ->
            {unheld_response_body(parsed, pipelines, unheld, resp_headers), []}
        end
    end
  end

  # Whether the response body streams through its steps instead of being
  # held (`BodyRewrite.stream_or_hold/6`): never under a spy that checks the
  # body, which evaluates the body the client gets as a whole.
  defp stream_response(state, parsed, conn, status, resp_headers, pipelines) do
    cond do
      # A streamed response is chunked, which an HTTP/1.0 client cannot read.
      parsed.version == "HTTP/1.0" ->
        {:hold, "an HTTP/1.0 client cannot take a chunked body"}

      spy_needs_response_body?(parsed, conn, status, parsed.method) ->
        {:hold, "a spy checks the body"}

      true ->
        hold = BodyRewrite.hold_cap(pipelines, :response, SpyInjection.body_cap(state.tenant_id))

        BodyRewrite.stream_or_hold(
          pipelines,
          :response,
          header_value(resp_headers, "content-encoding"),
          header_value(resp_headers, "content-type"),
          exchange_of(parsed),
          hold: hold
        )
    end
  end

  # The response body is held for the steps only when the instance's
  # held-bytes budget takes the claim (`BodyRewrite.claim_hold/3`), waiting
  # in its line for room: the origin's bytes wait in the socket meanwhile.
  # The claim is released when the buffered response is done
  # (`recv_phase_continue/7`).
  defp claim_response_hold(state, parsed, pipelines, resp_headers) do
    hold =
      pipelines
      |> BodyRewrite.hold_cap(:response, SpyInjection.body_cap(state.tenant_id))
      |> Map.put(:spool, spool_opts(state, parsed, :response, resp_headers))

    declared = BodyRewrite.declared_length(resp_headers)

    case BodyRewrite.claim_hold(hold, declared, claim_wait(state)) do
      # A declared length over a refusing hold: refused before a byte of
      # the body is read (the connection is not reused).
      {:ok, claim, hold}
      when hold.over_limit == :refuse and is_integer(declared) and declared > hold.cap ->
        HeldBytesBudget.release(claim)
        {refused_response_body(parsed, pipelines, hold, resp_headers), []}

      {:ok, claim, hold} ->
        {parsed |> Map.put(:response_held_claim, claim) |> Map.put(:response_hold, hold),
         pipelines}

      {:error, :budget_exhausted} ->
        {unheld_response_body(parsed, pipelines, Unheld.budget(), resp_headers), []}
    end
  end

  # The response steps for a body over a refusing hold: an On error answer
  # or the refusal (502) becomes the exchange's stop, which
  # `recv_phase_continue/7` or the buffered path answers; with no stop
  # (every refusing step under `continue`) the body is sent on untouched.
  defp refused_response_body(parsed, pipelines, hold, resp_headers) do
    content_type = header_value(resp_headers, "content-type")

    pipelines
    |> BodyRewrite.refused(:response, hold, content_type, exchange_of(parsed))
    |> settle_response_without_body(parsed)
  end

  # Why the response body is not held (`BodyRewrite.Unheld`), or nil. A
  # response without a body by the protocol comes first: it has nothing to
  # hold, whatever the setting, and is never refused.
  defp response_skip_reason(state, parsed, conn, status, resp_headers) do
    cond do
      not response_carries_body?(conn, status, parsed.method) ->
        Unheld.no_body(:response)

      not Alternera.Settings.body_transformations_enabled?(state.tenant_id) ->
        Unheld.transformations_off()

      status == 206 ->
        Unheld.partial()

      event_stream?(resp_headers) ->
        Unheld.event_stream(header_value(resp_headers, "content-type"))

      true ->
        nil
    end
  end

  # A response body not held for the steps: a step that requires it
  # (Validate) fails instead of being skipped (`BodyRewrite.unheld/5`), and
  # `recv_phase_continue/7` answers from the exchange's stop before the
  # head goes out.
  defp unheld_response_body(parsed, pipelines, %Unheld{} = unheld, resp_headers) do
    content_type = header_value(resp_headers, "content-type")

    pipelines
    |> BodyRewrite.unheld(:response, unheld, content_type, exchange_of(parsed))
    |> settle_response_without_body(parsed)
  end

  defp bodiless_response_body(parsed, pipelines, %Unheld{} = unheld, resp_headers) do
    content_type = header_value(resp_headers, "content-type")

    pipelines
    |> BodyRewrite.bodiless(:response, unheld.reason, content_type, exchange_of(parsed))
    |> settle_response_without_body(parsed)
  end

  defp settle_response_without_body({:skip, reason}, parsed),
    do: record_body_outcome(parsed, :response, {:skipped, reason})

  defp settle_response_without_body({:unchanged, outcomes, exchange}, parsed) do
    parsed
    |> record_body_outcome(:response, {:unchanged, outcomes})
    |> put_exchange(exchange)
  end

  defp event_stream?(headers) do
    case header_value(headers, "content-type") do
      nil -> false
      value -> value |> HeaderUtils.lower_value() |> String.starts_with?("text/event-stream")
    end
  end

  # Rewrite a buffered response body: `{:rewritten, parsed, new_body,
  # new_content_type}` (nil when no step set one), or
  # `{:as_is, parsed}` when no transformation applies or the body cannot be
  # rewritten. `body` still carries its Content-Encoding.
  # The response side's hold: kept on `parsed` once the buffer is sized,
  # derived from the response-body pipelines (`response_rewrite`) before.
  defp response_hold(state, parsed) do
    Map.get(parsed, :response_hold) ||
      BodyRewrite.hold_cap(
        Map.get(parsed, :response_rewrite, []),
        :response,
        SpyInjection.body_cap(state.tenant_id)
      )
  end

  defp rewrite_response_body(state, parsed, resp_headers, body) do
    case Map.get(parsed, :response_rewrite, []) do
      [] ->
        {:as_is, parsed}

      pipelines ->
        encoding = header_value(resp_headers, "content-encoding")
        content_type = header_value(resp_headers, "content-type")
        hold = response_hold(state, parsed)
        exchange = exchange_of(parsed)

        rewrite = fn ->
          BodyRewrite.rewrite(body, encoding, hold, pipelines, :response, content_type, exchange)
        end

        inline? =
          PipelineHook.phase_inline?(pipelines, :response_body, {body, encoding}, exchange)

        case PhaseTask.phase(
               exchange,
               phase_label("the response body steps", parsed),
               rewrite,
               inline?
             ) do
          {:stopped, stopped} ->
            {:as_is, put_exchange(parsed, stopped)}

          {:ok, {:ok, new_body, rewritten, skipped, new_type, new_exchange}} ->
            parsed =
              parsed
              |> hold_body(rewritten)
              |> record_body_outcome(:response, {:applied, skipped})
              |> put_rewritten_meta(:response, rewritten, new_type || content_type)
              |> put_exchange(new_exchange)
              |> put_response_head_changes(exchange, new_exchange)

            {:rewritten, parsed, new_body, new_type}

          {:ok, {:unchanged, skipped, new_exchange}} ->
            parsed =
              parsed
              |> record_body_outcome(:response, {:unchanged, skipped})
              |> put_exchange(new_exchange)
              |> put_response_head_changes(exchange, new_exchange)

            {:as_is, parsed}

          {:ok, {:skip, reason}} ->
            {:as_is, skip_response_body_rewrite(parsed, reason)}
        end
    end
  end

  # The response headers a body step wrote (`Plugin.Location`), for
  # `finalize_spy_body/7` to put on the head it sends.
  defp put_response_head_changes(parsed, %{response: %{} = before}, %{response: %{} = after_phase}) do
    case ExchangeHeads.changes(Map.get(before, :headers), Map.get(after_phase, :headers)) do
      [] -> parsed
      changes -> Map.put(parsed, :response_head_changes, changes)
    end
  end

  defp put_response_head_changes(parsed, _before, _after_phase), do: parsed

  defp skip_response_body_rewrite(parsed, reason) do
    if Map.get(parsed, :response_rewrite, []) == [] do
      parsed
    else
      Logger.info(
        "[H1PoolForwarder] response body transformation skipped " <>
          "(#{parsed.method} #{parsed.host}): #{reason}"
      )

      record_body_outcome(parsed, :response, {:skipped, reason})
    end
  end

  defp spied?(parsed), do: match?(%{} = info when map_size(info) > 0, Map.get(parsed, :spy_info))

  ## ── spies on the proxy's own answers ──────────────────────────────────
  #
  # A mock or a pipeline that answers ends the request before any upstream,
  # and the spy that matches the request watches that answer as it would an
  # upstream's (`TestExecutor.watching_spy/2`).

  # A mock matched: the spy watching its answer, looked up among the spies
  # alone, since the lookup that found the mock never returns a spy for a
  # request a mock answers.
  defp watch_mock_answer(state, parsed, request, %{type: type}) when type in [:mock, "mock"],
    do: put_watching_spy(state, parsed, request)

  defp watch_mock_answer(_state, parsed, _request, _test), do: parsed

  defp put_watching_spy(state, parsed, request) do
    case TestHook.watching_spy(request, state.tenant_id) do
      {:spy_and_continue, spy_info} ->
        parsed
        |> Map.put(:spy_info, Map.put(spy_info, :pipeline_request, request))
        |> put_test_kind(:spy, spy_test_id(spy_info))

      nil ->
        parsed
    end
  end

  # The request a spy's request assertions read, once its body was read.
  defp put_spy_request(parsed, request) do
    if spied?(parsed),
      do: Map.update!(parsed, :spy_info, &Map.put(&1, :pipeline_request, request)),
      else: parsed
  end

  defp request_with_match_body(state, parsed, {:ok, decoded}),
    do: state |> head_pipeline_request(parsed) |> Map.put(:body, decoded)

  defp request_with_match_body(state, parsed, :unavailable),
    do: state |> head_pipeline_request(parsed) |> TestHook.unavailable()

  # Scores the spy watching an answer the proxy gave itself on that answer
  # as the client gets it: the headers to send, with the spy's
  # `alternera-test-*` lines, and the acc carrying the result for the
  # recording, which keeps the answer's own headers. Without a spy, both
  # come back as they were.
  defp spy_on_answer(state, parsed, acc, status, headers, body) do
    if spied?(parsed) do
      {headers, acc, true} =
        evaluate_buffered_spy(
          parsed,
          acc,
          mock_resp_headers_list(headers),
          status,
          spy_answer_body(state, parsed, status, body)
        )

      _ = emit_spy_eval_telemetry(state, parsed)
      {headers, acc}
    else
      {headers, acc}
    end
  end

  # The body a spy is scored on: none for a HEAD, 1xx, 204 or 304, and read
  # only for a spy that asserts on it, up to the spy cap
  # (`SpyInjection.body_cap/1`); a larger body is scored as empty and the
  # skip reported, as for an upstream's.
  defp spy_answer_body(state, parsed, status, body) do
    cond do
      not answer_has_body?(parsed.method, status) ->
        <<>>

      not SpyInjection.assertions_touch_body?(parsed.spy_info) ->
        <<>>

      true ->
        handle = Body.wrap(body)
        size = Body.size(handle)

        if size <= SpyInjection.body_cap(state.tenant_id) do
          Body.read(handle)
        else
          emit_spy_body_truncated(state, parsed, size)
          <<>>
        end
    end
  end

  defp put_spy_test_info(ctx, acc) do
    case build_spy_test_info(acc) do
      nil -> ctx
      info -> Map.put(ctx, :spy_test_info, info)
    end
  end

  # Evaluate the matched spy, if any, against a buffered response body:
  # returns the head's headers (with the spy lines when one ran), the
  # recording acc, and whether a spy ran.
  defp evaluate_buffered_spy(parsed, acc, resp_headers, status, body) do
    if spied?(parsed) do
      spy_info = parsed.spy_info

      {spy_status, results} =
        SpyInjection.evaluate(spy_info, status_pseudo(status) ++ resp_headers, 0, body)

      headers =
        SpyInjection.finalize_response_headers(
          resp_headers,
          spy_info,
          spy_status,
          results,
          request_test_seq(parsed)
        )

      {headers, stash_spy_result(acc, spy_info, spy_status, results), true}
    else
      {resp_headers, acc, false}
    end
  end

  # Rebuild an HTTP/1.1 response head with chunked framing + spy headers.
  # Strips the upstream framing/connection headers (we own them now) and
  # any pseudo-headers, preserves the rest in order (FR-020).
  # `resp_headers` already carries the spy lines (`SpyInjection.finalize_response_headers/5`).
  # With `content_length: n` the head frames the body by a Content-Length
  # instead (a body a rule rewrote, sent whole). Header names keep the
  # upstream's casing (`restore_response_header_case/2`), as on the
  # streaming path, which relays the raw head.
  defp build_buffered_response_head(parsed, status, resp_headers, opts \\ []) do
    filtered =
      parsed
      |> restore_response_header_case(resp_headers)
      |> Enum.reject(fn {k, _} ->
        name = to_string(k)

        String.starts_with?(name, ":") or
          HeaderUtils.lower_in?(name, ["content-length", "transfer-encoding", "connection"])
      end)

    block =
      Enum.map_join(reject_forbidden_octets(filtered), "", fn {k, v} ->
        "#{k}: #{v}\r\n"
      end)

    # Without a length an HTTP/1.0 client gets the body close-delimited
    # (`http10_client?/1`); the overflow leg closes the connection after it.
    {framing, conn_header} =
      case Keyword.fetch(opts, :content_length) do
        {:ok, length} ->
          {"Content-Length: #{length}\r\n", buffered_connection(parsed, resp_headers, status)}

        :error ->
          if http10_client?(parsed),
            do: {"", "close"},
            else:
              {"Transfer-Encoding: chunked\r\n",
               buffered_connection(parsed, resp_headers, status)}
      end

    "HTTP/1.1 #{status} #{http_status_reason(status)}\r\n" <>
      framing <>
      "Connection: #{conn_header}\r\n" <>
      block <> "\r\n"
  end

  # A single HTTP/1.1 chunk: `<hex-size>\r\n<bytes>\r\n`. Returned as iodata.
  defp chunk_frame(bytes) do
    [Integer.to_string(byte_size(bytes), 16), "\r\n", bytes, "\r\n"]
  end

  defp send_chunk_if_any(_state, <<>>), do: :ok
  defp send_chunk_if_any(state, bytes), do: send_inbound(state, chunk_frame(bytes))

  # A piece of a held body sent after its head: a chunk, or the bytes as
  # they are to an HTTP/1.0 client, whose head declared no framing
  # (`build_buffered_response_head/4`).
  defp send_held_piece(_state, _parsed, <<>>), do: :ok

  defp send_held_piece(state, parsed, bytes) do
    if http10_client?(parsed),
      do: send_inbound(state, bytes),
      else: send_inbound(state, chunk_frame(bytes))
  end

  # Use the tenant's `read_timeout_ms` — or a matched rule's `timeout_ms`
  # override, see `apply_request_overrides/2` — for the upstream
  # response-head recv. Without this the streaming forwarder ignored
  # `update_tenant_response_timeout` and waited the full 30s default,
  # so client-visible "504 Gateway Timeout" never fired before
  # upstream finally responded (test 504 expected → got 200).
  #
  # A Request step's call (`Proxy.ForwardCall`) waits no longer than the
  # time left to its deadline: past it the caller stops this handler, and
  # an exchange still waiting for its upstream is never recorded (its
  # caller's step names an exchange that does not exist). Ended here, the
  # wait answers 504 like any read timeout, recorded with its execution,
  # and the handler reports it before the caller gives up.
  defp response_recv_timeout(state) do
    case call_deadline(state) do
      nil ->
        state.effective_read_timeout_ms

      deadline ->
        left = max(deadline - System.monotonic_time(:millisecond), 0)
        min(state.effective_read_timeout_ms, left)
    end
  end

  # The H1 pool checkout wait: the tenant's `http1_pool_timeout_ms`, else the
  # installation's default (`Settings.get_pool_setting/2`), as the H2→H1
  # bridge reads it (`H2ToH1Translator.checkout_timeout_from/1`).
  defp tenant_pool_checkout_timeout_ms(tenant_id),
    do: Alternera.Settings.get_pool_setting(tenant_id, :http1_pool_timeout_ms)

  # Resolve the tenant's `read_timeout_ms` once (at init). Falls back to the
  # 30s default when unset or on any lookup error.
  defp tenant_read_timeout_ms(nil), do: @recv_timeout_default

  defp tenant_read_timeout_ms(tenant_id) do
    case Alternera.Settings.get_pool_setting(tenant_id, :read_timeout_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @recv_timeout_default
    end
  rescue
    # Falling back to the default is right; the lookup failure itself must
    # not be silent — it can mean the settings cache is broken for the tenant.
    e ->
      Logger.warning(
        "[H1PoolForwarder] read_timeout_ms lookup failed for tenant=#{tenant_id} " <>
          "(using default): #{Exception.message(e)}"
      )

      @recv_timeout_default
  end

  # Resolve the tenant's `inbound_body_min_rate_bytes_per_sec` once (at init);
  # 0 disables the floor. `get_pool_setting/2` already falls back to the
  # integer default for an unset tenant value, so no second fallback here —
  # the H2 codec reads the same setting the same bare way.
  defp tenant_body_min_rate(nil), do: Defaults.inbound_body_min_rate_bytes_per_sec()

  defp tenant_body_min_rate(tenant_id),
    do: Alternera.Settings.get_pool_setting(tenant_id, :inbound_body_min_rate_bytes_per_sec)

  ## ── inbound request-body deadline (idle bound + rate floor) ─────────────
  #
  # Every loop that reads request-body bytes off the inbound socket — the
  # prebuffer, the H1→H1 pumps and the H1→H2 drain — reads through
  # `recv_body/2` under one `BodyRateFloor`, so the idle bound and the
  # throughput floor are enforced identically at every site (see that module
  # for the arithmetic and why a plain idle timeout does not stop a drip).

  # One floor per request body, started where each body loop is entered so a
  # keep-alive request never inherits the previous body's clock.
  defp start_body_floor(state) do
    Map.put(state, :body_floor, new_body_floor(state))
  end

  defp new_body_floor(state) do
    BodyRateFloor.new(state.effective_read_timeout_ms, Map.get(state, :body_min_rate, 0))
  end

  # Receive inbound BODY bytes under the floor. Returns the bytes AND the
  # advanced state. Expiry is `:inbound_body_timeout` (the client went silent)
  # or `:inbound_body_too_slow` (it kept sending, under the floor) — both a
  # 408 via `BodyRateFloor.refusal_status/0`, the same vocabulary the H2→H1
  # translator uses, and distinct from a bare `:timeout`, which downstream
  # still reads as the UPSTREAM not answering.
  defp recv_body(state, n) do
    floor = Map.get(state, :body_floor) || new_body_floor(state)

    case BodyRateFloor.remaining(floor) do
      0 ->
        {:error, BodyRateFloor.expired_reason(floor)}

      timeout ->
        case do_recv_inbound(state, n, timeout) do
          {:ok, bytes} ->
            bytes = top_up_body_read(state, bytes)
            floor = BodyRateFloor.progress(floor, byte_size(bytes))
            {:ok, bytes, Map.put(state, :body_floor, floor)}

          {:error, :timeout} ->
            {:error, BodyRateFloor.expired_reason(floor)}

          {:error, reason} ->
            # Feature 038 (FR-006): this is the INBOUND socket. Wrapped so
            # `continue_exchange/5` can tell a client that dropped mid-upload
            # from an upstream that refused the body — both used to arrive as
            # a bare `:closed` and both used to be answered `502`.
            {:error, {:inbound_recv_failed, reason}}
        end
    end
  end

  # A length-0 read returns whatever the transport had ready, which on a TLS
  # socket is a single decrypted record (16 KiB) and on the reverse listener's
  # default buffer under 10 KiB — a quarter to a seventh of the 64 KiB the
  # pumps used to ask for, i.e. that many more upstream writes per body. The
  # length-0 read is still what lets a slow client show progress, so keep it
  # for the blocking read and then sweep up, without waiting, what has already
  # arrived behind it. Over-read stays safe: every caller takes only the bytes
  # its body still owes from `recv_buffer`.
  @body_read_chunk 64 * 1024

  defp top_up_body_read(_state, bytes) when byte_size(bytes) >= @body_read_chunk, do: bytes

  defp top_up_body_read(state, bytes) do
    case do_recv_inbound(state, 0, 0) do
      {:ok, more} -> top_up_body_read(state, bytes <> more)
      {:error, _} -> bytes
    end
  end

  # Run an upstream-side step (a socket write, a flow-control pause) and hand
  # the time it took back to the floor: it is not the client's time, and
  # charging it would let a slow upstream get a healthy client refused.
  defp timed_upstream(state, fun) do
    started = BodyRateFloor.now()
    result = fun.()

    state =
      case Map.get(state, :body_floor) do
        nil ->
          state

        floor ->
          Map.put(state, :body_floor, BodyRateFloor.exclude(floor, BodyRateFloor.now() - started))
      end

    {result, state}
  end

  # `head` is the response head when it goes out with the body bytes that
  # came with it, `nil` when it is sent already.
  defp recv_body_phase(state, conn, parsed, acc, status, resp_headers, head) do
    case recv_response_body_with_capture(state, conn, parsed, acc, status, resp_headers, head) do
      {:ok, bytes, acc, conn} ->
        # W8.1: body bytes are written to inbound INSIDE H1Connection
        # (recv_body_to), bypassing `send_inbound/2`'s counter — without
        # this the per-connection `bytes_sent` stat missed every response
        # body (the head is counted at its own send).
        incr_counter(state, @ctr_bytes_out, bytes)

        acc =
          acc
          |> append_response_trailers(conn.response_trailers)
          |> Recording.finish_cache_fill()

        finalize_exchange(state, conn, parsed, resp_headers, acc, status)

      {:error, {:inbound_send_failed, {:head_unsent, reason}}, acc, conn} ->
        response_head_unsent(state, conn, parsed, acc, reason)

      {:error, reason, acc, conn} ->
        # Response body streaming failed mid-flight. The upstream status,
        # headers, and the body prefix captured before the failure are
        # already on the acc; record with the original status so the
        # monitor reflects what actually happened.
        Logger.warning(
          "[H1PoolForwarder] response body streaming failed after head was committed " <>
            "(#{parsed.method} #{parsed.host}, status #{status}): #{inspect(reason)} — " <>
            "truncating (closing inbound); cannot downgrade to an error status"
        )

        emit_failure_recording_with_status(state, parsed, acc, reason)

        # The response head (status line + headers, e.g. `200` +
        # `Transfer-Encoding: chunked`) was ALREADY flushed to the client,
        # by `do_recv_phase_streaming/7` or with the first body bytes. The status is
        # committed and immutable — we cannot turn it into a 502/504, and we
        # must not inject a fresh error response into the live body stream
        # (doing so corrupts a chunked stream: the client reads the `HTTP/1.1
        # 502…` bytes where a chunk-size line is expected → `:invalid_chunk_size`).
        # The only correct action is to TRUNCATE: return `{:close, …}` so
        # `run_transaction` skips its `send_error_safe/2` (the pool wraps this
        # as `{:ok, …}`) and drops the worker, closing the inbound connection
        # mid-stream. The client sees an honest incomplete response. This
        # matches nginx (`proxy_read_timeout` closes the conn), Envoy
        # (`upstream_reset_after_response_started` → RST_STREAM), and our own
        # `H2HolderCodec` (RST_STREAM on mid-response upstream failure). We
        # preserve the real upstream `status` so the monitor/telemetry reflect
        # what the client actually received a head for.
        {:close, {:close, state, status}, conn}
    end
  end

  # RFC 9110 §9.2.2 — methods that are guaranteed safe to repeat.
  # Whether the retry policy in force for this request lets it be re-sent
  # after the upstream received it and failed to answer (`RetryPolicy`).
  # A matched rule's `retry_policy` override wins; otherwise the tenant's
  # `retry_policy`, `:safe` by default. Untenanted traffic (an IP-auth miss)
  # has no setting and keeps the idempotent-methods behaviour it always had.
  # The pre-send re-dial on a stale pooled socket is not governed here: the
  # upstream never saw that request.
  # A Request step's call is retried by the step's own policy, so the
  # forward side does not retry it again (FR-055: one level).
  defp retry_permitted?(%{forward_call: %{}}, _parsed), do: false

  defp retry_permitted?(state, parsed) do
    policy =
      request_override(parsed, :retry_policy) ||
        tenant_retry_policy(state.tenant_id)

    RetryPolicy.permits?(policy, parsed.method)
  end

  defp tenant_retry_policy(nil), do: :idempotent

  defp tenant_retry_policy(tenant_id) do
    case tenant_setting(tenant_id, :retry_policy) do
      nil ->
        :safe

      policy ->
        if policy in RetryPolicy.policies() do
          policy
        else
          # Falling back is right; the value must not pass silently — it
          # was written past the tenant resource's constraint, and a tenant
          # whose retries went quiet is otherwise hard to explain.
          Logger.warning(
            "[H1PoolForwarder] unexpected retry_policy #{inspect(policy)} for " <>
              "tenant=#{tenant_id} (using :safe)"
          )

          :safe
        end
    end
  end

  # Errors where retrying with a fresh upstream connection is genuinely
  # likely to succeed because the failure is about THIS connection
  # (peer closed it from under us), not about the upstream itself.
  #
  # Conservatively excluded:
  #   * `:ehostunreach` — host is down; retry won't help
  #   * `{:tls_alert, _}` — cert mismatch / TLS misconfig; retry won't help
  #   * `{:connect_failed, _}` / `{:tls_connect_failed, _}` — upstream is
  #     unreachable; retry just amplifies the failure rate
  #
  # If you find yourself adding more entries, ask whether you're
  # recovering or hiding. If the user gets a 200 after retry, recovery.
  # If the user keeps getting 502s but logs go quieter, hiding.
  defp transient_transport_error?(:closed), do: true
  defp transient_transport_error?(:tls_closed), do: true
  defp transient_transport_error?(:enotconn), do: true
  # T105: a peer-reset keep-alive socket can surface as :epipe / :econnreset
  # instead of :closed; BFF retried these and the pool path must too. Site C
  # (post-head recv) additionally gates on `idempotent?/1`, so this stays
  # strictly safer than BFF's body-less-but-any-method retry.
  defp transient_transport_error?(:epipe), do: true
  defp transient_transport_error?(:econnreset), do: true
  defp transient_transport_error?(_), do: false

  defp finalize_exchange(state, conn, parsed, resp_headers, acc, status) do
    emit_recording(acc, state, parsed, conn)

    # A connection an NTLM/Negotiate exchange signed in would serve the next
    # client as that user: it is retired, not pooled.
    conn = H1ConnectionPool.retire_if_connection_bound(conn, parsed.headers, status, resp_headers)

    case H1Connection.confirm_drain(conn) do
      :ok ->
        decision =
          if parsed.keep_alive? and response_keep_alive?(resp_headers, status) do
            :keep_alive
          else
            :close
          end

        {:ok, {decision, state, status}, conn}

      :discard ->
        # Close-delimited body, non-keep-alive upstream response, or a
        # poisoned worker — pool drops it, and closes this conn's row.
        {:close, {:close, state, status}, conn}

      {:error, :not_drained} ->
        # W8.17: the response has already been fully written to the inbound
        # socket by the time finalize runs — returning `{:error, _}` here
        # made the codec write a stray 502 AFTER the complete response.
        # Latent (every success path marks the conn drained today), but if
        # it ever fires: drop the worker, close inbound, keep the real
        # status. Never a post-response error write.
        emit_drain_failed(state, parsed)

        Logger.warning(
          "[H1PoolForwarder] response finalized with an undrained upstream conn " <>
            "(#{parsed.method} #{parsed.host}) — dropping the worker"
        )

        {:close, {:close, state, status}, conn}
    end
  end

  ## ── recording helpers ─────────────────────────────────────────────────

  defp start_recording(state, parsed) do
    # Recording's `build_url/3` joins `:scheme`, `:authority`, `:path`; the
    # ORIGINAL request-line path (pre-rule) is used so a path/rewrite_url rule
    # doesn't record the rewritten upstream path. `recorded_path/1` also
    # reduces absolute-URI proxy-form targets to path-and-query.
    path = recorded_path(parsed)

    # Record the ORIGINAL client-facing identity (pre-rewrite), not the
    # rewritten upstream target. Falls back to live values when no original
    # was stashed (e.g. callers that didn't go through parse_request_head).
    rec_scheme = Map.get(parsed, :original_scheme) || to_string(state.upstream_scheme)
    rec_host = Map.get(parsed, :original_host) || parsed.host
    rec_port = Map.get(parsed, :original_port) || parsed.port
    rec_authority = "#{rec_host}:#{rec_port}"

    pseudo = [
      {":method", parsed.method},
      {":scheme", rec_scheme},
      {":authority", rec_authority},
      {":path", path}
    ]

    url = "#{rec_scheme}://#{rec_authority}#{path}"
    request_content_type = request_header(parsed, "content-type")

    Recording.start_stream(
      request_headers: pseudo ++ recorded_request_headers(parsed),
      # `parsed.headers`: the parser's list, lower case already.
      request_names_lower?: true,
      dropped_request_headers: Map.get(parsed, :dropped_forwarding),
      # Same anchor as the mock path, so both kinds of exchange measure from
      # the same instant rather than from wherever their recording happened
      # to start.
      started_at: Map.get(parsed, :arrived_at),
      started_mono: Map.get(parsed, :arrived_mono),
      record_id: exchange_record_id(parsed),
      url: url,
      forwarded_url: get_in(parsed, [:forwarded_target, :url]),
      forwarded_host: get_in(parsed, [:forwarded_target, :host]),
      on_overflow: overflow_strategy_for(state.tenant_id, url, parsed),
      directives: meta_of(parsed).directives,
      threshold: BodyStorage.inline_threshold(),
      record_exchange: recording(state),
      tenant_id: state.tenant_id,
      request_content_type: request_content_type
    )
  end

  # Where this request is sent and the Host it is sent with, once the dial
  # target is final (after `apply_reverse_baseline/2`), for a request whose
  # target or Host a pipeline changed (`ForwardedTarget.moved?/2`). The recording
  # keeps each value only when it is not the client's
  # (`Proxy.ForwardedTarget`). A mocked request never reaches the forward
  # legs, so it records neither. `leg` says which Host goes out: the H1 pool
  # applies the reverse site's `:rewrite` Host policy at send time
  # (`reverse_upstream_headers_block/2`), the H1→H2 bridge does not.
  defp put_forwarded_target(state, parsed, leg) do
    if meta_of(parsed).target_rewritten do
      scheme = state |> upstream_scheme_for(parsed) |> to_string()
      path = upstream_path_and_query(parsed.target)

      Map.put(parsed, :forwarded_target, %{
        url: "#{scheme}://#{bracket_ipv6(parsed.host)}:#{parsed.port}#{path}",
        host: forwarded_host_header(state, parsed, leg)
      })
    else
      parsed
    end
  end

  defp upstream_path_and_query("http://" <> _ = target), do: uri_path_and_query(target)
  defp upstream_path_and_query("https://" <> _ = target), do: uri_path_and_query(target)
  defp upstream_path_and_query(target), do: target

  defp forwarded_host_header(
         %{reverse: %{host_header_policy: :rewrite, fixed_upstream: %{} = fixed}},
         _parsed,
         :pool
       ),
       do: reverse_host_value(fixed)

  defp forwarded_host_header(_state, parsed, _leg), do: request_header(parsed, "host")

  # The exchange id `read_request_head/1` minted for this request. Falls back
  # to a fresh id for the handful of callers that synthesize a `parsed` map
  # without going through the reader (tests, h2c handoff) — those just lose
  # id stability across a pool retry, which is what the old behavior was.
  defp exchange_record_id(parsed) do
    Map.get(parsed, :exchange_record_id) || Uniq.UUID.uuid7()
  end

  # Minimal ctx for the pending-row broadcast: enough to identify and route
  # the row, and the same recording opt-out / reverse-direction gating the
  # full emit ctx carries. Deliberately omits everything only a COMPLETED
  # exchange has (upstream protocol, outbound connection id, rule meta).
  defp pending_recording_ctx(state, parsed) do
    put_reverse_recording_ctx(
      %{
        tenant_id: state.tenant_id,
        client_ip: state.client_ip,
        client_protocol: parsed.version,
        record_exchange: recording(state),
        redact_credentials: redact_credentials?(state),
        assistant_traffic: assistant_traffic?(state)
      },
      state,
      parsed
    )
  end

  # A Configuration step's `large_body_recording` decides ahead of the
  # tenant's domain list (`BodyStorage.overflow_strategy_for/3`).
  defp overflow_strategy_for(nil, _url, _parsed), do: :truncate

  defp overflow_strategy_for(tenant_id, url, parsed) when is_binary(tenant_id) do
    BodyStorage.overflow_strategy_for(url, tenant_id, meta_of(parsed))
  end

  defp header_value(headers, name) do
    Enum.find_value(headers, fn {k, v} ->
      if HeaderUtils.lower?(k, name), do: v
    end)
  end

  # When the client sent `Expect: 100-continue`, send the interim
  # response immediately and remove the header so the upstream isn't
  # asked to participate in the same negotiation. Returns the parsed
  # request with Expect stripped from both the decoded headers list and
  # the raw `headers_block` byte buffer.
  #
  # F11. RFC 9110 §10.1.1: "A server that receives a 100-continue expectation
  # in an HTTP/1.0 request MUST ignore that expectation." HTTP/1.0 has no
  # interim responses, so a 1.0 client that does not know `100 Continue` reads
  # it AS the response — a status line it cannot match, with the real response
  # still on the wire behind it. That is a desynchronised response stream, the
  # expensive kind of bug. The expectation is IGNORED, not honoured, so the
  # header is stripped either way: the upstream must not be asked to answer an
  # expectation we already declined to negotiate.
  defp maybe_handle_100_continue(state, parsed) do
    case request_header(parsed, "expect") do
      value when is_binary(value) ->
        if HeaderUtils.lower?(HeaderUtils.trim(value), "100-continue") do
          if parsed.version == "HTTP/1.0" do
            Logger.debug(
              "[H1PoolForwarder] ignoring Expect: 100-continue from an HTTP/1.0 client " <>
                "(RFC 9110 §10.1.1) — no interim sent, header stripped"
            )
          else
            _ = send_inbound(state, "HTTP/1.1 100 Continue\r\n\r\n")
          end

          headers = Enum.reject(parsed.headers, &match?({"expect", _}, &1))
          headers_block = strip_header_line(parsed.headers_block, "expect")

          %{parsed | headers: headers, headers_block: headers_block}
        else
          parsed
        end

      _ ->
        parsed
    end
  end

  # Remove the line for `name` (case-insensitive) from a raw HTTP/1.1
  # header byte block. Each line is `Name: value\r\n`. Used to strip
  # request-side hop-by-hop / Expect / similar headers without
  # re-serializing the whole block. RFC 9112 forbids leading whitespace
  # in header field names, but real-world parsers tolerate it — trim
  # before the prefix match so the strip doesn't silently miss a header
  # that the decoded list dropped (which would let an `Expect:
  # 100-continue` survive on the wire even after we sent 100 inline).
  #
  # `name` is given in lower case (every caller passes a literal).
  defp strip_header_line(block, name) do
    lower = name <> ":"
    lower_len = byte_size(lower)

    block
    |> :binary.split(HeaderUtils.crlf(), [:global])
    |> Enum.reject(fn line ->
      trimmed = String.trim_leading(line)
      prefix = binary_part(trimmed, 0, min(lower_len, byte_size(trimmed)))
      HeaderUtils.lower?(prefix, lower)
    end)
    |> Enum.join("\r\n")
  end

  # The path and query of an absolute-form target, `/` for none: what
  # `URI.parse/1` reads as its `path` and `query`, put together again. The
  # forward door's every request line is in absolute form, and its target
  # was parsed this way about seven times on its way through, each time by
  # the two regexes `URI.parse/1` runs; `after_authority/1` cuts the same
  # text out of the target with two searches. Any other target (the callers
  # send none) goes to `URI.parse/1`.
  defp uri_path_and_query("http://" <> rest), do: after_authority(rest)
  defp uri_path_and_query("https://" <> rest), do: after_authority(rest)

  defp uri_path_and_query(uri) do
    case URI.parse(uri) do
      %URI{path: nil, query: nil} -> "/"
      %URI{path: nil, query: q} -> "/?" <> q
      %URI{path: p, query: nil} -> p
      %URI{path: p, query: q} -> p <> "?" <> q
    end
  end

  # `rest` is the target after `scheme://`. The authority ends at the first
  # `/`, `?` or `#`; a `#` ends what is left (the fragment is no part of the
  # path or the query); an empty path reads as `/`.
  defp after_authority(rest) do
    case :binary.match(rest, HeaderUtils.pattern(:uri_authority_end, ["/", "?", "#"])) do
      :nomatch ->
        "/"

      {at, 1} ->
        tail = binary_part(rest, at, byte_size(rest) - at)

        tail =
          case :binary.match(tail, HeaderUtils.pattern(:uri_fragment, "#")) do
            :nomatch -> tail
            {fragment, 1} -> binary_part(tail, 0, fragment)
          end

        case tail do
          "" -> "/"
          "?" <> _query -> "/" <> tail
          path_and_query -> path_and_query
        end
    end
  end

  defp status_pseudo(status), do: [{":status", Integer.to_string(status)}]

  # The recorder wants the DECODED body view for chunked responses (the
  # decoded `response_body_size`, and decompressable bytes for compressed
  # bodies) — `recv_response_body_with_capture/7` attaches an incremental
  # unwrap decoder to the capture fold when this is true.
  defp chunked_response?(resp_headers) do
    Enum.any?(resp_headers, fn {k, v} ->
      HeaderUtils.lower?(k, "transfer-encoding") and
        String.contains?(HeaderUtils.lower_value(v), "chunked")
    end)
  end

  # Failure-side recording. The success path emits via `emit_recording/4`
  # after `finalize_exchange`; this is the equivalent for every error
  # return where we sent (or are about to send) a non-2xx synthesized by
  # the proxy itself (pool acquire / send_request_head / body streaming /
  # upstream RST). Without this, those 502/503 responses left no
  # `http_exchanges` row — the monitor showed nothing while the client
  # got an opaque "Bad Gateway".
  #
  # `status` is the synthesized client-facing status (502 / 503). The acc
  # may carry partial request headers / body and (for body-streaming
  # failures that already saw upstream headers) the real upstream status —
  # but in that case `emit_failure_recording_with_status/3` is used
  # instead to preserve it.
  # `opts` (feature 038): `termination:` — the reason term in hand; defaults
  # to what the synthesized status already says (`termination_for_status/1`).
  # `termination_phase:` — defaults to `:awaiting_response_head` because a
  # synthesized head means no upstream head ever reached the client; the
  # request-body sites pass `:request_body`. The default must be explicit:
  # `capture_response_headers/2` below stamps `first_byte_mono`, so
  # Recording's own derivation would read the synthesized head as a real one.
  defp emit_failure_recording(state, parsed, acc, status, body_override, opts \\ []) do
    termination = Keyword.get_lazy(opts, :termination, fn -> termination_for_status(status) end)
    phase = Keyword.get(opts, :termination_phase, :awaiting_response_head)

    # Mirror the bytes the client receives in `send_error/2` so the
    # recorded exchange shows `response_text_body` (e.g. "Bad Gateway",
    # "Gateway Timeout") and a `content-type` header — operators
    # diagnosing 502/503/504s in the monitor previously saw an empty
    # body and no content-type, which is indistinguishable from a
    # successful empty response. Callers that send the client a MORE
    # specific body (e.g. handle_tls_failure's certificate reason) pass it
    # as `body_override` so the recorded row matches the wire instead of
    # regressing to the generic status text.
    body = body_override || http_status_body(status)

    synthesized_headers =
      [
        {":status", Integer.to_string(status)},
        {"content-type", "text/plain; charset=utf-8"},
        {"content-length", Integer.to_string(byte_size(body))},
        # `send_error/3` closes the connection after a synthesized failure.
        {"connection", "close"}
      ] ++ retry_after_headers(status)

    acc =
      acc
      |> Recording.capture_response_headers(synthesized_headers)
      |> Recording.capture_response_data(body)

    # Always record a row on failure, even for `ignored_hosts` passthrough
    # — operators need to diagnose upstream-connection failures from the
    # monitor regardless of routine-recording opt-out. Aggregate
    # passthrough stats still fire for the rollup view.
    emit_exchange(acc, failure_ctx(state, parsed, termination, phase), parsed)

    if passthrough_host?(state, parsed) do
      emit_passthrough_stats(state, parsed, acc, status)
    end
  end

  # What a synthesized status says about who ended the exchange, for the
  # sites that hold no more specific reason term.
  defp termination_for_status(400), do: {:proxy_refused, :request_framing}
  defp termination_for_status(413), do: {:proxy_refused, :request_too_large}
  defp termination_for_status(403), do: {:proxy_refused, :refused_policy}
  defp termination_for_status(503), do: {:proxy_refused, :refused_capacity}
  defp termination_for_status(502), do: {:upstream_aborted, :upstream_unreachable}
  defp termination_for_status(504), do: {:upstream_aborted, :upstream_timeout}
  defp termination_for_status(_), do: {:proxy_error, :internal_error}

  # A failure while reading the CLIENT's request body (for inspection, a
  # mock drain, an h2c gather). Bare socket reasons here are the inbound
  # socket — `read_chunked_raw/6` reads it directly — so they are the
  # client's, not an upstream's.
  defp body_read_termination(:body_too_large), do: {:proxy_refused, :request_too_large}
  defp body_read_termination(:spool_failed), do: {:proxy_error, :internal_error}
  defp body_read_termination(:disk_budget), do: {:proxy_refused, :refused_capacity}
  defp body_read_termination(:timeout), do: {:client_aborted, :inbound_body_timeout}

  defp body_read_termination(reason) when reason in [:closed, :econnreset, :tls_closed, :epipe],
    do: {:client_aborted, :inbound_recv_failed}

  defp body_read_termination({:inbound_recv_failed, _} = reason), do: Termination.classify(reason)

  defp body_read_termination(reason)
       when reason in [:inbound_body_timeout, :inbound_body_too_slow],
       do: Termination.classify(reason)

  defp body_read_termination({:secret_reference, _reason}), do: {:proxy_error, :internal_error}
  defp body_read_termination(_reason), do: {:proxy_refused, :request_framing}

  # Variant used when the acc already has a captured upstream response
  # status — we don't want to clobber it with the synthesized 502 — or has
  # NO status because nothing was ever sent (a client gone mid-upload).
  defp emit_failure_recording_with_status(state, parsed, acc, termination, opts \\ []) do
    emit_exchange(
      acc,
      failure_ctx(state, parsed, termination, Keyword.get(opts, :termination_phase)),
      parsed
    )

    if passthrough_host?(state, parsed) do
      emit_passthrough_stats(state, parsed, acc, status_from_acc(acc))
    end
  end

  # Feature 038: `termination` is the term the emit site holds (a socket
  # error, a wrapped inbound failure, a refusal kind, or an already-built
  # `{termination, reason}`); `Recording` classifies it. `phase` is the
  # codec's hint (`:request_body` when the upload was still in flight,
  # `:awaiting_response_head` when the head never reached the client);
  # nil lets Recording derive it from whether a head was captured.
  defp failure_ctx(state, parsed, termination, phase) do
    %{
      tenant_id: state.tenant_id,
      client_ip: state.client_ip,
      client_protocol: parsed.version,
      upstream_protocol: "HTTP/1.1",
      alpn_protocol: if(state.upstream_scheme == :https, do: "http/1.1", else: nil),
      inbound_connection_id: state.inbound_connection_id,
      outbound_connection_id: nil,
      auth_method: get_in(state.auth_info || %{}, [:method]),
      client_id: get_in(state.auth_info || %{}, [:client_id]),
      client: RecordedClient.fields(state.auth_info),
      environment: RequestEnvironment.fetch(state.auth_info),
      draft: DraftCall.recorded(state.auth_info),
      simulation: Simulated.of(state.auth_info),
      draft_run?: DraftCall.runs_draft?(state.auth_info),
      record_exchange: recording(state),
      redact_credentials: redact_credentials?(state),
      assistant_traffic: assistant_traffic?(state),
      # Recording.emit reads this to label the row AND to bypass the
      # rate-limit gate, so aborted/failed rows always reach the monitor and
      # never deduct from the tenant's rate-limit budget.
      termination: Termination.classify(termination),
      termination_phase: phase
    }
    |> put_reverse_recording_ctx(state, parsed)
    |> Map.put(:metadata, recording_meta(parsed))
  end

  # A synthesized 502/504 still names the rules that shaped the request, as
  # the success and bridge-failure emits do: with a rule's `timeout_ms` or
  # `retry_policy` override the rule is the reason for the status, and a row
  # without `applied_pipeline_ids` hides that from the monitor.

  # An internal-token replay can opt out of being recorded as a new exchange.
  # The flag rides in `auth_info`; absent ⇒ record (normal traffic). Read by
  # every recording ctx builder so `Recording.emit/2` can skip the row.
  defp record_exchange?(state), do: recording(state) != false

  # The recording's `record_exchange` (`Recording.record_exchange_of/1`):
  # `true`, `false`, or a message source's `{:unless_empty_receive, source}`.
  defp recording(state), do: Recording.record_exchange_of(state.auth_info)

  # An auth-profile token fetch carries credentials both ways; the flag rides
  # in `auth_info` like `record_exchange` and tells `Recording` to redact them.
  defp redact_credentials?(state) do
    get_in(state.auth_info || %{}, [:redact_credentials]) == true
  end

  # One of the assistant's own model calls (`Alternera.AssistantTraffic`),
  # said by its internal token, never by a header the client could send:
  # `Recording` marks the row and masks its keys, and the request skips the
  # tenant's pipelines and mocks (`admitted_request/2`).
  defp assistant_traffic?(state) do
    get_in(state.auth_info || %{}, [:assistant_traffic]) == true
  end

  # Feature 026 (T022): reverse-proxy recording attribution. Stamped on
  # EVERY recording ctx this module emits (success / failure / mock /
  # bridge) so `Streaming.Recording` (T027) can write the exchange with
  # `direction: :reverse` + `reverse_site_id`. Identity on the forward
  # path (keys simply absent — Recording defaults direction to :forward).
  #
  # The same stamp carries the link of a Request step's call to the
  # exchange whose pipeline made it (`Proxy.ForwardCall`), and the request's
  # trace when it is not the exchange's own id (`put_trace/2`).
  defp put_reverse_recording_ctx(ctx, state, parsed) do
    ctx =
      case Map.get(parsed, :trace_id) do
        trace_id when is_binary(trace_id) -> Map.put(ctx, :trace_id, trace_id)
        _ -> ctx
      end

    ctx =
      case Map.get(state, :forward_call) do
        %{parent_exchange_id: parent} = call when is_binary(parent) ->
          ctx
          |> Map.put(:parent_exchange_id, parent)
          |> then(
            &if(is_binary(call[:made_by]), do: Map.put(&1, :made_by, call.made_by), else: &1)
          )

        _ ->
          ctx
      end

    case Map.get(state, :reverse) do
      %{site_id: site_id} = reverse ->
        ctx
        |> Map.put(:direction, :reverse)
        |> Map.put(:reverse_site_id, site_id)
        # The header this site adds on the wire is not in the recorded head.
        |> Map.put(:sends_correlation_id, Map.get(reverse, :send_correlation_id) == true)

      _ ->
        if no_site?(state), do: Map.put(ctx, :direction, :reverse), else: ctx
    end
  end

  # A reverse site's request the app sent while no site is served here
  # (`Proxy.ReplayExecutor`): recorded as the reverse request it is.
  defp no_site?(%{forward_call: %{no_site: true}}), do: true
  defp no_site?(_state), do: false

  defp emit_recording(acc, state, parsed, conn) do
    if passthrough_host?(state, parsed) do
      # No recording links what the exchange held: its files go now.
      emit_passthrough_stats(state, parsed, acc, status_from_acc(acc))
      tell_redaction(parsed)
      release_held_bodies(parsed)
    else
      do_emit_recording(acc, state, parsed, conn)
    end
  end

  # Per `ignored_hosts` / `record_selected` gating: when the request's
  # host is in the tenant's passthrough set, the streaming pool path
  # MUST NOT write an `http_exchanges` row (that's the legacy parse-
  # reserialize behavior we preserve here). We still emit aggregate
  # `passthrough_stats` so operators get the usual host/byte/count
  # rollups in the monitor.
  defp passthrough_host?(state, parsed) do
    ProxyHelpers.should_ignore_host?(parsed.host, state.tenant_id)
  end

  defp status_from_acc(%{response_status: nil}), do: 0
  defp status_from_acc(%{response_status: s}) when is_integer(s), do: s
  defp status_from_acc(_), do: 0

  defp emit_passthrough_stats(state, parsed, acc, status) do
    duration_us =
      case acc do
        %{started_mono: t0} when is_integer(t0) ->
          System.monotonic_time(:microsecond) - t0

        _ ->
          0
      end

    PassthroughStatsCollector.record_passthrough_request(
      state.tenant_id,
      %{
        type: :http_passthrough,
        host: parsed.host,
        status_code: status,
        bytes_sent: 0,
        bytes_received: 0,
        response_time_us: duration_us,
        request_count: 1,
        reason: "h1_pool_passthrough"
      }
    )
  rescue
    error ->
      Logger.warning("[H1PoolForwarder] passthrough stats record failed: #{inspect(error)}")
      :ok
  end

  defp do_emit_recording(acc, state, parsed, conn) do
    ctx = %{
      tenant_id: state.tenant_id,
      client_ip: state.client_ip,
      client_protocol: parsed.version,
      # The H1 pool path always speaks HTTP/1.1 to upstream — the
      # worker advertises ALPN "http/1.1" on TLS connects. Override
      # Recording's H2-defaulted `upstream_protocol` so the UI shows
      # the correct upstream side.
      upstream_protocol: "HTTP/1.1",
      alpn_protocol: if(state.upstream_scheme == :https, do: "http/1.1", else: nil),
      # Connection IDs from `ConnectionRecorder`. Without these the
      # http_exchange row can't be joined to its inbound/outbound
      # connection lifetime metadata (FR-033a). The inbound id is
      # threaded from the dispatcher; the outbound id is captured by
      # `H1Connection.connect_if_needed/1` on the first use of the
      # worker.
      inbound_connection_id: state.inbound_connection_id,
      outbound_connection_id: conn.outbound_record_id,
      # auth_info shape:
      #   %{method: :ip | "client", ip: ..., tenant_id: ...,
      #     display_name: ..., client_id: ...,
      #     inbound_connection_id: ...}
      # Threaded so the recorder records `auth_method`/`client_id`
      # for streaming exchanges with parity to the legacy path.
      auth_method: get_in(state.auth_info || %{}, [:method]),
      client_id: get_in(state.auth_info || %{}, [:client_id]),
      client: RecordedClient.fields(state.auth_info),
      environment: RequestEnvironment.fetch(state.auth_info),
      draft: DraftCall.recorded(state.auth_info),
      simulation: Simulated.of(state.auth_info),
      draft_run?: DraftCall.runs_draft?(state.auth_info),
      record_exchange: recording(state),
      redact_credentials: redact_credentials?(state),
      assistant_traffic: assistant_traffic?(state)
    }

    ctx = put_reverse_recording_ctx(ctx, state, parsed)

    # Thread rule-engine bookkeeping (pipelines_applied / matching_pipelines) and,
    # when a spy ran this request, the assertion result so the recorder
    # writes a `test_executions` row (T098). Mirrors the H2 holder emit.
    ctx = Map.put(ctx, :metadata, recording_meta(parsed))

    ctx = put_spy_test_info(ctx, acc)

    result = emit_exchange(acc, ctx, parsed)
    dispatch_auto_mock(result, state, parsed)
    result
  end

  # Both emit sites (H1→H1 here and H1→H2 in `emit_bridge_recording`)
  # fire the same `ALTERNERA-TEST-CREATE/UPDATE/DELETE` post-emit
  # hook against the `{:ok, view}` returned by `Recording.emit/2`. The
  # actual dispatch lives in `Testing.AutoMockDispatch` so both call
  # sites stay in lockstep — the bridge path missing this hook was the
  # root cause fixed in 8297462b.
  defp dispatch_auto_mock({:ok, exchange_view}, state, parsed) do
    # Thread the request map so AutoMockCreator can run duplicate detection
    # (idempotent CREATE) and match the right test on UPDATE — both skip
    # when `:request_data` is nil. `build_pipeline_request/2` is the same
    # method/url/headers/query shape `TestMatcher.find_matching_test/2`
    # consumes.
    # Key the generated mock + dedup on the ORIGINAL client request (the same
    # identity the recording captured), not the rewritten upstream target —
    # otherwise the mock's conditions (built from the recorded exchange URL)
    # and the dedup request_data would disagree and every replay would
    # re-create duplicates.
    request_data = with_original_identity(build_pipeline_request(state, parsed), parsed)

    TestHook.dispatch(
      exchange_view,
      parsed.headers,
      state.tenant_id,
      request_data,
      state.reverse,
      state.auth_info
    )
  end

  defp dispatch_auto_mock(_other, _state, _parsed), do: :ok

  # A pipeline's own answer (a Respond, an Implementation of its own, an On
  # error that answered) is captured as a pipeline test when the request
  # asked for one, never as a mock or spy: `only: [:pipeline]` (spec 067
  # FR-050). A failure the proxy answered is no answer to test against.
  # An On error answer to an upstream failure is not captured: a stub
  # cannot hold the failure the test would replay.
  defp capture_pipeline_answer(result, _state, _parsed, %{upstream_failure: true}), do: result

  defp capture_pipeline_answer({:ok, exchange_view} = result, state, parsed, %{status: :respond}) do
    request_data = with_original_identity(build_pipeline_request(state, parsed), parsed)

    TestHook.dispatch(
      exchange_view,
      parsed.headers,
      state.tenant_id,
      request_data,
      state.reverse,
      state.auth_info,
      only: [:pipeline]
    )

    result
  end

  defp capture_pipeline_answer(result, _state, _parsed, _stop), do: result

  # Override a pipeline_request's identity (scheme/host/port/path/query/url + Host
  # header) with the original client-facing target captured at parse time.
  # No-op when nothing was stashed.
  #
  # Used by BOTH auto-mock creation and mock/spy matching: a `rewrite_host`
  # (erp.local:443 -> localhost:8112) or `path`/`rewrite_url` rewrite mutates
  # `parsed` in place, so without this the matcher would evaluate conditions
  # against the rewritten upstream target while every test authored from a
  # recorded exchange carries the original client URL — the two could never
  # agree and the test never fired. The path reverts via `recorded_path/1`
  # (the same source `start_recording/2` records from), keeping matching and
  # recording consistent — and at parity with H2's identity revert.
  # Headers a pipeline added or modified, other than Host, are preserved, so
  # header matchers still see the request as the pipelines left it.
  defp with_original_identity(request_data, parsed) do
    case Map.get(parsed, :original_host) do
      nil ->
        request_data

      orig_host ->
        orig_port = Map.get(parsed, :original_port) || request_data.port
        orig_scheme = Map.get(parsed, :original_scheme) || request_data.scheme
        {clean_path, query_string, query_params} = split_target(recorded_path(parsed))

        path_q =
          if query_string == "", do: clean_path, else: "#{clean_path}?#{query_string}"

        %{
          request_data
          | scheme: orig_scheme,
            host: orig_host,
            port: orig_port,
            path: clean_path,
            query_string: query_string,
            query_params: query_params,
            url: "#{orig_scheme}://#{orig_host}:#{orig_port}#{path_q}",
            headers: headers_list_to_map(recorded_request_headers(parsed))
        }
    end
  end

  # A relayed `101` is terminal on this path, not interim: past it the socket is
  # no longer HTTP/1.1 framed in either direction, so the inbound connection
  # must close rather than loop reading another request from a client that
  # believes it now owns a tunnel. Status-blind, this returned `true` for a 101
  # via the catch-all (`Connection: upgrade` is not `close`) and the loop
  # carried on.
  defp response_keep_alive?(_headers, 101), do: false

  defp response_keep_alive?(headers, _status) do
    case Enum.find_value(headers, fn {k, v} ->
           if k == "connection", do: HeaderUtils.lower_value(v)
         end) do
      "close" -> false
      _ -> true
    end
  end

  ## ── request body streaming ────────────────────────────────────────────

  defp stream_request_body(state, conn, %{body_mode: :none}, acc) do
    case H1Connection.send_body_eof(conn, nil) do
      {:ok, conn} -> {:ok, state, conn, acc}
      err -> err
    end
  end

  defp stream_request_body(state, conn, %{body_mode: :content_length, content_length: n}, acc) do
    pump_request_body_cl(start_body_floor(state), conn, n, acc)
  end

  defp stream_request_body(state, conn, %{body_mode: :chunked}, acc) do
    pump_request_body_chunked(start_body_floor(state), conn, acc)
  end

  defp pump_request_body_cl(state, conn, 0, acc) do
    case H1Connection.send_body_eof(conn, nil) do
      {:ok, conn} -> {:ok, state, conn, acc}
      err -> err
    end
  end

  defp pump_request_body_cl(state, conn, remaining, acc)
       when byte_size(state.recv_buffer) > 0 do
    take = min(remaining, byte_size(state.recv_buffer))
    chunk = binary_part(state.recv_buffer, 0, take)
    rest = binary_part(state.recv_buffer, take, byte_size(state.recv_buffer) - take)

    {sent, state} = timed_upstream(state, fn -> H1Connection.send_body_chunk(conn, chunk) end)

    case sent do
      {:ok, conn} ->
        pump_request_body_cl(
          %{state | recv_buffer: rest},
          conn,
          remaining - take,
          Recording.capture_request_data(acc, chunk)
        )

      err ->
        err
    end
  end

  defp pump_request_body_cl(state, conn, remaining, acc) do
    # Length 0 (see `read_n_raw/3`); the clause above splits and forwards.
    case recv_body(state, 0) do
      {:ok, bytes, state} ->
        pump_request_body_cl(%{state | recv_buffer: bytes}, conn, remaining, acc)

      {:error, reason} ->
        {:error, reason, conn}
    end
  end

  defp pump_request_body_chunked(state, conn, acc) do
    decoder = H1ChunkedDecoder.new()
    cap_dec = H1ChunkedDecoder.new(unwrap: true)
    do_pump_chunked(state, conn, decoder, state.recv_buffer, acc, cap_dec)
  end

  defp do_pump_chunked(state, conn, decoder, buffer, acc, cap_dec) do
    case H1ChunkedDecoder.feed(decoder, buffer) do
      {:done, consumed, leftover, _request_trailers} ->
        # `consumed` already ends with the client's `0\r\n\r\n` terminator
        # (raw passthrough decoder) — see `do_pump_chunked_with_buf/7`.
        with {:ok, conn} <- H1Connection.send_body_chunk(conn, consumed),
             {:ok, conn} <- H1Connection.finish_raw_body(conn) do
          {decoded, _cap_dec} = unwrap_chunked_for_capture(cap_dec, consumed)

          {:ok, %{state | recv_buffer: leftover}, conn,
           Recording.capture_request_data(acc, decoded)}
        end

      {:more, consumed, new_decoder} ->
        {sent, state} =
          timed_upstream(state, fn -> H1Connection.send_body_chunk(conn, consumed) end)

        case sent do
          {:ok, conn} ->
            {decoded, cap_dec} = unwrap_chunked_for_capture(cap_dec, consumed)

            case recv_body(%{state | recv_buffer: <<>>}, 0) do
              {:ok, more_bytes, state} ->
                do_pump_chunked(
                  state,
                  conn,
                  new_decoder,
                  more_bytes,
                  Recording.capture_request_data(acc, decoded),
                  cap_dec
                )

              {:error, reason} ->
                {:error, reason, conn}
            end

          err ->
            err
        end

      {:error, reason} ->
        {:error, reason, conn}
    end
  end

  # W7.2: decode the raw chunked wire segment consumed this step into the
  # entity-body view for the recording tee / inspection buffer. The
  # upstream send keeps the verbatim wire bytes; only the CAPTURE views
  # unwrap. `consumed` is a prefix-continuation of the same wire stream
  # the framing decoder just validated, so the unwrap decoder tracks it
  # split-for-split (`:error` is unreachable in practice; fall back to the
  # raw bytes like `capture_response_chunk/2` does, and log).
  #
  # Public (`@doc false`) so the unit tests can pin the decoded-view
  # capture without a full exchange.
  @doc false
  def unwrap_chunked_for_capture(:done, _consumed), do: {<<>>, :done}

  def unwrap_chunked_for_capture(cap_dec, consumed) do
    case H1ChunkedDecoder.feed(cap_dec, consumed) do
      {:more, decoded, next} ->
        {decoded, next}

      {:done, decoded, _leftover, _trailers} ->
        {decoded, :done}

      {:error, reason} ->
        Logger.warning(
          "[H1PoolForwarder] chunked capture decode failed: #{inspect(reason)}; " <>
            "capturing raw wire bytes for this segment"
        )

        {consumed, :done}
    end
  end

  # W7.2: the recording view of a prebuffered request body. `raw_body` is
  # the exact wire bytes kept for verbatim upstream replay; for a chunked
  # request those carry transfer framing, which must never reach the
  # stored body (wrong body/size; chunked+gzip becomes undecodable).
  #
  # Public (`@doc false`) for the unit tests.
  @doc false
  # A body a rule rewrote is recorded as the client sent it
  # (`put_rewritten_request_body/3`).
  def recordable_request_body(%{original_request_body: original}, _raw_body), do: original

  # A body held for the steps: its entity, unwrapped when it was read
  # (`request_entity/3`), a handle when it was spooled.
  def recordable_request_body(%{request_entity: entity}, _raw_body), do: entity

  def recordable_request_body(%{body_mode: :chunked}, raw_body),
    do: unwrap_chunked_body(raw_body)

  def recordable_request_body(_parsed, raw_body), do: raw_body

  # The request body into the recording: a binary at once, a held body
  # (`Plugin.Body`) chunk by chunk, never whole in memory.
  defp capture_request_body(acc, body, at) when is_binary(body),
    do: Recording.capture_request_data(acc, body, at)

  defp capture_request_body(acc, body, at),
    do: body |> Body.stream() |> Enum.reduce(acc, &Recording.capture_request_data(&2, &1, at))

  ## ── response receive ──────────────────────────────────────────────────

  # Stream the response body to the inbound socket, feeding the recording
  # BodyTee INCREMENTALLY per forwarded chunk (the tee is threshold-capped:
  # past the inline threshold it truncates to size-counting or spills to
  # file) instead of consing the full body in memory and re-decoding it
  # post-hoc — a 1 GB download used to cost ~3 GB of transient heap here.
  #
  # Chunked responses: the inbound client must receive the RAW framed
  # bytes verbatim (that's what the sink writes), but the recorder stores
  # the DECODED view — an incremental `H1ChunkedDecoder` rides on the fold
  # and decodes each raw chunk as it passes (decoder state is tiny).
  #
  # When recording can't possibly happen for this exchange
  # (`recording_possible?/1`), neither tee nor decoder is attached — the
  # only per-chunk work is the forward itself.
  #
  # The recording acc rides back on both the ok and error shapes so
  # mid-stream failures still record what the client received.
  defp recv_response_body_with_capture(state, conn, parsed, acc, status, resp_headers, head) do
    unwrap? = Map.get(parsed, :dechunk_response, false)

    cond do
      parsed.method == "HEAD" ->
        # HEAD responses MUST NOT have a body even if Content-Length says
        # otherwise. The conn doesn't know the request method, so we
        # short-circuit here. The conn must still be marked drained
        # (`send_request_head/4` set `drained?: false`) — otherwise
        # `finalize_exchange`'s `confirm_drain` returns
        # {:error, :not_drained}, which made `run_transaction` write a
        # stray 502 AFTER the already-sent response and drop the healthy
        # pooled worker on every HEAD/204/304 exchange.
        {:ok, 0, acc, H1Connection.mark_response_bodyless(conn)}

      status in [204, 304] ->
        {:ok, 0, acc, H1Connection.mark_response_bodyless(conn)}

      response_tee?(state, acc) ->
        # Relayed decoded (`dechunk_for_http10/5`), the tee sees the
        # decoded bytes already.
        decoder =
          if chunked_response?(resp_headers) and not unwrap?,
            do: H1ChunkedDecoder.new(unwrap: true),
            else: nil

        fold0 = %{rec: acc, decoder: decoder}

        case H1Connection.recv_body_to(conn, state.inbound_socket, fold0,
               head: head,
               tee: &touch_and_capture_response_chunk/2,
               unwrap_chunked: unwrap?,
               timeout_ms: response_recv_timeout(state)
             ) do
          {:ok, total, fold, conn} -> {:ok, total, fold.rec, conn}
          {:error, reason, fold, conn} -> {:error, reason, fold.rec, conn}
        end

      true ->
        # Honor `effective_read_timeout_ms` here too (matches the spy path and
        # the response-head recv) — without it these ordinary-body recvs fall
        # back to H1Connection's hardcoded 60s default, so a tenant that
        # configured a short read timeout to fail fast on stalled upstreams
        # still waited the full default.
        H1Connection.recv_body_to(conn, state.inbound_socket, acc,
          head: head,
          tee: &touch_on_response_chunk/1,
          unwrap_chunked: unwrap?,
          timeout_ms: response_recv_timeout(state)
        )
    end
  end

  # The response body is the one stretch of an exchange that does not pass
  # through `send_inbound/2`: `H1Connection.recv_body_to/4` is handed the
  # client socket and writes to it itself, so nothing touched the
  # ConnectionTracker row between the response head and the next request.
  # `cleanup_stale/0` therefore hard-killed any download or event stream
  # still running `connection_idle_timeout_s` (300 s) after its head went
  # out, however fast it was moving (reproduced 2026-09-19 —
  # h1_pool_forwarder_tracker_touch_test.exs). A tee runs only after a
  # successful write to the client, so this is liveness in the same sense as
  # `send_inbound/2`: a client that has stopped reading still goes stale.
  #
  # Cost, measured the same day on 50 MB downloads (https Heavy, large
  # payloads, old and new forwarder interleaved twice, 3 replicates each):
  # 14,190,334 -> 14,209,775 reductions per request, +0.14%, which is ~24
  # per 64 KB chunk; throughput 855 vs 869 MB/s, inside the noise.
  defp touch_on_response_chunk(_bytes), do: touch_tracker_activity()

  defp touch_and_capture_response_chunk(bytes, fold) do
    touch_tracker_activity()
    capture_response_chunk(bytes, fold)
  end

  # Fold tee for response body bytes: runs IN THIS PROCESS (we own the
  # H1Connection, no GenServer hop) and captures into the acc's
  # threshold-capped BodyTee per chunk. With a decoder on the fold the
  # tee receives RAW chunked wire bytes (exactly what went to inbound)
  # and captures the decoded output; without one (content-length /
  # close-delimited bodies) the bytes are captured as-is.
  #
  # The `{:error, _}` decoder leg is a can't-happen guard — the conn's
  # own framing decoder validated the same bytes before they reached the
  # tee. If it ever fires we stop decoding and capture the raw bytes from
  # there on, so the recording still lands (wire form — the same fallback
  # the old post-hoc `maybe_unwrap_chunked` used for undecodable bodies).
  #
  # Public (`@doc false`) so the unit tests can pin the incremental
  # decode-and-capture behaviour without standing up a pooled upstream.
  @doc false
  def capture_response_chunk(bytes, %{decoder: nil} = fold) do
    %{fold | rec: Recording.capture_response_data(fold.rec, bytes)}
  end

  def capture_response_chunk(_bytes, %{decoder: :done} = fold), do: fold

  def capture_response_chunk(bytes, %{decoder: decoder} = fold) do
    case H1ChunkedDecoder.feed(decoder, bytes) do
      {:more, decoded, next_decoder} ->
        %{fold | rec: Recording.capture_response_data(fold.rec, decoded), decoder: next_decoder}

      {:done, decoded, _leftover, _trailers} ->
        %{fold | rec: Recording.capture_response_data(fold.rec, decoded), decoder: :done}

      {:error, _} ->
        %{fold | rec: Recording.capture_response_data(fold.rec, bytes), decoder: nil}
    end
  end

  # Cheapest "can a recording possibly happen for this exchange?" gate,
  # checked BEFORE attaching the per-chunk capture tee. `Recording.emit/2`
  # unconditionally :noops when `tenant_id` is nil or the auth_info opted
  # out (`record_exchange: false` — internal replays); those are the only
  # predicates checkable up front without side effects (the rate-limit
  # gate mutates per-window counters at emit time, and passthrough hosts
  # still record failure rows, so neither can pre-gate the capture). When
  # the gate passes but the emit is later denied anyway, memory stays
  # bounded regardless: the BodyTee is threshold-capped (`:truncate` keeps
  # ≤ threshold bytes in memory; `:spill_to_file` writes to disk).
  #
  # Public (`@doc false`) so the unit tests can pin the gate.
  @doc false
  def recording_possible?(state) do
    state.tenant_id != nil and record_exchange?(state)
  end

  # Whether the response body is teed: for the recording, or for a
  # response cache's copy (`Recording.cache_fill?/1`), which is kept
  # whether or not the exchange can be recorded.
  defp response_tee?(state, acc), do: recording_possible?(state) or Recording.cache_fill?(acc)

  ## ── inbound transport helpers ─────────────────────────────────────────

  defp send_inbound(%{inbound_socket: s, inbound_transport: :tcp} = state, data) do
    incr_counter(state, @ctr_bytes_out, iodata_byte_size(data))
    # Every byte toward the client is liveness — keeps a long streaming
    # response (download/SSE) from being reaped as "idle" mid-transfer.
    touch_tracker_activity()
    :gen_tcp.send(s, data)
  end

  defp send_inbound(%{inbound_socket: s, inbound_transport: :tls} = state, data) do
    incr_counter(state, @ctr_bytes_out, iodata_byte_size(data))
    touch_tracker_activity()
    :ssl.send(s, data)
  end

  defp iodata_byte_size(data) when is_binary(data), do: byte_size(data)
  defp iodata_byte_size(data) when is_list(data), do: IO.iodata_length(data)
  defp iodata_byte_size(_), do: 0

  # A body's held start put back (`put_back_held/2`) is read before the
  # socket, and not counted again: its bytes were counted as they arrived.
  # At its end the descriptor closes and the socket follows.
  defp do_recv_inbound(%{inbound_prefix: fd} = state, n, t) when fd != nil do
    case :file.read(fd, if(n == 0, do: @body_read_chunk, else: n)) do
      {:ok, data} when n == 0 or byte_size(data) == n ->
        {:ok, data}

      {:ok, data} ->
        with {:ok, more} <-
               do_recv_inbound(%{state | inbound_prefix: nil}, n - byte_size(data), t),
             do: {:ok, data <> more}

      _eof_or_closed ->
        _ = :file.close(fd)
        do_recv_inbound(%{state | inbound_prefix: nil}, n, t)
    end
  end

  defp do_recv_inbound(%{inbound_socket: s, inbound_transport: :tcp} = state, n, t) do
    case :gen_tcp.recv(s, n, t) do
      {:ok, data} = ok ->
        incr_counter(state, @ctr_bytes_in, byte_size(data))
        # Inbound bytes are liveness too — a long slow client UPLOAD produces
        # no send_inbound writes until the response starts, and must not be
        # reaped as "idle" mid-transfer.
        touch_tracker_activity()
        ok

      other ->
        other
    end
  end

  defp do_recv_inbound(%{inbound_socket: s, inbound_transport: :tls} = state, n, t) do
    case :ssl.recv(s, n, t) do
      {:ok, data} = ok ->
        incr_counter(state, @ctr_bytes_in, byte_size(data))
        touch_tracker_activity()
        ok

      other ->
        other
    end
  end

  # `:ssl` sockets are an 8-tuple `{:sslsocket, _, _, _, _, _, _, _}` — the
  # 3-tuple pattern below would never match. Use a guard on the tag.
  defp socket_transport(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket, do: :tls
  defp socket_transport(_), do: :tcp

  defp close_inbound(%{inbound_socket: s, inbound_transport: :tcp}), do: :gen_tcp.close(s)
  defp close_inbound(%{inbound_socket: s, inbound_transport: :tls}), do: :ssl.close(s)

  # The close at the end of a connection. A response written with
  # `Connection: close` can leave the request body unread: a 413 at the head
  # for a Content-Length over a limit, a 400, a pipeline's stop or a mock
  # answered before the body. A plain close then resets the connection under
  # a client still writing its upload, and the client loses the response.
  # Linger instead (RFC 9112 §9.6, `LingeringClose`); when the client has
  # already closed, the drain ends at once. A connection idle between
  # requests (`:idle`, see `loop/1`) and a head that timed out are closed
  # plainly: no request is unread, and lingering would only hand a slow
  # client the time back and hold an idle one's handler. The tenant slot this
  # handler holds is released before the drain, so a client that keeps its
  # side open holds no tenant capacity while it lingers; the per-IP limit (and
  # a reverse site's connection limit) still count it until the handler exits.
  defp close_inbound_after(state, :idle), do: close_inbound(state)

  defp close_inbound_after(state, {:error, reason})
       when reason in [:timeout, :head_deadline_exceeded, :head_read_timeout],
       do: close_inbound(state)

  defp close_inbound_after(%{inbound_socket: s}, _result) do
    ProxyHelpers.release_tenant_slot_if_claimed()
    _ = LingeringClose.close(s)
    :ok
  end

  # 503 means "temporarily overloaded, come back" (per-tenant StreamBudget
  # exhausted or upstream pool checkout timed out) — tell the client WHEN via
  # Retry-After (RFC 9110 §10.2.3). Both pressure sources clear on the
  # StreamBudget tick / pool drain cadence, i.e. seconds, not minutes.
  # Single source for the header: `send_error/2` (wire bytes) and
  # `emit_failure_recording/4` (recorded exchange) both derive from it so the
  # monitor always mirrors what the client received.
  @retry_after_seconds 2

  defp retry_after_headers(503),
    do: [{"retry-after", Integer.to_string(@retry_after_seconds)}]

  defp retry_after_headers(_status), do: []

  # `body_override` lets failure paths that KNOW the reason (TLS
  # classification, connect refused, pool exhaustion) put it on the wire
  # instead of the bare status text — callers must record the same string
  # via `emit_failure_recording/5` so the monitor mirrors the wire.
  defp send_error(state, code, body_override \\ nil, headers \\ @text_error_headers) do
    body = body_override || http_status_body(code)
    content = Enum.map_join(headers, fn {name, value} -> "#{name}: #{value}\r\n" end)

    retry_after =
      Enum.map_join(retry_after_headers(code), fn {name, value} -> "#{name}: #{value}\r\n" end)

    response =
      "HTTP/1.1 #{code} #{http_status_reason(code)}\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n" <>
        content <>
        retry_after <>
        draft_lines(state) <>
        "Connection: close\r\n\r\n" <> body

    incr_counter(state, @ctr_bytes_out, byte_size(response))

    case state.inbound_transport do
      :tcp -> :gen_tcp.send(state.inbound_socket, response)
      :tls -> :ssl.send(state.inbound_socket, response)
    end
  end

  # A draft call's fields on an error the proxy answers itself, "" for any
  # other request.
  defp draft_lines(state) do
    state.auth_info
    |> DraftCall.answer_fields()
    |> Enum.map_join(fn {name, value} -> "#{name}: #{value}\r\n" end)
  end

  defp send_error_safe(state, code, body_override \\ nil, headers \\ @text_error_headers) do
    send_error(state, code, body_override, headers)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  # Delegate to Plug's status table (the project's single source for reason
  # phrases) instead of carrying a local 19-clause copy — the local table had
  # drifted from the bridge translator's (422 "Unprocessable Entity" vs
  # Plug's "Unprocessable Content") and labeled every unlisted code "Error".
  # Mirrors `Bridge.H1ToH2Translator.reason_phrase/1`, including the
  # conventional fallback for unregistered codes (`reason_phrase/1` raises).
  defp http_status_reason(status) do
    Status.reason_phrase(status)
  rescue
    _ -> "Unknown"
  end

  defp http_status_body(400), do: "Bad Request"
  defp http_status_body(403), do: "Forbidden"
  defp http_status_body(502), do: "Bad Gateway"
  defp http_status_body(503), do: "Service Unavailable"
  defp http_status_body(504), do: "Gateway Timeout"
  defp http_status_body(_), do: "Error"

  ## ── pool acquire opts ─────────────────────────────────────────────────

  # Pool size is read at first acquisition for a `(tenant_id, host, port,
  # scheme)` key. Subsequent acquires for the same key see the existing
  # pool and ignore size opts (NimblePool's pool_size is fixed at start).
  # Saving a new `streaming_h1_pool_size` bumps the tenant's pool
  # generation (`PoolManager`), so the next acquire misses the registry and
  # spawns a pool at the new size while the old one drains.
  #
  # `streaming_h1_pool_max_overflow` is intentionally NOT supported — the
  # cut-#2 NimblePool architecture has no overflow concept. The original
  # poolboy-era contract called for it but switching to NimblePool was a
  # ~17% throughput win that we did not give back for that ergonomic.
  # Feature 028: resolve the tenant's upstream client identity for this
  # dial and fold its fingerprint into the pool-acquire opts. Pure ETS
  # read. Only :https dials carry an identity. Poisoned (stored key
  # unrecoverable) fails CLOSED — dialing identity-less would reproduce
  # the upstream's mTLS rejection with a worse symptom (FR-011).
  defp select_client_identity(state, parsed, scheme) do
    ClientIdentityStore.acquire_opts(
      state.tenant_id,
      parsed.host,
      scheme,
      pool_acquire_opts(state, parsed),
      "H1PoolForwarder"
    )
  end

  defp pool_acquire_opts(state, parsed) do
    # Feature 026: mark reverse-proxy connections so the H1 pool key isolates
    # them and H1Connection.connect_upstream applies the guard's reverse check
    # to the site's fixed upstream. Malformed reverse upstreams never reach
    # here (handle_connection/2 fails closed).
    case {dial_trust(state, parsed), Map.get(state, :reverse)} do
      {false, _reverse} ->
        tenant_pool_size_opts(state)

      # The site's own upstream: the site's pool at the site's current size
      # (read per request, so a saved size reaches open connections too). The
      # tenant's `streaming_h1_pool_size` is the forward door's and does not
      # apply.
      {true, %{site_id: site_id}} when is_binary(site_id) ->
        [{:reverse_trusted?, true} | SiteCache.upstream_pool_opts(site_id)]

      {trust, _reverse} ->
        [{:reverse_trusted?, trust} | tenant_pool_size_opts(state)]
    end
  end

  defp tenant_pool_size_opts(state) do
    case Alternera.SettingsCache.get_setting(state.tenant_id, :streaming_h1_pool_size, nil) do
      size when is_integer(size) and size > 0 -> [size: size]
      _ -> []
    end
  end

  # The `reverse_trusted?` of a dial, in the pool key with the rest: true for
  # a reverse site's own upstream, `:reserved` for a plugin's own call to a
  # name it claims (`SsrfProtection.resolve_upstream/4`).
  defp dial_trust(state, parsed) do
    if reserved_target(state, parsed), do: :reserved, else: reverse_trusted?(state, parsed)
  end

  # A plugin's call to a name it claims (`ForwardCall`'s `upstream:`), while
  # the request still goes to that name and the name is still that plugin's.
  # A forward pipeline can move the call; it is then an ordinary request,
  # without the dial, the protocol or the headers.
  defp reserved_target(%{forward_call: %{reserved: %{host: host, plugin: plugin} = r}}, parsed) do
    with true <- is_binary(parsed.host) and ReservedUpstreams.normalize(parsed.host) == host,
         {:ok, %{id: ^plugin}} <- ReservedUpstreams.owner(host) do
      r
    else
      _moved -> nil
    end
  end

  defp reserved_target(_state, _parsed), do: nil

  # The plugin's headers (a token), written as the request leaves: nothing a
  # pipeline step or the recording sees holds them. First in the head.
  defp reserved_headers(state, parsed) do
    case reserved_target(state, parsed) do
      %{headers: headers} -> headers
      nil -> []
    end
  end

  # The plugin's value is the one that leaves: a header of the same name a
  # forward pipeline step set is dropped from the head, so the upstream
  # never reads two. The names are lower-cased (`ForwardCall`).
  defp strip_reserved_lines(headers_block, []), do: headers_block

  defp strip_reserved_lines(headers_block, reserved) do
    names = Enum.map(reserved, &elem(&1, 0))

    headers_block
    |> :binary.split(HeaderUtils.crlf(), [:global])
    |> Enum.reject(&header_line_named?(&1, names))
    |> Enum.join("\r\n")
  end

  # The same for the H2 bridge's header list, the plugin's first.
  defp with_reserved_headers([], headers), do: headers

  defp with_reserved_headers(reserved, headers) do
    names = MapSet.new(reserved, &elem(&1, 0))
    reserved ++ Enum.reject(headers, fn {name, _value} -> HeaderUtils.lower_in?(name, names) end)
  end

  # A reverse request that dials its site's fixed upstream dials the origin
  # the site was configured with, so it gets the guard's reverse check
  # (`SsrfProtection.resolve_reverse_upstream/3`; key-isolated in the H1
  # pool / H2 holder). Malformed reverse upstreams never reach a dial —
  # handle_connection/2 fails closed first.
  #
  # The trust belongs to that TARGET, not to the connection. A `rewrite_host`
  # or `rewrite_url` rule wins over the fixed upstream
  # (`apply_reverse_baseline/2`), and where it sends the request is not the
  # site's configuration: that dial goes through the guard like any forward
  # one, and into the pool under an untrusted key. An answer-only site
  # (`fixed_upstream: nil`) has no configured origin to trust, so its moved
  # targets are never trusted either.
  defp reverse_trusted?(state, parsed) do
    case Map.get(state, :reverse) do
      %{fixed_upstream: %{host: host, port: port}} ->
        reverse_upstream_valid?(state) and parsed.host == host and parsed.port == port

      _ ->
        false
    end
  end

  # `state.reverse` is built by the ingress from the site's fixed_upstream.
  # Forward path (`reverse == nil`) is always valid. A reverse map is valid only
  # with a well-formed `%{scheme:, host:, port:}`; anything else fails closed.
  defp reverse_upstream_valid?(%{reverse: nil}), do: true

  # An answer-only site has no upstream. That is a valid reverse context, not
  # a malformed one: a request nothing answered gets the 404 of
  # `serve_no_upstream/2`, and a pipeline-moved target is dialed untrusted.
  defp reverse_upstream_valid?(%{reverse: %{fixed_upstream: nil}}), do: true

  defp reverse_upstream_valid?(%{reverse: %{fixed_upstream: %{host: h, port: p, scheme: s}}})
       when is_binary(h) and is_integer(p) and s in [:http, :https],
       do: true

  defp reverse_upstream_valid?(%{reverse: _}), do: false
  defp reverse_upstream_valid?(_), do: true

  defp refuse_invalid_reverse_upstream(state) do
    Logger.error(
      "[H1PoolForwarder] reverse fixed_upstream malformed " <>
        "(tenant=#{inspect(state.tenant_id)} reverse=#{inspect(Map.get(state, :reverse))}) " <>
        "— refusing connection (fail closed), NOT falling back to client Host"
    )

    case send_error(state, 502, "Reverse-proxy upstream misconfigured\n") do
      {:error, reason} ->
        Logger.error(
          "[H1PoolForwarder] failed to send 502 (invalid reverse upstream): #{inspect(reason)}"
        )

      _ ->
        :ok
    end

    {:ok, :close, state}
  end

  ## ── telemetry ─────────────────────────────────────────────────────────

  defp emit_request_start(state, parsed) do
    :telemetry.execute(
      [:alternera, :streaming, :h1_pool, :request, :start],
      %{system_time: System.system_time()},
      base_meta(state, parsed)
    )
  end

  defp emit_request_stop(state, parsed, started_us, status, result) do
    :telemetry.execute(
      [:alternera, :streaming, :h1_pool, :request, :stop],
      %{duration_us: System.monotonic_time(:microsecond) - started_us},
      base_meta(state, parsed)
      |> Map.put(:status, status)
      |> Map.put(:result, classify_result(result))
    )
  end

  defp emit_drain_failed(state, parsed) do
    :telemetry.execute(
      [:alternera, :streaming, :h1_pool, :drain_failed],
      %{system_time: System.system_time()},
      base_meta(state, parsed)
    )
  end

  defp base_meta(state, parsed) do
    %{
      tenant_id: state.tenant_id,
      host: parsed.host,
      port: parsed.port,
      scheme: state.upstream_scheme,
      method: parsed.method
    }
  end

  defp classify_result(:ok), do: :ok
  defp classify_result({:error, reason}), do: {:error, reason}
  defp classify_result(_), do: :ok

  defp client_key_exchange(_socket, %{} = forward_call),
    do: Map.get(forward_call, :client_key_exchange)

  defp client_key_exchange(socket, _not_a_call), do: KeyExchange.condition_value(socket)
end

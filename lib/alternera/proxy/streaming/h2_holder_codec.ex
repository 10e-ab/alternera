defmodule Alternera.Proxy.Streaming.H2HolderCodec do
  @moduledoc """
  The inbound HTTP/2 codec. One instance per inbound H2 connection. Owns the
  inbound side (inbound socket, inbound HPACK pair, inbound flow control,
  inbound stream map) and uses `H2ConnectionHolder` to multiplex outbound
  streams onto a shared upstream connection. The sole streaming H2 path after
  the legacy `Streaming.H2Codec` was deleted in feature 024 (T076).

  ## Scope (current)

    * Full interception: pipelines, mocks, and spies all run on this path
      (Phase G / T101–T103) — there is no separate legacy fallback for them.
    * Cross-protocol bridging: H2→H1 exchanges dispatch through
      `Bridge.H2ToH1Translator`; same-protocol H2→H2 forwards through the
      holder directly. The `BridgePolicy` gate is evaluated at connect time.
    * StreamBudget is integrated (claim/release per stream + teardown sweep;
      RST_STREAM(REFUSED_STREAM) on exhaustion).
    * CONTINUATION frames: a bad/oversized CONTINUATION sequence is rejected
      with GOAWAY rather than silently mis-parsed.
    * Idle timeout 30s.

  See `specs/023-streaming-proxy/contracts/h2-connection-holder.md` and
  `specs/024-streaming-bridging/`.
  """

  require Logger

  alias Alternera.BodyStorage
  alias Alternera.HeaderUtils
  alias Alternera.LogSafe
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.Interceptors.TestHook
  alias Alternera.SSL.ClientIdentityStore
  alias Alternera.SSL.KeyExchange

  alias Alternera.Proxy.Streaming.{
    BodyRewrite,
    ExchangeHeads,
    H1Grammar,
    H2ConnectionHolder,
    H2ControlFrameAllowance,
    H2FlowControl,
    H2FrameRouter,
    H2HostOverride,
    H2HpackCodecPair,
    InspectionBuffer,
    LocalAnswer,
    MockResponseSteps,
    Recording,
    ResponsePipelineTransforms,
    SiteDial,
    SpyInjection,
    Termination
  }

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
  alias Alternera.Proxy.ExchangeMetadata
  alias Alternera.Proxy.ForwardCall
  alias Alternera.Proxy.ForwardedTarget
  alias Alternera.Proxy.ProxyHelpers
  alias Alternera.Proxy.RecordedClient
  alias Alternera.Proxy.ReverseSignIn
  alias Alternera.Proxy.Streaming.BodyRewrite.Unheld
  alias Alternera.Proxy.Streaming.Bridge.{H2ToH1Translator, HeaderTranslator}
  alias Alternera.Proxy.Streaming.HeaderFold

  alias Alternera.Plugin.Body
  alias Alternera.Proxy.ExchangeBuffer
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.Hops
  alias Alternera.Proxy.OriginalRequest
  alias Alternera.Proxy.OriginalResponse
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.RequestEnvironment
  alias Alternera.Proxy.ReverseHeaders
  alias Alternera.Proxy.Simulated
  alias Alternera.Proxy.SiteCache
  alias Alternera.Proxy.StreamBudget
  alias Alternera.Proxy.Streaming.BodyRateFloor
  alias Alternera.Proxy.Streaming.PhaseTask
  alias Alternera.Proxy.TraceContext
  alias Alternera.Proxy.UpstreamFailure
  alias Alternera.Settings.Defaults
  alias Alternera.SettingsCache
  alias Alternera.UpstreamUrl

  @h2_refused_stream 0x7
  # NO_ERROR on RST_STREAM: "stop sending the rest of the request, the early
  # response above is complete and final" (RFC 7540 §8.1).
  @h2_no_error 0x0

  # The body of the proxy's own 404 on an answer-only reverse site
  # (`refuse_no_upstream/4`), the same as the HTTP/1.1 door's.
  @no_upstream_body "Not Found"
  @unauthenticated_body "Unauthorized"
  # The body of the 429 to an address blocked for failed sign-ins
  # (`refuse_sign_in_blocked/6`), the same as the HTTP/1.1 door's.
  @sign_in_blocked_body "Too Many Requests"

  # The body of a reverse site's 403 to a client outside its allowed
  # networks, as the HTTP/1.1 door's.
  @source_not_allowed_body "Forbidden"
  @ambiguous_path_body "Bad Request: a path an upstream may read as another path\n"
  @outside_run_body "This login is good for its simulation run's own requests only."
  @loop_detected_body "Loop Detected"

  # Retry-After for the synthesized 503 on bridge `:pool_full` — pool pressure
  # clears on the StreamBudget tick / pool drain cadence (seconds).
  @bridge_retry_after_seconds 2

  # The most streams of one connection whose request-phase decision may be
  # pending in a task at once (`start_decision/5`); past it a stream is
  # decided inline, as every stream was before 2026-11-02.
  @max_pending_decisions 32

  # Response-side phases a connection runs in tasks it does not wait for at
  # once (`start_phase/6`); past it a phase runs in a task the loop waits
  # for, as before.
  @max_pending_phases 32

  # The longest a mock's execution may run in its task (`await_mock/5`),
  # past its own stored delay, which has no ceiling: the longest queue
  # (`queue_timeout_ms`) and response script, and the longest `delay` a script
  # may set, with a margin. They bound it themselves; this is the stream's
  # guarantee against a task that hangs or dies.
  @mock_execution_bound_ms 135_000

  # The 503 a tenant whose `database_outage_policy` is `:refuse` answers
  # while the recording database is away (`dispatch_valid_stream/5`).
  @outage_refusal_body "Service unavailable - the proxy's recording database is unreachable and " <>
                         "this tenant refuses traffic until it returns, retry shortly"

  @rfc_default_window 65_535
  # Queues a connection WINDOW_UPDATE may pass over (each waiting on its own
  # stream window) per frame it is charged to the control-frame allowance
  # (`charge_futile_window_update/2`).
  @futile_window_walk 256
  # RFC 9113 §6.9.1: the largest a flow-control window may be.
  @max_flow_window 2_147_483_647
  @h2_protocol_error 0x1
  @h2_internal_error 0x2
  @h2_cancel 0x8
  @h2_flow_control_error 0x3
  # RFC 9113 §4.3: "A decoding error in a header block MUST be treated as a
  # connection error of type COMPRESSION_ERROR." We used to GOAWAY(PROTOCOL_ERROR)
  # for HPACK failures — and, for the subset HPAX raises on rather than returning,
  # closed with no GOAWAY at all (see `H2HpackCodecPair.decode/2`). The code
  # comes from `H2HpackCodecPair.error_code/1`, which answers a header list
  # over the limit with ENHANCE_YOUR_CALM instead.
  # RFC 9113 §6.3: a PRIORITY frame whose length is not 5 octets is a STREAM
  # error of this type — the one frame-size rule that is not connection-level.
  @h2_frame_size_error 0x6
  # RFC 9113 §5.1: the answer to a frame on a half-closed (remote) or closed
  # stream — a STREAM error, so the connection and its other streams survive.
  @h2_stream_closed 0x5

  # How many recently-closed stream identifiers we remember. The set exists to
  # tell "closed" from "never opened", and to honour the §5.1 exception that
  # frames already in flight when WE sent RST_STREAM MUST be ignored. It is
  # bounded because it is peer-driven: a client opening and closing streams
  # forever would otherwise grow it without limit. Falling off the end is safe
  # — an evicted sid is treated as the ignore case, which is what the codec did
  # for every closed stream before this.
  @max_closed_sids 256
  @idle_timeout_ms 30_000

  # How many streams a client may reset while the codec is still working on
  # them: a burst, refilled at a steady rate, per connection. A stream that is
  # opened and reset at once costs a rule evaluation, a StreamBudget claim, an
  # upstream request and a recorded row, and it never raises concurrency, so
  # nothing else here reacts to a client doing that as fast as it can write
  # (CVE-2023-44487). Past the allowance the connection ends with
  # GOAWAY(ENHANCE_YOUR_CALM). The numbers are the ones nghttp2 ships with:
  # the burst covers a client cancelling everything it has in flight several
  # times over, the rate one that cancels as a habit.
  @reset_burst 1_000
  @reset_refill_per_second 33
  @h2_enhance_your_calm 0xB
  # RFC 7540 §7 / §11.4 registry: HTTP_1_1_REQUIRED = 0xD (13 decimal).
  # RST_STREAM with this code signals the client to retry on HTTP/1.1.
  # Per RFC 7540 §9.1.1 compliant H2 clients (curl 7.66+) will retry;
  # most modern H2 libraries do NOT auto-retry — use with known-good clients only.
  @h2_http1_1_required 0xD

  # RFC 7540 §6.5.2: SETTINGS_MAX_FRAME_SIZE valid range is
  # [16384, 16_777_215]. We start at the floor and adopt the peer's
  # advertised value (if any) on SETTINGS receipt. A larger frame cap
  # means fewer DATA frame headers on large bridge responses; Chrome
  # typically advertises 2^24-1.
  @rfc_min_max_frame_size 16_384
  @rfc_max_max_frame_size 16_777_215

  # Hard cap on per-stream pending bytes when the inbound peer's
  # flow-control window is exhausted. The bridge translator's H1
  # read loop has no flow-control of its own; if the inbound peer
  # stops sending WINDOW_UPDATEs (slow client, congested network),
  # we queue bytes here. Exceeding the cap aborts the stream with
  # RST_STREAM(CANCEL) rather than buffering unbounded memory.
  # The read loop is held back twice before that: paused at
  # `@bridge_pause_high_water` of queued bytes, and by the credit of
  # `ack_response_data/3` for what waits in this process's mailbox.
  @max_pending_send_per_stream 16 * 1024 * 1024

  # The same queues, summed over the connection. A stream's StreamBudget claim
  # is released as soon as its response's END_STREAM has been produced, while
  # its bytes may still be queued here, so a client that keeps its windows
  # closed and keeps opening streams is not held back by the budget: without
  # this cap the queues of one connection grow with every stream. The stream
  # whose bytes would cross it is reset like one that crosses its own cap.
  # Four stream caps: a bridge stream pauses its upstream at
  # `@bridge_pause_high_water`, and an upstream HTTP/2 connection is credited
  # only as these queues drain, so a client that merely reads slowly stays far
  # below it.
  @max_pending_send_per_connection 4 * @max_pending_send_per_stream

  # A held body larger than what may wait in a send queue goes to the peer
  # this many bytes at a time, as its window opens (`pump_source/2`,
  # `pump_upload/2`).
  @source_chunk 65_536

  # W2 H2->H1 response-side backpressure watermarks. When a bridge stream's
  # window-queued response bytes (`pending_send_bytes`) cross the HIGH mark, the
  # codec tells the translator to pause reading the upstream H1 socket; when the
  # queue drains below the LOW mark it tells it to resume. Both are well below
  # `@max_pending_send_per_stream` so a slow inbound client is THROTTLED (paused)
  # rather than having its stream aborted at the 16 MiB cap. The gap between the
  # marks absorbs the few chunks in flight before the translator sees the pause.
  @bridge_pause_high_water 1 * 1024 * 1024
  @bridge_pause_low_water 256 * 1024

  # Bound on a single blocking write to the client. A client that leaves its H2
  # windows open but stops reading its TCP socket makes `:gen_tcp.send` /
  # `:ssl.send` block, and the listeners set no `send_timeout`, so the codec
  # would sit there for ever: it traps exits, so the ConnectionTracker's stale
  # sweep (`Process.exit(pid, :timeout)`) only queues a message it never reads,
  # and the connection's StreamBudget claims and upstream stream slots stay
  # pinned. `send_timeout_close: true` closes the socket on timeout, the loop
  # then receives `:tcp_closed` / `:ssl_closed` and takes the normal close
  # path. Same value as `H2Connector`'s bound on the upstream leg.
  #
  # The compiled-in value is only the fallback: the live default comes from
  # `inbound_send_timeout_ms`, the one knob every inbound door reads, so an
  # operator who shortens it shortens it for H1 and CONNECT too. The `opts`
  # override still wins, which is how the tests pin a tiny value.
  @inbound_send_timeout 30_000

  # What a window-queued response has to send within that timeout to count as
  # moving: one frame at the default SETTINGS_MAX_FRAME_SIZE (see "stalled
  # response queues").
  @min_send_progress_bytes 16_384

  # What is kept for one write to the client (`send_inbound/2`).
  # `@max_cork_events` is how many upstream events may be handled while a
  # frame waits, the one that sent it included: most of them send nothing when
  # the client's window is shut.
  @max_cork_frames 64
  @max_cork_events 64
  @max_cork_bytes H2FlowControl.max_write_bytes()

  @doc """
  Run the codec for one inbound H2 connection. Blocks until the
  connection closes (inbound socket close, GOAWAY drain, or
  fatal protocol error).

  Required opts:

    * `:tenant_id` — opaque tenant id (also keys the holder registry)
    * `:client_ip` — used for telemetry
    * `:upstream_scheme` — `:http` | `:https`. Determines whether to
      open plaintext or TLS upstream connections.

  Optional:

    * `:idle_timeout_ms` — defaults to 30_000.
    * `:inbound_send_timeout_ms` — the bound on a blocked write to the
      client, and on a response queue that the client's flow-control window
      keeps from draining (see `check_send_stall/2`). Defaults to the
      `inbound_send_timeout_ms` setting.
    * `:max_pending_send_per_connection` — see `pending_send_caps/0`; tests
      pass a small value.
    * `:reset_burst`, `:reset_refill_per_second` — the allowance for client
      resets of open streams (see `reset_allowance/0`); tests pass small
      values.
    * `:control_frame_burst`, `:control_frame_refill_per_second` — the
      allowance for frames that make us write or carry no progress (see
      `H2ControlFrameAllowance`); tests pass small values.
    * `:prefix_bytes` — bytes already consumed from the inbound socket
      before this codec was invoked (e.g. the dispatcher already read
      the H2 preface and possibly some frames after it). Replayed
      through the parser before activating the socket.
    * `:prefix_control_answered` — the caller was the H2 endpoint while it
      read `:prefix_bytes` and already answered every control frame in them
      on the wire: PING+ACK (RFC 7540 §6.7) and SETTINGS+ACK (RFC 9113
      §6.5.3, which a client completing the handshake before opening a
      stream waits for — F13). The replay still APPLIES those frames, in
      order, but answers none of them a second time. Defaults to `false`,
      which is right for any caller that only read the preface.
    * `:reverse` — reverse-proxy ingress context (feature 026), nil on
      the forward path: `%{site_id: uuid, fixed_upstream: %{scheme:
      :http | :https, host: binary, port: 1..65535} | nil, host_header_policy:
      :preserve | :rewrite, forward_headers: boolean, client_ip: binary}`.
      When present, a stream's upstream target is `fixed_upstream`
      (the request's `:authority`/`:scheme` pseudo-headers route and are
      validated against the pinned site, but do not pick the upstream)
      unless a pipeline step rewrote `:authority` to another host or port,
      in which case the step's target is dialed under the client-SSRF
      guard. Forwarded headers / Host policy are applied toward the
      upstream, a stream whose `:authority` resolves to a DIFFERENT site
      than the connection's pinned `site_id` is refused per-stream (421), and
      recorded exchanges carry `direction: :reverse` + `reverse_site_id`.
      `fixed_upstream` is nil for an answer-only site: a stream that no
      pipeline answered or moved is answered 404 on the stream, never
      dialed (`refuse_no_upstream/4`).
  """
  @spec handle_connection(
          inbound_socket :: :gen_tcp.socket() | :ssl.sslsocket(),
          opts :: keyword()
        ) :: {:ok, summary :: map()} | {:error, term()}
  def handle_connection(inbound_socket, opts) do
    state = init_state(inbound_socket, opts)
    prefix_bytes = Keyword.get(opts, :prefix_bytes, <<>>)

    bound_inbound_sends(
      state.inbound_socket,
      state.inbound_transport,
      Keyword.get(
        opts,
        :inbound_send_timeout_ms,
        ProxyHelpers.get_inbound_timeout(:send_timeout_ms, @inbound_send_timeout)
      )
    )

    # Join the per-tenant budget registry so the StreamBudget governor can push
    # us `{:stream_budget_update, per_connection}` and we re-advertise
    # MAX_CONCURRENT_STREAMS. Auto-unregisters when this process exits.
    register_for_budget_updates(state.tenant_id, state.advertised_max_streams)

    # Trap exits so a `Process.exit(translator, :kill)` on inbound
    # RST_STREAM (or any other linked-process crash) lands as an `{:EXIT, _,
    # _}` message we can absorb instead of crashing the codec. Without
    # this the codec dies on RST_STREAM cancellation — taking the whole
    # inbound H2 connection down with it.
    Process.flag(:trap_exit, true)

    try do
      # Callers that needed to interact with the inbound socket BEFORE
      # entering us (e.g. `Http2Handler.attempt_streaming_forward` ACK'ing
      # PINGs during HEADERS-peek) must have sent SETTINGS first per
      # RFC 7540 §3.5. They pass `initial_settings_sent: true` so we
      # don't duplicate the SETTINGS frame on the wire.
      state =
        if Keyword.get(opts, :initial_settings_sent, false) do
          state
        else
          send_initial_server_settings(state)
        end

      # Replay any prefix bytes the caller already consumed (typically
      # the H2 preface + any frames the dispatcher peeked at to decide
      # routing). A dispatcher that peeked WAS the H2 endpoint until it
      # handed over, so it already answered the control frames in those
      # bytes; replaying applies them but must not answer them twice.
      state =
        if byte_size(prefix_bytes) > 0 do
          answered? = Keyword.get(opts, :prefix_control_answered, false)

          %{state | replaying_prefix?: answered?}
          |> feed_inbound(prefix_bytes)
          |> Map.put(:replaying_prefix?, false)
        else
          state
        end

      case set_active(state.inbound_socket, state.inbound_transport, :once) do
        :ok ->
          case loop(state) do
            {:exit, live_state, reason} ->
              # `loop/1` surfaced an unexpected linked-process exit and handed
              # back the live state (see the `{:EXIT, _, _}` arm). Run the same
              # cleanup the `catch` path would, but against the real stream map
              # so budget slots and recordings aren't leaked, then report.
              Logger.error(
                "[H2HolderCodec] terminating on unexpected linked-process exit: #{inspect(reason)}"
              )

              cleanup_streams(live_state, {:exit, reason})
              record_connection_close(live_state, {:exit, reason})
              {:error, reason}

            final ->
              record_connection_close(final, nil)
              {:ok, summary(final)}
          end

        err ->
          # The socket was already closed (client sent preface + request then
          # disconnected). Replaying `prefix_bytes` above may have opened
          # upstream streams / claimed StreamBudget / started translators (e.g.
          # h2c stream 1), so clean up against THIS state — not the empty
          # pre-try binding the `catch` clause would see if `:ok =` raised a
          # MatchError here.
          Logger.warning("[H2HolderCodec] inbound activate failed: #{inspect(err)}")
          cleanup_streams(state, {:activate_failed, err})
          record_connection_close(state, :activate_failed)
          {:error, {:activate_failed, err}}
      end
    catch
      kind, reason ->
        Logger.error(
          "[H2HolderCodec] terminating: " <>
            Exception.format(kind, reason, __STACKTRACE__)
        )

        cleanup_streams(state, {kind, reason})
        record_connection_close(state, {kind, reason})
        {:error, {kind, reason}}
    end
  end

  ## ── test hooks ─────────────────────────────────────────────────────────
  # Thin `@doc false` shims so unit tests can build a codec state and drive the
  # request-frame / holder-event handlers directly, without a live upstream —
  # used by the same-protocol request-upload backpressure test. They only
  # delegate to the private hot-path functions; no production caller uses them.

  @doc false
  def test_init_state(inbound_socket, opts), do: init_state(inbound_socket, opts)

  @doc false
  def test_handle_inbound_frame(state, frame), do: handle_inbound_frame(frame, state)

  @doc false
  def test_handle_holder_stream_event(state, ref, event),
    do: handle_holder_stream_event(state, ref, event)

  @doc false
  def test_handle_holder_streams(state, events),
    do: state |> cork() |> handle_holder_streams(events) |> uncork()

  @doc false
  # One turn of the main loop on the caller's own mailbox: the state it goes
  # on with, or ends with.
  def test_step(state) do
    case step(state) do
      {:cont, state} -> state
      {:halt, {:exit, state, _reason}} -> state
    end
  end

  @doc false
  def test_start_phase(state, sid, phase, continue),
    do: start_phase(state, sid, nil, "a test phase", phase, continue)

  @doc false
  def test_merge_data_frames(frames), do: merge_data_frames(frames, true)

  @doc false
  def test_check_send_stall(state, sid), do: check_send_stall(state, sid)

  @doc false
  def test_resolve_forward_target(state, decoded), do: resolve_forward_target(state, decoded)

  @doc false
  def test_reverse_authority_admission(state, decoded, match \\ &SiteCache.match/1),
    do: reverse_authority_admission(state, decoded, match)

  @doc false
  def test_apply_stream_budget_update(state, per_connection),
    do: apply_stream_budget_update(state, per_connection)

  ## ── state ──────────────────────────────────────────────────────────────

  defp init_state(inbound_socket, opts) do
    tenant_id = Keyword.get(opts, :tenant_id)
    # `inbound_max_streams` is the tenant's configured MAX_CONCURRENT_STREAMS
    # CEILING — the most we'll ever advertise (growth cap). We START BELOW it, at
    # the conservative initial (clamped to the ceiling), and the StreamBudget
    # governor grows us toward `min(ceiling, budget ÷ connections)` as it sees
    # budget headroom / shrinks us under pressure. Starting low prevents a
    # many-connection stream burst from overrunning the per-tenant budget.
    inbound_max_streams = resolve_inbound_max_concurrent_streams(tenant_id)
    initial_max_streams = initial_max_concurrent_streams(tenant_id)

    %{
      inbound_socket: inbound_socket,
      inbound_transport: socket_transport(inbound_socket),
      # The client connection's key exchange, for a `key_exchange`
      # condition: asked once, the same for every stream on the connection.
      client_key_exchange: KeyExchange.condition_value(inbound_socket),
      tenant_id: tenant_id,
      # Configured ceiling (constant growth cap) and the value currently
      # advertised to the client (starts at `initial_max_streams`, moved by the
      # StreamBudget governor between the initial floor and the ceiling).
      inbound_max_streams: inbound_max_streams,
      advertised_max_streams: initial_max_streams,
      client_ip: Keyword.get(opts, :client_ip),
      # Threaded so build_pipeline_request can carry it to TestMatcher for
      # per-client mock_version/spy_version pinning (parity with H1).
      auth_info: Keyword.get(opts, :auth_info),
      upstream_scheme: normalize_scheme(Keyword.get(opts, :upstream_scheme, :https)),
      # `:h2_alpn` (TLS) | `:h2c` (cleartext prior-knowledge) | nil. Used
      # solely to populate the recorded exchange's
      # `private.alpn_protocol`.
      entry_point: Keyword.get(opts, :entry_point),
      # Inbound connection id from the dispatcher (HTTP/1.1 CONNECT
      # tunnel record id, or the inbound TCP-level id for h2c). Threaded
      # into recorded exchanges so the UI can group streams by inbound
      # connection.
      inbound_connection_id: Keyword.get(opts, :inbound_connection_id),
      idle_timeout_ms:
        Keyword.get(opts, :idle_timeout_ms) ||
          resolve_idle_timeout_ms(Keyword.get(opts, :tenant_id)),
      # How long a window-queued response may go without sending a byte before
      # its stream is reset, and what the queues may hold together.
      send_stall_ms:
        Keyword.get(
          opts,
          :inbound_send_timeout_ms,
          ProxyHelpers.get_inbound_timeout(:send_timeout_ms, @inbound_send_timeout)
        ),
      max_pending_send_per_connection:
        Keyword.get(opts, :max_pending_send_per_connection, @max_pending_send_per_connection),
      # The per-stream queue cap: the `:h2_max_pending_send_per_stream` app
      # setting (shared with `H2ConnectionHolder`, so tests can lower both),
      # else 16 MiB. A held body is paced well under it (`pump_source/2`).
      max_pending_send_per_stream:
        Keyword.get(opts, :max_pending_send_per_stream) || max_pending_send_per_stream(),
      # Held bodies sent to the client a chunk at a time as its window
      # opens (`send_body_source/4`), by stream id.
      send_sources: %{},
      # Client-reset allowance, a token bucket counted in thousandths of a
      # reset so the refill needs no floats (see `spend_reset_allowance/1`).
      reset_burst_milli: 1_000 * Keyword.get(opts, :reset_burst, @reset_burst),
      reset_refill_per_second:
        Keyword.get(opts, :reset_refill_per_second, @reset_refill_per_second),
      reset_tokens_milli: 1_000 * Keyword.get(opts, :reset_burst, @reset_burst),
      reset_tokens_at: System.monotonic_time(:millisecond),
      # Resets WE sent on a tracked stream for a fault of the client's, not
      # yet charged to that allowance (see `send_inbound_rst/3`).
      resets_owed: 0,
      # PING, SETTINGS, empty DATA, PRIORITY, … from the client (see
      # `charge_control_frames/2`).
      control_frames: H2ControlFrameAllowance.new(opts),
      # Per-stream request-body floor for the streams this codec reads itself
      # (see `arm_body_floor/4`): idle bound = the tenant's read timeout, as
      # the bridge translator uses; rate floor = the tenant's setting.
      # Explicit opts (tests) win.
      body_floor_idle_ms:
        Keyword.get(opts, :body_floor_idle_ms) || tenant_read_timeout_ms(tenant_id) ||
          @idle_timeout_ms,
      body_min_rate:
        Keyword.get(opts, :body_min_rate_bytes_per_sec) || tenant_body_min_rate(tenant_id),
      # The target of a stream on this connection that names none of its
      # own: no absolute-URI `:path`, no `host` that differs, and an
      # `:authority` that is only the address the client dialed. It
      # replaces that stream's `:authority` before the rules run
      # (`resolve_forward_target/2`), so the rules, the recording, the dial
      # and the upstream all see it. Set by Http2Handler when the first
      # stream's `:authority` is the address the client dialed (the proxy
      # itself, or a relay in front of it); the value is that stream's
      # `host` field, and `dialed_authority` is that stream's `:authority`.
      upstream_authority_override: Keyword.get(opts, :upstream_authority_override),
      dialed_authority: Keyword.get(opts, :dialed_authority),
      # Reverse-proxy ingress context (feature 026); nil on the forward
      # path (behavior unchanged). See the `:reverse` opt doc on
      # `handle_connection/2`. Drives fixed-upstream target resolution,
      # per-stream `:authority`-vs-pinned-site refusal, forwarded-header
      # injection / Host policy, and `direction: :reverse` recording.
      reverse: Keyword.get(opts, :reverse),
      # Bridge policy opts threaded through from settings (T026):
      # `:allowed_outbound_protocols_set`, `:protocol_bridging`,
      # `:allowed_protocol_bridges`. Used per bridge dispatch.
      bridge_opts: Keyword.get(opts, :bridge_opts, []),
      router: H2FrameRouter.new(),
      hpack: H2HpackCodecPair.new(4096, 4096),
      flow: initial_flow(),
      # Peer-advertised SETTINGS_MAX_FRAME_SIZE. Initialized at the
      # RFC 7540 §6.5.2 floor (16 KiB) and replaced by the peer's
      # value on receipt of its SETTINGS frame. Used to size DATA
      # frames in `send_data_with_flow_control/4`.
      peer_max_frame_size: @rfc_min_max_frame_size,
      # %{inbound_stream_id => %{handle: stream_handle, ref: reference,
      #                          claimed?: boolean, rec: Recording.Accumulator.t}}
      streams: %{},
      # Highest inbound (client-initiated) stream id we have opened. Used to
      # tell a genuinely-new HEADERS (sid > highest) from HEADERS on a stream
      # we already opened-and-closed (sid <= highest, not in `streams`) — the
      # latter is RFC 9113 §5.1 STREAM_CLOSED and must NOT be dispatched as a
      # new request (which would open a phantom upstream stream / burn a
      # StreamBudget claim).
      highest_inbound_sid: 0,
      # sid => how the stream ended, which RFC 9113 §5.1 answers differently:
      #   :we_reset   — WE sent RST_STREAM. Frames the peer already had in
      #                 flight MUST be ignored.
      #   :peer_reset — the CLIENT sent RST_STREAM. Later frames are a STREAM
      #                 error of type STREAM_CLOSED.
      #   :completed  — the stream ended with the client's END_STREAM. §5.1 is
      #                 explicit that a frame after that is a CONNECTION error
      #                 of type STREAM_CLOSED, not a stream one (h2spec
      #                 `5.1/12` accepts nothing weaker).
      # `closed_sids_fifo` gives the bounded set its eviction order.
      closed_sids: %{},
      closed_sids_fifo: :queue.new(),
      # The highest sid ever EVICTED from the bounded set above. A sid at or
      # below it was opened once and has since fallen out of the record, which
      # is a different thing from "never opened" — see
      # `handle_headers_on_idle_stream/3`.
      evicted_sid_watermark: 0,
      # sids whose REQUEST half the client has finished (END_STREAM seen on
      # HEADERS or DATA) while the stream is still open for the response —
      # RFC 9113's half-closed (remote). Kept beside `state.streams` rather
      # than on the entries, which are built in four different places and only
      # one of which carried an `inbound_done?` key.
      inbound_done_sids: MapSet.new(),
      # %{sid => {declared, received}}: request DATA counted against the
      # client's `content-length` on streams the codec does not bridge (see
      # `count_request_length/4`). Beside `state.streams` for the same reason
      # as `inbound_done_sids`.
      request_lengths: %{},
      # W8.10: set when the client sends GOAWAY. In-flight streams drain to
      # completion (the connection closes once `streams` empties); HEADERS
      # for NEW streams are refused with RST(REFUSED_STREAM).
      inbound_goaway?: false,
      # W8.6: %{holder_pid => monitor_ref}. Holders are supervisor children
      # (not linked to the codec), and a brutally-killed holder never sends
      # its orderly `{:closed, _}` event — without a monitor, its streams'
      # consumers wait until the inbound timeout. `:DOWN` routes through the
      # same scoped-abort as `{:closed, _}` (W4.3).
      holder_monitors: %{},
      # %{monitor_ref => sid}: the decision tasks pending
      # (`start_decision/5`). A task a step's timeout killed
      # (`Pipelines.StepWatchdog`), or that died for any other reason, is
      # noticed by its `:DOWN` (`decision_down/4`), not at the bound.
      decision_monitors: %{},
      # %{token => sid} and %{monitor_ref => sid}: the response-side phase
      # tasks pending (`start_phase/6`), found by the token their answer
      # carries and by their `:DOWN`.
      phase_tasks: %{},
      phase_monitors: %{},
      # %{ref => inbound_stream_id} — reverse lookup for holder events
      stream_by_ref: %{},
      # %{sid => :queue.queue({bytes, end_stream?})} — DATA bytes queued when
      # the peer's flow-control window is exhausted. Drained from the front on
      # WINDOW_UPDATE. A `:queue` (not a list) gives O(1) enqueue/dequeue;
      # `pending_send_bytes` tracks each queue's total so the per-stream cap
      # check is O(1) instead of re-summing the queue on every enqueue (the
      # old list + `++` + scan was O(n²) under sustained backpressure).
      pending_send: %{},
      # %{sid => non_neg_integer} — running byte total of `pending_send[sid]`.
      pending_send_bytes: %{},
      # The sum of `pending_send_bytes`, kept in step with it, so the
      # connection cap's check is not a walk over every queue.
      pending_send_total: 0,
      # %{sid => {monotonic ms, bytes}} — when `pending_send[sid]` last made
      # progress (or became non-empty), and what it has sent since. An entry
      # means a `{:send_stall_check, sid}` timer is armed for the stream; see
      # `check_send_stall/2`.
      pending_send_progress: %{},
      # MapSet of bridge sids we've told the translator to pause (response-side
      # backpressure, W2). Guarantees strictly-alternating pause/resume signals
      # so the translator never sees a stale resume.
      bridge_flow_paused: MapSet.new(),
      # %{sid => decoded_headers} — an end-of-stream HEADERS block (trailers,
      # or a final HEADERS on a stream whose earlier response DATA is still
      # window-queued in `pending_send`) deferred until the queue drains.
      # HEADERS aren't flow-controlled, but wire ORDER matters: emitting the
      # END_STREAM HEADERS past queued DATA would truncate the response (and
      # `release_stream` would drop the queue). Stored DECODED — HPACK
      # encoding is stateful and must happen in wire-emission order.
      pending_trailers: %{},
      # %{sid => %{metadata: map(), spy_info: map() | nil,
      # record_id: String.t(), ...}}. Populated in `dispatch_new_stream`
      # after `run_pipeline_engine` so all entry-creation sites (mock /
      # deferred / holder / bridge) can stamp it on their stream entry and
      # record under the stream's `record_id`. Dropped in `release_stream`.
      pending_meta: %{},
      bytes_in: 0,
      bytes_out: 0,
      streams_total: 0,
      # MapSet of bridge-translator PIDs we've deliberately killed (via
      # `kill_bridge_translator/1` on inbound RST_STREAM). The stream
      # entry is dropped synchronously by `release_stream/2` at kill
      # time, so by the time the `{:EXIT, pid, _}` message arrives the
      # `state.streams` lookup is gone — we use this set to recognize
      # the EXIT as expected. Removed when the EXIT is drained.
      dying_translators: MapSet.new(),
      # Streams refused with RST_STREAM(REFUSED_STREAM), by reason string
      # ("budget", "no_capacity", "goaway", "client_goaway", ...). Refused
      # streams never become http_exchanges rows, so without these counters
      # H2 shedding is invisible to operators (the H1 analog is a recorded
      # 503). Flushed to the inbound_connections row: debounced mid-life
      # (long-lived connections) and finally via `summary/1` at close.
      streams_refused: 0,
      streams_refused_reasons: %{},
      refusals_flushed_at: System.monotonic_time(:millisecond),
      close_reason: nil,
      open?: true,
      start_mono: System.monotonic_time(:microsecond),
      # Connection diagnostics, recorded on the inbound_connections row at
      # close: when the first request (HEADERS) arrived — nil means the
      # connection never carried one (browser preconnect) — when request
      # activity last happened, the client's advertised SETTINGS, and who
      # initiated the close / which GOAWAY code was involved.
      first_stream_mono: nil,
      last_activity_mono: nil,
      client_settings: %{},
      close_initiator: nil,
      goaway_error_code: nil,
      # Frames kept for one write while upstream events are handled
      # (`send_inbound/2`), how many and their bytes, and the acks that follow
      # that write; nil outside of that.
      cork: nil,
      cork_frames: 0,
      cork_bytes: 0,
      cork_events: 0,
      cork_acks: %{},
      # Writes to the client so far. A counter and not a field, because
      # `step/2` asks after a crash, when what the handler returned is gone.
      inbound_writes: :counters.new(1, []),
      # The `:h2_read_batching` app setting, as it stood when the connection
      # started: `merge_data_frames/2` and the holder's `:batch_events`.
      read_batching?: Application.get_env(:alternera, :h2_read_batching, true),
      # True only while the prefix bytes are being re-parsed AND the caller
      # already answered their control frames (see `:prefix_control_answered`).
      # Set around the one `feed_inbound` call in `handle_connection/2`.
      replaying_prefix?: false
    }
  end

  # Inbound H2 server initial SETTINGS. Raises the per-stream
  # initial_window_size from the RFC default (65,535) to 4 MiB so
  # clients (Mint, browsers) can send larger request bodies on a
  # single stream without immediately blocking on flow-control.
  # The corresponding connection-level expansion is done via a
  # one-shot WINDOW_UPDATE on stream 0 right after SETTINGS so the
  # connection-send window matches the per-stream lift.
  @initial_window_size 4 * 1024 * 1024
  # The most DATA one write to the client carries (`try_send_data_chunks/4`).
  @max_write_bytes H2FlowControl.max_write_bytes()
  # The most request DATA `merge_data_frames/2` makes one frame of, and the
  # size of one read off the client's socket: the same piece.
  @merged_data_bytes @max_write_bytes
  @initial_window_delta @initial_window_size - 65_535

  # The flow-control state of a new connection. Its receive side starts at
  # what `initial_server_settings_iodata/1` hands the client, because that
  # is what `H2FlowControl.check_recv/3` holds the client to: the lifted
  # per-stream window and the connection window after its WINDOW_UPDATE.
  defp initial_flow do
    @rfc_default_window
    |> H2FlowControl.new(@initial_window_size)
    |> H2FlowControl.grow_connection_recv(@initial_window_delta)
    |> pace_client_credit()
  end

  # WINDOW_UPDATEs to the client are spread over the 4 MiB windows it was
  # given, stream and connection alike: one past every 128 KiB drained
  # rather than one past every 32 KiB, each of which is a write of its own.
  defp pace_client_credit(flow) do
    if Application.get_env(:alternera, :h2_paced_connection_credit, true) do
      flow
      |> H2FlowControl.pace_stream_credit()
      |> H2FlowControl.pace_connection_credit(@initial_window_size)
    else
      flow
    end
  end

  @doc """
  The SETTINGS_MAX_CONCURRENT_STREAMS a connection for `tenant_id` starts at,
  and the value `init_state/2` assumes the client was told. Public so a caller
  that sent its SETTINGS before the tenant was known
  (`Http2Handler`, authenticating an h2c connection from its first HEADERS)
  can correct the advertisement before handing the connection over.
  """
  @spec initial_max_concurrent_streams(tenant_id :: binary() | nil) :: pos_integer()
  def initial_max_concurrent_streams(tenant_id) do
    # Start LOW (conservative initial), not at the ceiling: with many
    # connections per tenant, advertising the full ceiling invites a
    # synchronized stream burst that overruns the per-tenant StreamBudget →
    # RST_STREAM(REFUSED_STREAM). The StreamBudget governor grows each
    # connection toward `min(ceiling, budget ÷ connections)` once it sees
    # budget headroom (see `apply_stream_budget_update/2`). Clamp to the
    # tenant's ceiling so a low ceiling still wins.
    min(
      inbound_initial_max_concurrent_streams(),
      resolve_inbound_max_concurrent_streams(tenant_id)
    )
  end

  @doc """
  The per-stream cap on bytes waiting for an HTTP/2 peer's flow-control
  window, in both directions: the `:h2_max_pending_send_per_stream` app
  setting, else 16 MiB. `H2ConnectionHolder` reads the same setting.
  """
  @spec max_pending_send_per_stream() :: pos_integer()
  def max_pending_send_per_stream,
    do:
      Application.get_env(
        :alternera,
        :h2_max_pending_send_per_stream,
        @max_pending_send_per_stream
      )

  @doc """
  How many response bytes may wait for the client's flow-control window:
  for one stream, and for all streams of a connection together.
  """
  @spec pending_send_caps() :: %{per_stream: pos_integer(), per_connection: pos_integer()}
  def pending_send_caps do
    %{
      per_stream: max_pending_send_per_stream(),
      per_connection: @max_pending_send_per_connection
    }
  end

  @doc """
  The allowance a connection gives its client for resetting streams that are
  still open: `burst` resets at once, refilled at `refill_per_second`.
  """
  @spec reset_allowance() :: %{burst: pos_integer(), refill_per_second: pos_integer()}
  def reset_allowance, do: %{burst: @reset_burst, refill_per_second: @reset_refill_per_second}

  @doc """
  Returns the iodata for the proxy's initial server SETTINGS + the
  connection-level WINDOW_UPDATE that lifts the connection recv window
  to match. Public so callers that need to send these bytes before
  entering `handle_connection/2` (e.g. `Http2Handler.attempt_streaming_forward`
  when it must answer PINGs during the HEADERS-peek) can use the same
  values — they'd then pass `initial_settings_sent: true` to skip the
  in-codec send.
  """
  @spec initial_server_settings_iodata(tenant_id :: binary() | nil) :: iodata()
  def initial_server_settings_iodata(tenant_id \\ nil) do
    max_streams = initial_max_concurrent_streams(tenant_id)

    # SETTINGS_INITIAL_WINDOW_SIZE (0x4) + SETTINGS_MAX_CONCURRENT_STREAMS (0x3)
    # + SETTINGS_MAX_HEADER_LIST_SIZE (0x6), the limit `H2HpackCodecPair.decode/2`
    # enforces. Each setting is 6 bytes (2-byte id + 4-byte value); frame
    # length matches.
    settings_payload =
      <<0x4::16, @initial_window_size::32, 0x3::16, max_streams::32, 0x6::16,
        H2HpackCodecPair.max_header_list_size()::32>>

    settings_frame = [
      <<byte_size(settings_payload)::24, 0x4::8, 0::8, 0::1, 0::31>>,
      settings_payload
    ]

    window_update_frame = [
      <<4::24, 0x8::8, 0::8, 0::1, 0::31>>,
      <<0::1, @initial_window_delta::31>>
    ]

    [settings_frame, window_update_frame]
  end

  # Per-tenant `inbound_http2_max_concurrent_streams` — falls back to the
  # global `:proxy_defaults` value when the tenant has no override or no
  # tenant_id is known yet (handshake before auth). Reads via
  # `SettingsCache` so a tenant settings update propagates without
  # restarting the holder.
  defp resolve_inbound_max_concurrent_streams(nil),
    do: Defaults.inbound_http2_max_concurrent_streams()

  defp resolve_inbound_max_concurrent_streams(tenant_id) when is_binary(tenant_id) do
    if function_exported?(Alternera.SettingsCache, :get_settings, 1) do
      try do
        tenant_value =
          Map.get(
            Alternera.SettingsCache.get_settings(tenant_id),
            :inbound_http2_max_concurrent_streams
          )

        case tenant_value do
          n when is_integer(n) and n > 0 -> n
          _ -> Defaults.inbound_http2_max_concurrent_streams()
        end
      rescue
        e ->
          Logger.error(
            "[H2HolderCodec] resolve_inbound_max_concurrent_streams failed: #{Exception.message(e)}"
          )

          Defaults.inbound_http2_max_concurrent_streams()
      end
    else
      Defaults.inbound_http2_max_concurrent_streams()
    end
  end

  # Conservative initial MAX_CONCURRENT_STREAMS advertised in the first SETTINGS,
  # read from the same `:inbound` app-env key the legacy `Http2Handler` uses (and
  # that `LoadTestSetup.configure_http2_initial_max_streams/1` tunes at runtime),
  # so both entry points agree. The StreamBudget governor grows connections from
  # this floor toward their fair share.
  @inbound_initial_max_streams_default 10

  defp inbound_initial_max_concurrent_streams do
    Application.get_env(:alternera, :inbound, [])
    |> Keyword.get(:http2_initial_max_concurrent_streams, @inbound_initial_max_streams_default)
  end

  defp send_initial_server_settings(state) do
    send_inbound(state, initial_server_settings_iodata(state.tenant_id))
  end

  # Connection idle timeout: at least the 30s default, raised to the tenant's
  # `read_timeout_ms` when that is larger — a tenant configured for long-poll /
  # sparse-SSE upstreams (e.g. 300s) must not have its H2 connection reaped at
  # 30s mid-exchange. An explicit `:idle_timeout_ms` opt (tests) wins outright.
  defp resolve_idle_timeout_ms(tenant_id),
    do: max(@idle_timeout_ms, tenant_read_timeout_ms(tenant_id) || 0)

  # The tenant's `read_timeout_ms`, or nil when there is no tenant or the
  # lookup failed.
  defp tenant_read_timeout_ms(nil), do: nil

  defp tenant_read_timeout_ms(tenant_id) when is_binary(tenant_id) do
    case Alternera.Settings.get_pool_setting(tenant_id, :read_timeout_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> nil
    end
  rescue
    # W8.11: falling back to the default is right, but the settings-lookup
    # failure itself must not be silent (error-logging rule) — it can mean
    # the settings cache is broken for the tenant.
    e ->
      Logger.warning(
        "[H2HolderCodec] read_timeout_ms lookup failed for tenant=#{tenant_id} " <>
          "(using default idle timeout): #{Exception.message(e)}"
      )

      nil
  end

  # The tenant's request-body rate floor (bytes/sec, 0 = off), resolved once
  # per connection. `get_pool_setting/2` falls back to the global default.
  defp tenant_body_min_rate(nil), do: Defaults.inbound_body_min_rate_bytes_per_sec()

  defp tenant_body_min_rate(tenant_id),
    do: Alternera.Settings.get_pool_setting(tenant_id, :inbound_body_min_rate_bytes_per_sec)

  ## ── main loop ──────────────────────────────────────────────────────────

  defp loop(%{open?: false} = state), do: uncork(state)

  defp loop(state) do
    # The recursive `loop/1` call MUST stay here, outside `step/1`'s `try`, so
    # tail-call optimization holds — a long-lived H2 connection processes
    # thousands of frames and must not grow the stack per frame.
    case step(state) do
      {:cont, state} -> loop(state)
      {:halt, value} -> value
    end
  end

  # Run one receive+dispatch cycle. The whole body is wrapped in `try/catch` so
  # an exception raised inside a handler (HPACK decode error, pattern-match
  # failure, …) is converted to the same `{:exit, state, reason}` shape the
  # unexpected-linked-exit path uses — carrying the LIVE state. Without this the
  # exception would unwind to `handle_connection/2`'s `catch`, which only sees
  # the pre-loop state (`streams: %{}`) and would leak every in-flight
  # StreamBudget claim.
  defp step(state), do: step(state, :counters.get(state.inbound_writes, 1))

  defp step(state, writes_before) do
    receive do
      {tag, sock, data} when sock == state.inbound_socket and tag in [:tcp, :ssl] ->
        state = state |> uncork() |> feed_inbound(data)

        # Re-armed once per delivery, which on TLS is an `:ssl.setopts/2` call
        # into the socket's gen_statem for every record received.
        # `{:active, 16}`, re-arming only on `:ssl_passive`, was tried on
        # 2026-09-19 here and in `H2ConnectionHolder` and measured on the
        # HTTP/2 heavy load tier with three replicates per side, same server
        # state: 18,214 ± 21 reductions per request with `:once` against
        # 18,461 ± 379 with the count, and 7,856 ± 1,156 against 8,415 ± 773
        # req/s, a difference inside the noise. It was correct (the H2 suites
        # passed at N = 16, N = 1 and `:once`) and memory-neutral, and it
        # bought nothing, so it was dropped rather than kept as a knob. The
        # cost this saves is real but too small a share of a request to show.
        _ = set_active(state.inbound_socket, state.inbound_transport, :once)
        {:cont, state}

      {tag, sock} when sock == state.inbound_socket and tag in [:tcp_closed, :ssl_closed] ->
        Logger.debug("[H2HolderCodec] inbound closed")
        {:cont, state |> drop_cork() |> close(:inbound_closed)}

      {tag, sock, reason}
      when sock == state.inbound_socket and tag in [:tcp_error, :ssl_error] ->
        Logger.debug("[H2HolderCodec] inbound transport error: #{inspect(reason)}")
        {:cont, state |> drop_cork() |> close({:inbound_error, reason})}

      {:h2_stream, ref, event} ->
        {:cont, state |> cork() |> handle_holder_stream_event(ref, event) |> uncork_if_full()}

      {:h2_streams, events} ->
        {:cont, state |> cork() |> handle_holder_streams(events) |> uncork_if_full()}

      {:pipeline_decision, sid, token, outcome} ->
        {:cont, state |> uncork() |> decision_result(sid, token, outcome)}

      {:decision_timeout, sid, token} ->
        {:cont, state |> uncork() |> decision_timeout(sid, token)}

      {:DOWN, mref, :process, pid, reason} when is_map_key(state.decision_monitors, mref) ->
        {:cont, state |> uncork() |> decision_down(mref, pid, reason)}

      {:pipeline_task, token, result} ->
        {:cont, state |> uncork() |> phase_answered(token, result)}

      {:DOWN, mref, :process, pid, reason} when is_map_key(state.phase_monitors, mref) ->
        {:cont, state |> uncork() |> phase_down(mref, pid, reason)}

      {:mock_executed, sid, token, outcome} ->
        {:cont, state |> uncork() |> mock_executed(sid, token, outcome)}

      {:mock_overdue, sid, token} ->
        {:cont, state |> uncork() |> mock_overdue(sid, token)}

      {:auth_renewal, sid, token, result} ->
        {:cont, state |> uncork() |> renewal_result(sid, token, result)}

      {:h2_holder, holder_pid, holder_event} ->
        {:cont, state |> uncork() |> handle_holder_event(holder_pid, holder_event)}

      {:DOWN, _mref, :process, pid, reason} when is_map_key(state.holder_monitors, pid) ->
        # W8.6: a monitored holder died without its orderly `{:closed, _}`
        # (brutal kill / crash). Same scoped abort as the closed event —
        # only ITS streams are RST'd; the rest of the connection lives.
        state = %{uncork(state) | holder_monitors: Map.delete(state.holder_monitors, pid)}
        {:cont, handle_holder_event(state, pid, {:closed, {:holder_down, reason}})}

      {:EXIT, pid, reason} ->
        # We trap exits so we can kill bridge translators on inbound
        # RST_STREAM (see `handle_inbound_frame({:rst_stream, …})`).
        # Drain quietly when:
        #   * the PID is in `state.dying_translators` (codec-initiated
        #     RST_STREAM kill), OR
        #   * the reason is an orderly shutdown — `:normal` is what
        #     `H2ToH1Translator` exits with after the bridged exchange
        #     completes cleanly (response forwarded, end_stream sent),
        #     and `:shutdown` / `{:shutdown, _}` is the OTP convention
        #     for supervisor-initiated stops.
        # Anything else (crashes, `H2ConnectionHolder` link death) means
        # a peer we depend on died unexpectedly: re-raise so the codec
        # dies and the inbound H2 connection is torn down — leaving
        # stale handles in `state.streams` would silently break every
        # subsequent `send_data` on this connection.
        cond do
          MapSet.member?(state.dying_translators, pid) ->
            {:cont, %{state | dying_translators: MapSet.delete(state.dying_translators, pid)}}

          orderly_exit?(reason) ->
            # The translator should have sent `:exchange_done`/`:exchange_failed`
            # (which removes its stream entry) before exiting orderly. If its pid
            # is still referenced in `state.streams`, that notification was lost
            # and the entry would leak — surface it rather than failing silently.
            warn_if_translator_still_referenced(state, pid)
            {:cont, state}

          reason == :timeout ->
            # `ConnectionTracker.cleanup_stale/0` reaps idle connections with
            # `Process.exit(handler_pid, :timeout)`. Because we trap exits,
            # that signal lands here instead of killing us instantly. It is a
            # deliberate, routine idle-reap — not a dependency crash — so tear
            # the connection down cleanly (release stream recordings/budget via
            # `close/2`) instead of re-raising into `handle_connection`'s catch,
            # which would log an `[error]` + stacktrace and mask genuine codec
            # faults. Safe to treat `:timeout` as the reaper unconditionally:
            # no linked child exits with raw `:timeout` — translators wrap
            # failures into `:exchange_failed` and exit `:normal`, codec kills
            # go through `dying_translators`, and the holder isn't
            # connection-tracked — so `{:EXIT, _, :timeout}` is exclusively the
            # reaper.
            Logger.info("[H2HolderCodec] inbound connection reaped by stale-connection sweep")
            {:cont, state |> uncork() |> close(:stale_timeout)}

          true ->
            # An unexpected linked-process death (translator crash, holder link
            # death). Halt with the LIVE state so `handle_connection/2` releases
            # StreamBudget + emits recordings for every in-flight stream.
            {:halt, {:exit, uncork(state), reason}}
        end

      {:translator, ref, event} ->
        ack_response_data(state, ref, event)
        {:cont, state |> uncork() |> handle_translator_event(ref, event)}

      {:body_floor_check, sid, token} ->
        {:cont, state |> uncork() |> check_body_floor(sid, token)}

      {:response_head_timeout, sid, token} ->
        {:cont, state |> uncork() |> response_head_timeout(sid, token)}

      {:send_stall_check, sid} ->
        {:cont, state |> uncork() |> check_send_stall(sid)}

      {:stream_budget_update, per_connection} ->
        # StreamBudget AIMD governor re-advertised this tenant's per-connection
        # stream ceiling (broadcast on every budget change). Update our
        # SETTINGS_MAX_CONCURRENT_STREAMS so the client throttles new streams.
        {:cont, state |> uncork() |> apply_stream_budget_update(per_connection)}

      :graceful_shutdown ->
        # ConnectionTracker's phase-1 drain signal (proxy shutdown; target
        # registered as `{:http2, self()}` by the dispatch sites). Reuse the
        # client-GOAWAY drain machinery: announce GOAWAY(NO_ERROR), stop
        # accepting new streams via `inbound_goaway?` (HEADERS gate), serve
        # the in-flight ones, and close once `streams` empties
        # (`release_stream/3` triggers it). The tracker's phase-5 force-kill
        # and our idle timeout backstop a never-completing drain.
        Logger.info(
          "[H2HolderCodec] graceful shutdown requested — GOAWAY(NO_ERROR), " <>
            "draining #{map_size(state.streams)} in-flight stream(s)"
        )

        state = state |> uncork() |> send_inbound_goaway(@h2_no_error)
        state = %{state | inbound_goaway?: true}

        if map_size(state.streams) == 0 do
          {:cont, state |> uncork() |> close(:graceful_shutdown)}
        else
          {:cont, state}
        end
    after
      receive_timeout(state) ->
        {:cont, if(is_list(state.cork), do: uncork(state), else: idle(state))}
    end
  catch
    kind, reason ->
      # Exception raised inside a handler (HPACK decode error, pattern-match
      # failure, …). Halt with the LIVE state so budget/recordings are released;
      # log the stacktrace here since `handle_connection/2` won't have it.
      Logger.error(
        "[H2HolderCodec] loop handler crashed: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )

      {:halt, {:exit, write_corked_before(state, writes_before), {kind, reason}}}
  end

  # `state` is from before the handler that crashed. Frames corked by then
  # belong to events that were handled in full, and end responses already
  # recorded as sent: they are written, unless the handler wrote, which took
  # them along (`send_inbound/2`).
  defp write_corked_before(state, writes_before) do
    if :counters.get(state.inbound_writes, 1) == writes_before, do: uncork(state), else: state
  end

  # With frames kept for the client, not at all: they are written as soon as
  # no message waits.
  defp receive_timeout(%{cork: cork}) when is_list(cork), do: 0
  defp receive_timeout(state), do: state.idle_timeout_ms

  # A delayed mock, a pipeline decision or a response-side phase in its task
  # sends nothing while it waits, and the client is owed its answer;
  # `mock_execution_bound_ms/1` and the decision bound (`PhaseTask.bound_ms/0`)
  # bound the wait. So does a bridged stream whose translator waits for a pool
  # worker, dials or waits for the upstream's head: the checkout wait, the
  # connect timeout and the read timeout bound it, and each ends in an answer.
  # A bridged client that stalls mid-body is the translator's `BodyRateFloor`
  # business (408), not this timeout's.
  defp idle(state) do
    if tasks_pending?(state) or bridge_head_pending?(state) do
      state
    else
      Logger.warning("[H2HolderCodec] idle timeout — no traffic for #{state.idle_timeout_ms}ms")
      close(state, :idle_timeout)
    end
  end

  defp close(state, reason) do
    cleanup_streams(state, reason)

    # Clear all per-stream bookkeeping after cleanup. `cleanup_streams/2`
    # already released every StreamBudget claim and emitted every recording —
    # a frame processed after close (e.g. a RST_STREAM following a GOAWAY in
    # the same feed batch) must not find a stale entry and double-release the
    # budget / duplicate the http_exchanges row. Belt-and-braces with the
    # `open?: false` no-op guard on `handle_inbound_frame/2`.
    %{
      state
      | streams: %{},
        stream_by_ref: %{},
        pending_send: %{},
        pending_send_bytes: %{},
        pending_send_total: 0,
        pending_send_progress: %{},
        pending_meta: %{},
        pending_trailers: %{},
        send_sources: %{},
        phase_tasks: %{},
        phase_monitors: %{},
        open?: false,
        close_reason: state.close_reason || reason
    }
  end

  defp cleanup_streams(state, reason) do
    termination = cleanup_termination(state.close_reason || reason)

    Enum.each(state.streams, fn {sid, stream} ->
      # Emit a recording for any stream still open at teardown so
      # abnormal terminations (inbound socket closed mid-stream, holder
      # crash, idle timeout, codec catch) still produce an exchange
      # row with whatever bytes were captured. Matches legacy H2Codec
      # behavior (which emits via `mark_completed_as` on fallback /
      # crash paths) — without this hook the holder path silently
      # dropped any in-flight stream's recording on abnormal close.
      # The termination (feature 038) labels the row AND bypasses
      # Recording's rate-limit gate — abnormal terminations are what
      # operators need to see, never sampled away.
      request_done? =
        MapSet.member?(state.inbound_done_sids, sid) or Map.get(stream, :inbound_done?, false)

      # Feature 038, step 2: same accounting as `release_stream/3` — response
      # bytes captured into the recording but still queued behind the client's
      # flow-control window never reached it. `close/2` clears
      # `pending_send_bytes` only AFTER this pass, so the queue is still live
      # here; without this an abnormal teardown (the case where it matters
      # most) records every queued byte as delivered.
      undelivered = Map.get(state.pending_send_bytes, sid, 0)

      emit_recording(state, sid, stream,
        termination: termination,
        request_done?: request_done?,
        undelivered_bytes: undelivered
      )

      # Free any still-deferred InspectionBuffer decompressor on abnormal
      # teardown (RST / GOAWAY / idle timeout / codec catch) — otherwise the
      # zlib port leaks for every deferred stream open at close.
      release_inspection_buffer(stream)
      stop_pending_decision(stream)
      stop_pending_phase(stream)
      release_held_claims(stream)
      release_held_bodies(stream)
      abort_stream_filters(stream, "the connection closed")

      unless is_nil(Map.get(stream, :handle)) do
        try do
          H2ConnectionHolder.reset_stream(stream.handle, h2_cancel())
        catch
          :exit, _ -> :ok
        end
      end

      # Bridge-backed streams have `handle: nil` (no holder stream to RST) but
      # may carry an in-flight `H2ToH1Translator`. Kill it so it releases its
      # `H1ConnectionPool` checkout immediately — otherwise every translator
      # alive at codec teardown holds an H1 worker until its own
      # `recv_timeout_ms` fires, starving the pool under sustained bridged
      # load. (The trapped `{:EXIT, _, :killed}` lands in our mailbox, but
      # the codec is tearing down anyway — `loop/1` exits on `open?: false`
      # — so no `dying_translators` bookkeeping is needed.)
      kill_bridge_translator(Map.get(stream, :bridge_translator))

      # FR-016a: release any outstanding StreamBudget claims so the
      # tenant's budget recovers when the codec terminates abnormally.
      if Map.get(stream, :claimed?, false) do
        :ok = StreamBudget.release_stream(state.tenant_id)
      end
    end)
  end

  ## ── inbound frame handling ─────────────────────────────────────────────

  defp feed_inbound(state, data) do
    # Inbound bytes are liveness — refresh the ConnectionTracker stamp so the
    # stale sweep doesn't reap an actively-used connection at the 300s mark
    # (the codec survives the sweep's exit signal via trap_exit, but the reap
    # still tore down live browser connections). Per-second deduplicated.
    touch_tracker_activity()
    state = %{state | bytes_in: state.bytes_in + byte_size(data)}

    case H2FrameRouter.feed(state.router, data) do
      {:ok, frames, router} ->
        {empty_continuations, router} = H2FrameRouter.take_empty_continuations(router)

        state =
          %{state | router: router}
          |> charge_control_frames(empty_continuations)

        frames
        |> merge_data_frames(state.read_batching?)
        |> Enum.reduce(state, &charge_and_handle_inbound_frame/2)

      {:error, reason} ->
        # RFC 9113 §4.2: a frame of an invalid LENGTH is FRAME_SIZE_ERROR, not
        # PROTOCOL_ERROR. Collapsing every router error into one code made this
        # door answer 0x1 where the forward door's pre-HEADERS peek answers 0x6
        # for the very same bytes — and the peek's map exists precisely to keep
        # the two in lockstep.
        code = inbound_parse_error_code(reason)

        Logger.warning(
          "[H2HolderCodec] inbound parse error: #{inspect(reason)} — GOAWAY(#{h2_error_name(code)})"
        )

        state |> send_inbound_goaway(code) |> close({:inbound_parse_error, reason})
    end
  end

  # The DATA frames of one stream in one read become one frame: a client
  # sends at most 16 KiB a frame, and each frame handled costs its
  # accounting, a cast to the holder (or a message to the bridge translator,
  # or an entry in a pending decision's queue), a write there and a
  # `{:data_sent, _}` back, apart from its size. The sum is what the windows,
  # the declared length and the holder see either way.
  #
  # The frames of a stream are gathered across the read, not only when they
  # are adjacent, and padded frames with the rest (the payloads are joined,
  # the flow sizes, padding included, are added). Merging only adjacent,
  # unpadded frames let a client that alternated one-byte frames between two
  # streams, or padded each one, make every frame a message or queue entry
  # of its own: the receive windows bound the bytes, not the items, and a
  # 4 MiB window held about four million of them while the upstream did not
  # read.
  #
  # A stream's run is closed by a frame that ends it, by any other frame for
  # it (its trailers, a RST_STREAM) and by any frame for the connection, so
  # what a merged frame moves ahead of is only DATA and frames of other
  # streams. An empty DATA frame is left as it is, since it is charged to
  # the control-frame allowance, and so is a run that would pass
  # `@merged_data_bytes`.
  defp merge_data_frames(frames, false), do: frames
  defp merge_data_frames([_one] = frames, true), do: frames

  defp merge_data_frames(frames, true) do
    {slots, runs, _open, _next} = Enum.reduce(frames, {[], %{}, %{}, 0}, &merge_frame/2)

    Enum.reduce(slots, [], fn
      {:run, n}, acc -> [finish_run(Map.fetch!(runs, n)) | acc]
      frame, acc -> [frame | acc]
    end)
  end

  defp merge_frame(
         {:data, sid, end_stream?, payload, flow_size} = frame,
         {slots, runs, open, next}
       )
       when byte_size(payload) > 0 do
    with {:ok, n} <- Map.fetch(open, sid),
         %{payload_size: size} = run when size + byte_size(payload) <= @merged_data_bytes <-
           Map.fetch!(runs, n) do
      run = %{
        run
        | end_stream?: end_stream?,
          payload: [run.payload, payload],
          payload_size: size + byte_size(payload),
          flow_size: run.flow_size + flow_size,
          frames: run.frames + 1
      }

      open = if end_stream?, do: Map.delete(open, sid), else: open
      {slots, Map.put(runs, n, run), open, next}
    else
      _no_open_run ->
        run = %{
          first: frame,
          sid: sid,
          end_stream?: end_stream?,
          payload: payload,
          payload_size: byte_size(payload),
          flow_size: flow_size,
          frames: 1
        }

        open = if end_stream?, do: Map.delete(open, sid), else: Map.put(open, sid, next)
        {[{:run, next} | slots], Map.put(runs, next, run), open, next + 1}
    end
  end

  defp merge_frame(frame, {slots, runs, open, next}) do
    open =
      case frame do
        {:data, sid, _end_stream?, _payload, _flow_size} -> Map.delete(open, sid)
        {:headers, sid, _end_stream?, _end_headers?, _block} -> Map.delete(open, sid)
        {:rst_stream, sid, _code} -> Map.delete(open, sid)
        {:window_update, sid, _increment} when sid > 0 -> Map.delete(open, sid)
        {:priority, sid, _dependency} -> Map.delete(open, sid)
        _connection_frame -> %{}
      end

    {[frame | slots], runs, open, next}
  end

  defp finish_run(%{frames: 1, first: frame}), do: frame

  defp finish_run(run),
    do: {:data, run.sid, run.end_stream?, IO.iodata_to_binary(run.payload), run.flow_size}

  defp charge_and_handle_inbound_frame(frame, %{open?: true} = state) do
    state =
      if H2ControlFrameAllowance.counts?(frame, &idle_stream?(state, &1)),
        do: charge_control_frames(state, 1),
        else: state

    frame |> handle_inbound_frame(state) |> charge_owed_resets()
  end

  defp charge_and_handle_inbound_frame(_frame, state), do: state

  # The frames DATA's receive window does not bound: every PING and SETTINGS
  # makes us write an ACK, and an empty DATA, a PRIORITY, a WINDOW_UPDATE for
  # a stream never opened or an empty CONTINUATION costs a parse and a dispatch
  # for nothing (CVE-2019-9512, -9515, -9518). Past the allowance the
  # connection ends with GOAWAY(ENHANCE_YOUR_CALM), as for resets.
  defp charge_control_frames(%{open?: false} = state, _count), do: state

  defp charge_control_frames(state, count) do
    case H2ControlFrameAllowance.charge(state.control_frames, count) do
      {:ok, allowance} ->
        %{state | control_frames: allowance}

      :spent ->
        Logger.error(
          "[H2HolderCodec] client #{state.client_ip} sent more PING/SETTINGS/empty frames " <>
            "than the allowance of #{H2ControlFrameAllowance.describe(state.control_frames)} " <>
            "— GOAWAY(ENHANCE_YOUR_CALM)"
        )

        state = send_inbound_goaway(state, @h2_enhance_your_calm)
        close(state, {:protocol_error, :control_frame_flood})
    end
  end

  defp inbound_parse_error_code(:frame_size_error), do: @h2_frame_size_error
  defp inbound_parse_error_code(_reason), do: @h2_protocol_error

  ## ── new-stream dispatch (T009) ─────────────────────────────────────────
  #
  # Per FR-020/FR-021: rule and mock dispatch run at HEADERS-received time,
  # BEFORE the upstream stream is opened. On mock match the synthetic
  # response is served directly on the inbound stream and no upstream
  # connection is contacted.
  #
  # T009 scope: URL/header-only mocks (TestExecutor invoked with empty body).
  # T010 scope: pipeline engine (mutations + rule-defined mocks).
  # T011 scope: body-matcher mocks via the inspection buffer (deferred to
  #             end_stream when the buffer fills).

  defp dispatch_new_stream(state, sid, decoded, end_stream?) do
    # Feature 026 (reverse ingress): before ANY work for this stream —
    # rules, mocks, budget claims, upstream dials — verify the stream's
    # `:authority` resolves to the connection's pinned site. A stream
    # naming a different site (or no known site) is refused per-stream;
    # the connection survives for subsequent valid streams (FR-003).
    # No-op on the forward path (`state.reverse` nil).
    case reverse_authority_admission(state, decoded) do
      :ok ->
        do_dispatch_new_stream(state, sid, decoded, end_stream?)

      {:refuse, authority, reason} ->
        refuse_reverse_authority_mismatch(state, sid, authority, reason, end_stream?)
    end
  end

  # The reverse door serves sites over the listener the client reached, so
  # that is the scheme the stream is matched, recorded and forwarded as.
  # `:scheme` is the client's to write: an `http` claim over the TLS listener
  # was recorded as an http exchange.
  defp pin_reverse_scheme(decoded, nil), do: decoded

  defp pin_reverse_scheme(decoded, scheme) do
    Enum.map(decoded, fn
      {":scheme", _claimed} -> {":scheme", scheme}
      field -> field
    end)
  end

  defp reverse_scheme(%{reverse: nil}), do: nil
  defp reverse_scheme(%{inbound_transport: :tls}), do: "https"
  defp reverse_scheme(_state), do: "http"

  defp do_dispatch_new_stream(state, sid, decoded, end_stream?) do
    # When the proxy had this stream's request. A mock's response delay is
    # slept inside `run_test_executor/4` below, so a recording that stamps its
    # own clock would date the exchange after the sleep and report only the
    # tail — the client's wait would vanish from the row.
    #
    # The stream's exchange id is minted with it, before anything runs: the
    # pipelines see it as `request[:id]` (a failing step's log line and
    # telemetry name the exchange by it), mock/spy matching hands it to the
    # test execution, and every recording site records the stream under it —
    # one id from HEADERS to the row, whichever way the stream is answered.
    #
    # So is its secret token: what the steps stamp their secret references
    # with, and the only one the upstream write resolves
    # (`Pipelines.WireSecrets`). Minted after the client's HEADERS were
    # read, so the client cannot know it.
    #
    # And its trace (`Proxy.TraceContext`): the one an internal sender gave,
    # else the client's valid `traceparent`, else nil (the stream's own id).
    # Never an inherited one: a Request step's call is always HTTP/1.1
    # (`Proxy.ForwardCall`). The field itself is only read.
    arrival =
      Map.merge(
        %{
          arrived_at: DateTime.utc_now(),
          arrived_mono: System.monotonic_time(:microsecond),
          record_id: Uniq.UUID.uuid7(),
          secret_token: PipelineHook.new_token()
        },
        stream_trace(state, decoded)
      )

    # A stream in a simulation run's trace is the run's (`Proxy.Simulated`).
    # It carries the run in an `auth_info` of its own: another stream of the
    # connection may be ordinary traffic.
    arrival =
      case Simulated.arrive(state.tenant_id, Map.get(arrival, :trace_id), own_trace?(state)) do
        nil -> arrival
        simulated -> Map.put(arrival, :auth_info, Simulated.put(state.auth_info, simulated))
      end

    # A draft token leaves the head before anything reads it, its hash alone
    # kept (`Proxy.DraftCall`).
    {presented, decoded} = DraftCall.take(decoded)
    arrival = if presented, do: Map.put(arrival, :presented_draft, presented), else: arrival

    # The target is settled before anything reads the head: what follows
    # (pipelines, test matching, the recorded URL, the dial) takes it from
    # `:authority`, and must not disagree about which host that is.
    decoded =
      state
      |> resolve_forward_target(decoded)
      |> pin_reverse_scheme(reverse_scheme(state))
      |> normalize_reverse_path(state)

    # A malformed request is refused before anything reads it. It used to be
    # validated only when an upstream stream was opened, so the pipelines, the
    # mock match and the recording all saw it first, and a request a mock
    # answered was never validated at all. The post-pipeline request is checked
    # again at upstream open (`do_open_holder_stream/8`, the bridge).
    case HeaderTranslator.validate_request(decoded) do
      :ok ->
        if reverse_ambiguous_path?(state, decoded),
          do: refuse_ambiguous_path(state, sid, decoded, end_stream?),
          else: dispatch_valid_stream(state, sid, decoded, end_stream?, arrival)

      {:error, reason} ->
        Logger.warning(
          "[H2HolderCodec] refusing stream #{sid}: malformed request (#{inspect(reason)})"
        )

        send_inbound_rst(state, sid, @h2_protocol_error)
    end
  end

  # A tenant that refuses traffic while the recording database is away
  # and the exchange buffer is above its mark (`ExchangeBuffer.refusing?/1`,
  # `Proxy.RecordingOutage`): a 503 with Retry-After on the stream before
  # anything is matched or dialled, then RST_STREAM(NO_ERROR) when the
  # client is still sending its body (RFC 7540 §8.1), as
  # `refuse_bridge_capacity/3` does. Nothing of the stream was stashed yet,
  # and nothing is recorded: the row would be shed at the same mark; the
  # refusal is counted against the tenant instead.
  # F9, at the reverse door only, as on HTTP/1.1 (`H1PoolForwarder`'s
  # `parse_door_head/2`): `:path` is normalised before anything reads it
  # (`H1Grammar.normalize_target/1`), and a path that is still ambiguous
  # (`H1Grammar.ambiguous_path?/1`) is answered 400, as HTTP/1.1 answers it,
  # rather than reset. Only what the client sent is judged: a path a
  # pipeline writes is the pipeline's, on both protocols.
  defp normalize_reverse_path(decoded, %{reverse: %{}}) do
    Enum.map(decoded, fn
      {":path", path} when is_binary(path) -> {":path", H1Grammar.normalize_target(path)}
      other -> other
    end)
  end

  defp normalize_reverse_path(decoded, _state), do: decoded

  defp reverse_ambiguous_path?(%{reverse: %{}}, decoded) do
    case List.keyfind(decoded, ":path", 0) do
      {":path", path} -> H1Grammar.ambiguous_path?(path)
      nil -> false
    end
  end

  defp reverse_ambiguous_path?(_state, _decoded), do: false

  defp refuse_ambiguous_path(state, sid, decoded, end_stream?) do
    {":path", path} = List.keyfind(decoded, ":path", 0)

    Logger.warning(
      "[H2HolderCodec] refusing stream #{sid} on reverse site #{state.reverse.site_id}: " <>
        "path #{inspect(LogSafe.url(path), printable_limit: 200)} an upstream may read as another " <>
        "(a dot segment, a fragment, a backslash, %5C or %00): 400"
    )

    state = send_bridge_refused(state, sid, 400, @ambiguous_path_body)
    if end_stream?, do: state, else: send_inbound_rst(state, sid, @h2_no_error)
  end

  defp dispatch_valid_stream(state, sid, decoded, end_stream?, arrival) do
    cond do
      # As at the HTTP/1.1 door (`H1PoolForwarder`'s `serve_outside_run/2`).
      Simulated.outside_run?(state.auth_info, Simulated.of(Map.get(arrival, :auth_info))) ->
        Logger.warning(
          "[H2HolderCodec] refusing stream #{sid}: it came in on the login of simulation run " <>
            "#{state.auth_info.run_login} and is none of the run's: 403"
        )

        refuse_sign_in(state, sid, decoded, end_stream?, arrival, {
          403,
          @outside_run_body,
          [],
          :simulation_login
        })

      ExchangeBuffer.refusing?(state.tenant_id) ->
        RecordingOutage.count_shed(state.tenant_id, :refused)

        state =
          send_bridge_refused(state, sid, 503, @outage_refusal_body, [
            {"retry-after", Integer.to_string(@bridge_retry_after_seconds)}
          ])

        if end_stream?, do: state, else: send_inbound_rst(state, sid, @h2_no_error)

      true ->
        hop_checked_stream(state, sid, decoded, end_stream?, arrival)
    end
  end

  # F14. On the reverse door, a stream that has been round the proxy
  # `Hops.limit/0` times is refused 508 (`Proxy.Hops`); the count it came
  # with rides in its arrival to the upstream open (`apply_reverse_hops/3`).
  #
  # Before either, a site that states the forwarded headers drops the
  # client's word about the rest of that family
  # (`ReverseHeaders.client_forwarding?/1`), so no condition or step reads
  # it and a step may set one itself. What was dropped rides in the
  # stream's arrival and pending meta (`dropped_forwarding`) to the
  # recording, which keeps it apart from the request's headers
  # (`Recording.start_stream/1`'s `:dropped_request_headers`).
  defp hop_checked_stream(%{reverse: %{}} = state, sid, decoded, end_stream?, arrival) do
    {decoded, arrival} = drop_client_forwarding(decoded, arrival, state.reverse)
    hops = Hops.inbound(decoded)

    if Hops.loop?(hops) do
      Logger.warning(
        "[H2HolderCodec] refusing stream #{sid} on reverse site #{state.reverse.site_id}: " <>
          "it has passed through the proxy #{hops} times: 508"
      )

      refuse_sign_in(state, sid, decoded, end_stream?, arrival, {
        508,
        @loop_detected_body,
        [],
        :loop_detected
      })
    else
      sign_in_stream(state, sid, decoded, end_stream?, Map.put(arrival, :alternera_hops, hops))
    end
  end

  defp hop_checked_stream(state, sid, decoded, end_stream?, arrival),
    do: sign_in_stream(state, sid, decoded, end_stream?, arrival)

  # A reverse site that signs clients in (`Proxy.ReverseSignIn`): per stream,
  # since one connection carries the streams of different clients (a load
  # balancer in front). A stream that signs in carries the connection's
  # `auth_info` merged with its identity, in its arrival and from there its
  # pending meta (`stream_auth_info/2`), and goes on without the credential.
  #
  # A credential that is presented and fails counts against the client
  # address in the site's own bucket of `AuthRateLimiter`
  # (`AuthRateLimiter.site_key/2`), and a stream from an address blocked for
  # too many is answered 429 unless its credential signs in
  # (`ReverseSignIn.check_blocked/3`), as at the HTTP/1.1 door.
  defp sign_in_stream(state, sid, decoded, end_stream?, arrival) do
    client_ip = sign_in_address(state)
    limiter_key = sign_in_limiter_key(state.reverse, client_ip)

    site =
      Simulated.sign_in_at(
        state.reverse,
        Map.get(arrival, :auth_info),
        Map.get(arrival, :trace_id)
      )

    result =
      if ReverseSignIn.signs_in?(site) and AuthRateLimiter.blocked?(limiter_key),
        do: ReverseSignIn.check_blocked(site, decoded, state.tenant_id, limiter_key),
        else: ReverseSignIn.check(site, decoded, state.tenant_id)

    case result do
      :blocked ->
        refuse_sign_in_blocked(state, sid, decoded, end_stream?, arrival, limiter_key)

      result when result in [:open, :anonymous] ->
        limited_stream(state, sid, decoded, end_stream?, arrival, client_ip)

      {outcome, identity, drop} when outcome in [:signed_in, :passed_on] ->
        arrival = signed_in_arrival(state, arrival, identity)
        decoded = Enum.reject(decoded, &(elem(&1, 0) in drop))
        limited_stream(state, sid, decoded, end_stream?, arrival, client_ip)

      {:failed, detail} ->
        AuthRateLimiter.record_failure(limiter_key)
        refuse_unauthenticated(state, sid, decoded, end_stream?, arrival, detail)

      {:forbidden, detail} ->
        refuse_source_not_allowed(state, sid, decoded, end_stream?, arrival, detail)

      {:refuse, detail} ->
        refuse_unauthenticated(state, sid, decoded, end_stream?, arrival, detail)
    end
  end

  defp signed_in_arrival(state, arrival, identity) do
    auth_info = Map.get(arrival, :auth_info) || state.auth_info || %{}
    Map.put(arrival, :auth_info, Map.merge(auth_info, identity))
  end

  defp sign_in_limiter_key(%{site_id: site_id}, client_ip) when is_binary(site_id),
    do: AuthRateLimiter.site_key(site_id, client_ip)

  defp sign_in_limiter_key(_reverse, client_ip), do: client_ip

  defp reverse_site_id(%{reverse: %{site_id: site_id}}), do: site_id
  defp reverse_site_id(_state), do: nil

  # The stream's client against its usage plan at this site
  # (`Proxy.ClientLimits`), as at the HTTP/1.1 door: over its rate or quota
  # it is answered 429 with `Retry-After` and the RateLimit fields before
  # any pipeline; one that passes carries the fields in its pending meta to
  # its response head (`put_answer_fields/3`) when the site asks.
  #
  # The check is ETS work on this node, except in a cluster where another
  # member counts the client's rate (`ClientLimits.Rate`): that call may
  # wait up to its timeout, so it is deferred to the stream's decision
  # task (`client_limit_check` in the arrival, `start_decision/5`) and
  # this loop goes on serving the connection's other streams. Decided
  # inline, the deferred check runs inline too, bounded by the same
  # timeout.
  defp limited_stream(state, sid, decoded, end_stream?, arrival, client_ip) do
    auth_info = Map.get(arrival, :auth_info) || state.auth_info

    # A simulation's own stream is not counted, as at the HTTP/1.1 door.
    {result, plan_id} =
      if Simulated.own?(auth_info),
        do: {:unlimited, nil},
        else:
          ClientLimits.check_with_plan(
            state.tenant_id,
            state.reverse || :forward,
            auth_info,
            client_ip,
            # A draft call waits for the answer here: its token is judged after
            # the plan and before the decision, which reads what it names.
            defer_remote: not is_map_key(arrival, :presented_draft)
          )

    # The plan goes on the stream's recording, a refused stream's too
    # (`Proxy.RecordedClient`), with the environment the stream runs in
    # (`Proxy.RequestEnvironment`); the connection's `auth_info` is left
    # alone.
    stamped =
      auth_info
      |> RecordedClient.put_plan(plan_id)
      |> RequestEnvironment.put(reverse_site_id(state))

    arrival =
      if plan_id || RequestEnvironment.of(stamped) || Map.has_key?(arrival, :auth_info),
        do: Map.put(arrival, :auth_info, stamped),
        else: arrival

    case result do
      {:deferred, deferred} ->
        arrival = Map.put(arrival, :client_limit_check, deferred)
        dispatch_admitted_stream(state, sid, decoded, end_stream?, arrival)

      result ->
        client_limited(
          state,
          sid,
          decoded,
          end_stream?,
          arrival,
          result,
          &draft_checked_stream/5
        )
    end
  end

  # The draft an `Alternera-Draft` header names (`Proxy.DraftCall`), after
  # the client signed in and was counted, as at the HTTP/1.1 door. The read
  # of the token runs in this loop: one indexed statement, for a draft call
  # alone.
  defp draft_checked_stream(
         state,
         sid,
         decoded,
         end_stream?,
         %{presented_draft: presented} = arrival
       ) do
    auth_info = Map.get(arrival, :auth_info) || state.auth_info

    door = %{
      tenant_id: state.tenant_id,
      client_ip: sign_in_address(state),
      accepted?: DraftCall.accepted_at?(state.reverse),
      signed_in?: ClientGroups.signed_in?(auth_info)
    }

    case DraftCall.check(presented, door) do
      {:ok, draft} ->
        auth_info = DraftCall.put(auth_info, draft)

        fields =
          Map.get(arrival, :answer_fields, []) ++ DraftCall.answer_fields(auth_info)

        arrival = Map.merge(arrival, %{auth_info: auth_info, answer_fields: fields})
        dispatch_admitted_stream(state, sid, decoded, end_stream?, arrival)

      {:refuse, refusal} ->
        Logger.warning(
          "[H2HolderCodec] refusing stream #{sid}: draft call refused: #{refusal.reason} " <>
            "(tenant=#{inspect(state.tenant_id)} site=#{inspect(reverse_site_id(state))} " <>
            "client=#{inspect(door.client_ip)}): #{refusal.status}"
        )

        arrival =
          Map.put(arrival, :auth_info, DraftCall.put_refusal(auth_info, refusal.reason))

        refuse_sign_in(state, sid, decoded, end_stream?, arrival, {
          refusal.status,
          refusal.text,
          refusal.headers,
          :draft_not_accepted
        })
    end
  end

  defp draft_checked_stream(state, sid, decoded, end_stream?, arrival),
    do: dispatch_admitted_stream(state, sid, decoded, end_stream?, arrival)

  # A client limits answer for the stream: refused with 429, or admitted
  # through `continue` with the fields its response is to carry.
  defp client_limited(state, sid, decoded, end_stream?, arrival, result, continue) do
    case result do
      {:refuse, reason, _retry_after_ms, fields} ->
        refuse_sign_in(state, sid, decoded, end_stream?, arrival, {
          429,
          @sign_in_blocked_body,
          fields,
          reason
        })

      admitted ->
        continue.(state, sid, decoded, end_stream?, limit_fields(state, arrival, admitted))
    end
  end

  defp limit_fields(state, arrival, {:ok, [_ | _] = fields})
       when is_map(state.reverse) and state.reverse.rate_limit_fields == true,
       do: Map.put(arrival, :answer_fields, fields)

  defp limit_fields(_state, arrival, _admitted), do: arrival

  # The fields a passing stream carries, on its final response head, in place
  # of the answer's own: the client's RateLimit fields, and a draft call's
  # (`DraftCall.answer_fields/1`). An answer that names what ran without being
  # a draft call's loses that field.
  defp put_answer_fields(state, sid, decoded) do
    fields = answer_fields(state, sid)

    changes? = fields != [] or List.keymember?(decoded, DraftCall.ran_header(), 0)

    if changes? and final_head?(decoded) do
      names = DraftCall.replaced(fields)
      Enum.reject(decoded, &(elem(&1, 0) in names)) ++ fields
    else
      decoded
    end
  end

  defp answer_fields(state, sid),
    do: Map.get(pending_meta_for(state, sid), :answer_fields) || []

  defp final_head?(decoded) do
    case find_pseudo(decoded, ":status") do
      status when is_binary(status) -> not String.starts_with?(status, "1")
      _trailers -> false
    end
  end

  defp drop_client_forwarding(decoded, arrival, %{forward_headers: true} = reverse) do
    case ReverseHeaders.drop_client_forwarding(decoded) do
      {:ok, headers, dropped} ->
        # A key header named as one of the family is not recorded.
        dropped = ReverseSignIn.strip_key_header(reverse, dropped)
        {headers, Map.put(arrival, :dropped_forwarding, dropped)}

      :unchanged ->
        {decoded, arrival}
    end
  end

  defp drop_client_forwarding(decoded, arrival, _reverse), do: {decoded, arrival}

  # The address a failed sign-in counts against: the reverse context's
  # client, else the connection's.
  defp sign_in_address(%{reverse: %{} = reverse} = state),
    do: Map.get(reverse, :client_ip) || state.client_ip

  defp sign_in_address(state), do: state.client_ip

  # 401 on the stream before any pipeline, mock or upstream saw it, recorded
  # as `proxy_refused` / `unauthenticated` without the key the stream
  # presented. The connection and its other streams carry on; an early
  # answer to an upload still in flight is followed by RST_STREAM(NO_ERROR)
  # (RFC 9113 §8.1).
  defp refuse_unauthenticated(state, sid, decoded, end_stream?, arrival, detail) do
    %{site_id: site_id} = state.reverse

    Logger.warning(
      "[H2HolderCodec] refusing stream #{sid} on reverse site #{site_id}: " <>
        "not signed in (#{detail}): 401"
    )

    headers = [{"www-authenticate", ReverseSignIn.www_authenticate(state.reverse)}]

    refuse_sign_in(state, sid, decoded, end_stream?, arrival, {
      401,
      @unauthenticated_body,
      headers,
      :unauthenticated
    })
  end

  # 403 on the stream of a client that signed in from an address outside its
  # client's allowed networks (`Proxy.ClientNetworks`), counting
  # nothing. Recorded as `proxy_refused` / `source_not_allowed`.
  defp refuse_source_not_allowed(state, sid, decoded, end_stream?, arrival, detail) do
    Logger.warning(
      "[H2HolderCodec] refusing stream #{sid} on reverse site #{state.reverse.site_id}: " <>
        "#{detail}: 403"
    )

    refuse_sign_in(state, sid, decoded, end_stream?, arrival, {
      403,
      @source_not_allowed_body,
      [],
      :source_not_allowed
    })
  end

  # 429 on the stream of an address `AuthRateLimiter` blocked at the site
  # after too many credentials that did not sign in, with Retry-After until
  # the block ends, when the stream's own credential does not sign in either.
  # Not logged per stream: the limiter logs the block once. Recorded as
  # `proxy_refused` / `sign_in_blocked`.
  defp refuse_sign_in_blocked(state, sid, decoded, end_stream?, arrival, limiter_key) do
    retry_after_s = max(div(AuthRateLimiter.blocked_for_ms(limiter_key) + 999, 1000), 1)
    headers = [{"retry-after", Integer.to_string(retry_after_s)}]

    refuse_sign_in(state, sid, decoded, end_stream?, arrival, {
      429,
      @sign_in_blocked_body,
      headers,
      :sign_in_blocked
    })
  end

  defp refuse_sign_in(state, sid, decoded, end_stream?, arrival, {status, text, headers, reason}) do
    method = find_pseudo(decoded, ":method")
    default_scheme = normalize_scheme(state.upstream_scheme)

    {host, port, scheme} =
      authority_target(decoded, default_scheme) || {"", 0, default_scheme}

    body = if method == "HEAD", do: <<>>, else: text
    state = stash_pending_meta(state, sid, nil, nil, decoded, arrival)

    emit_bridge_refusal_recording(state, sid, %{
      decoded_headers: ReverseSignIn.strip_credentials(state.reverse, decoded),
      host: host,
      port: port,
      scheme: scheme,
      upstream_protocol: nil,
      error_status: status,
      error_body: body,
      termination: {:proxy_refused, reason}
    })

    state =
      state
      |> drop_pending_meta(sid)
      |> send_bridge_refused(sid, status, body, headers)

    if end_stream?, do: state, else: send_inbound_rst(state, sid, @h2_no_error)
  end

  # T010: pipeline engine first. The engine may mutate headers or pass
  # through. On mutation we continue with the rewritten headers (used both
  # for TestExecutor matching and for upstream forwarding).
  #
  # The decision runs in a task of its own (`start_decision/5`): this loop
  # serves every stream of the connection, and a decision that waits (a
  # Request step's call, a step over a large body, a cache flight) held
  # every other stream behind it until 2026-11-02. The stream is tracked
  # while it waits (`pending_decision` on its entry), its DATA queued under
  # its own flow-control window, and the decision continues here when the
  # task answers (`decision_result/4`), where the inline path continued. A
  # connection with no tenant has no pipelines to run, and one with
  # `@max_pending_decisions` streams already waiting decides inline.
  defp dispatch_admitted_stream(%{tenant_id: nil} = state, sid, decoded, end_stream?, arrival),
    do: decide_inline(state, sid, decoded, end_stream?, arrival)

  # What answers a simulated stream is settled first, as at the HTTP/1.1 door
  # (`H1PoolForwarder.dispatch_simulated/2`).
  defp dispatch_admitted_stream(
         state,
         sid,
         decoded,
         end_stream?,
         %{auth_info: %{simulation: %{}} = auth_info} = arrival
       ) do
    request = pipeline_request_for(state, decoded, end_stream?, stream_ids(arrival))
    auth_info = Simulated.decide(auth_info, request, false)
    arrival = %{arrival | auth_info: auth_info}

    case Simulated.of(auth_info).answer do
      :mock ->
        outcome = {:unchanged, empty_metadata()}
        continue_decided(state, sid, decoded, end_stream?, arrival, outcome)

      # In the task whatever runs: a host's highest rate may hold it back
      # (`reserve_dial/5`), and this loop serves the other streams.
      :real ->
        start_decision(
          state,
          sid,
          decoded,
          end_stream?,
          arrival,
          %{request | auth_info: auth_info},
          []
        )

      :none ->
        decide_admitted_stream(state, sid, decoded, end_stream?, arrival)
    end
  end

  defp dispatch_admitted_stream(state, sid, decoded, end_stream?, arrival),
    do: decide_admitted_stream(state, sid, decoded, end_stream?, arrival)

  defp decide_admitted_stream(state, sid, decoded, end_stream?, arrival) do
    case decide_without_steps(state, decoded, end_stream?, arrival) do
      {:ok, outcome} ->
        continue_decided(state, sid, decoded, end_stream?, arrival, outcome)

      {:steps, request, opts} ->
        if pending_decisions(state) < @max_pending_decisions,
          do: start_decision(state, sid, decoded, end_stream?, arrival, request, opts),
          else: decide_inline(state, sid, decoded, end_stream?, arrival)
    end
  end

  # The decision of a stream to a host no pipeline names, made here: it
  # runs no step, so it cannot wait and there is nothing a task would be
  # stopped for (`PipelineHook.decide_without_steps/4`), and most streams
  # of a forward proxy are such. `{:steps, request, opts}` when a pipeline
  # may match, with nothing matched or run, or when the stream has a
  # deferred client limits check, which the task makes: the request and
  # the options the task then decides with.
  defp decide_without_steps(state, decoded, end_stream?, arrival) do
    ids = stream_ids(arrival)
    request = pipeline_request_for(state, decoded, end_stream?, ids)
    opts = []

    with false <- is_map_key(arrival, :client_limit_check),
         {:ok, {:head, decision}} <-
           PipelineHook.decide_without_steps(request, state.tenant_id, not end_stream?, opts) do
      {:ok, pipeline_outcome(decision, decoded, request)}
    else
      _steps_or_deferred -> {:steps, request, opts}
    end
  catch
    # Fails open, as the task path does (`run_pipeline_engine/4`): the error
    # is logged and the stream goes on with no pipeline applied. A draft call
    # is refused, from what is known without the engine's request, which may
    # be what raised.
    kind, reason ->
      Logger.warning(
        "[H2HolderCodec] Pipelines.Engine error: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )

      auth_info = Map.get(arrival, :auth_info)

      if DraftCall.runs_draft?(auth_info),
        do:
          {:ok,
           decision_errored(%{
             id: arrival.record_id,
             tenant_id: state.tenant_id,
             auth_info: auth_info
           })},
        else: {:ok, {:unchanged, empty_metadata()}}
  end

  # A client limits check deferred to the decision (`limited_stream/6`),
  # decided inline: it runs here, bounded by the rate owner's timeout.
  defp decide_inline(state, sid, decoded, end_stream?, %{client_limit_check: deferred} = arrival) do
    arrival = Map.delete(arrival, :client_limit_check)
    result = ClientLimits.check_deferred(deferred)
    client_limited(state, sid, decoded, end_stream?, arrival, result, &decide_inline/5)
  end

  defp decide_inline(state, sid, decoded, end_stream?, arrival) do
    outcome = run_pipeline_engine(state, decoded, end_stream?, stream_ids(arrival))
    continue_decided(state, sid, decoded, end_stream?, arrival, outcome)
  end

  defp continue_decided(state, sid, decoded, end_stream?, arrival, outcome) do
    case outcome do
      {:transformed, new_decoded, metadata} ->
        state = stash_pending_meta(state, sid, metadata, nil, decoded, arrival)
        dispatch_after_pipelines(state, sid, new_decoded, end_stream?)

      {:unchanged, metadata} ->
        state = stash_pending_meta(state, sid, metadata, nil, decoded, arrival)
        dispatch_after_pipelines(state, sid, decoded, end_stream?)

      :read_body ->
        state = stash_pending_meta(state, sid, nil, nil, decoded, arrival)
        dispatch_pipelines_body(state, sid, decoded)

      {:body_unread, outcome} ->
        state = stash_pending_meta(state, sid, nil, nil, decoded, arrival)
        dispatch_body_unread(state, sid, decoded, outcome)
    end
  end

  ## ── a response-side phase pending ─────────────────────────────────────
  #
  # The response head's steps, a buffered response body's steps and On
  # error for an upstream failure after promotion run in a task the loop
  # does not wait for (`start_phase/6`), as the request decision does: the
  # loop serves every stream of the connection, and a phase that waits (a
  # Request step's call, a cache flight, a step over a large body) held
  # every other stream behind it. While the task runs the stream's entry
  # carries `pending_phase`, and what its upstream (a holder or a bridge
  # translator) sends for it queues behind the phase in order
  # (`queue_behind_phase/4`). The task's answer goes on where the waiting
  # path went on (`continue`, given the answer as `PhaseTask.settle/3`
  # gives it), and the queue is replayed through the gates it was taken at
  # (`replay_phase_queue/3`), so a phase the replay starts queues the rest
  # again. Queued DATA is not acknowledged to the holder, whose receive
  # window for the stream bounds the queue as it bounds a slow client's; a
  # bridge translator is paused past `@bridge_pause_high_water` as for its
  # send queue. With `@max_pending_phases` phases pending, a phase runs as
  # it did before, in a task the loop waits for (`PhaseTask.phase/3`), once
  # what other streams have ready for the client is written.
  #
  # The request side's phases before the upstream is dialled go the same
  # way: the rules again on a held body (`apply_pipelines_to_held_stream/5`),
  # a held body's steps (`rewrite_held_request_body/5`) and On error for a
  # dial that failed (`refuse_holder_open/7`). Their client has sent its
  # whole request, or what it still sends goes nowhere, so nothing of the
  # client's queues behind them. The rules on a body that cannot be held
  # run in the decision's own task (`decide_stream/5`). The loop still
  # waits for the rules on a body that went over its hold while the client
  # sends it (`apply_pipelines_to_held_stream/4`).
  #
  # `opts`: `settle:`, how the task's result is answered when not as
  # `PhaseTask.settle/3` answers it (a request pass answers as a decision
  # does, `settle_request_pass/4`); `ends_upstream?: true` for a phase an
  # upstream's end started (On error after a bridge failure), whose
  # translator exits while it runs (`warn_if_translator_still_referenced/2`).
  defp start_phase(state, sid, exchange, label, phase, continue, opts \\ []) do
    settle = Keyword.get(opts, :settle, &PhaseTask.settle(&1, exchange, label))

    with true <- Map.has_key?(state.streams, sid),
         true <- map_size(state.phase_monitors) < @max_pending_phases,
         {:ok, task} <- PhaseTask.start(phase) do
      timer =
        Process.send_after(self(), {:pipeline_task, task.token, :bound}, PhaseTask.bound_ms())

      pending = %{
        task: task,
        timer: timer,
        label: label,
        settle: settle,
        continue: continue,
        ends_upstream?: Keyword.get(opts, :ends_upstream?, false),
        queue: [],
        bytes: 0
      }

      %{
        state
        | streams: Map.update!(state.streams, sid, &Map.put(&1, :pending_phase, pending)),
          phase_tasks: Map.put(state.phase_tasks, task.token, sid),
          phase_monitors: Map.put(state.phase_monitors, task.monitor, sid)
      }
    else
      false ->
        state = write_corked(state)
        continue.(state, settle.(PhaseTask.run(phase, label)))

      {:error, reason} ->
        Logger.error(
          "[H2HolderCodec] could not start a task for #{label}: #{inspect(reason)}; " <>
            "waiting for it in the loop"
        )

        state = write_corked(state)
        continue.(state, settle.(PhaseTask.run(phase, label)))
    end
  end

  # The task answered, or its bound passed (the timer's `:bound`): the
  # task is stopped then and the stream answered as for a phase that timed
  # out. A token no stream waits on is a phase whose stream went first: its
  # task was stopped and its answer is dropped.
  defp phase_answered(state, token, result) do
    case Map.fetch(state.phase_tasks, token) do
      {:ok, sid} when result == :bound ->
        %{task: task, label: label} = Map.fetch!(state.streams, sid).pending_phase
        PhaseTask.stop(task)
        PhaseTask.log_bound(label, PhaseTask.bound_ms())
        settle_phase(state, sid, :bound)

      {:ok, sid} ->
        settle_phase(state, sid, result)

      :error ->
        state
    end
  end

  # The task died before it answered: a step's timeout killed it
  # (`Pipelines.StepWatchdog`), or it crashed; `PhaseTask.settle/3` says
  # which.
  defp phase_down(state, monitor, pid, reason),
    do: settle_phase(state, Map.fetch!(state.phase_monitors, monitor), {:died, pid, reason})

  defp settle_phase(state, sid, result) do
    entry = Map.fetch!(state.streams, sid)
    {pending, entry} = Map.pop!(entry, :pending_phase)
    state = forget_phase_task(%{state | streams: Map.put(state.streams, sid, entry)}, pending)
    state = pending.continue.(state, pending.settle.(result))
    replay_phase_queue(state, sid, pending)
  end

  defp forget_phase_task(state, %{task: task, timer: timer}) do
    Process.cancel_timer(timer)
    Process.demonitor(task.monitor, [:flush])

    %{
      state
      | phase_tasks: Map.delete(state.phase_tasks, task.token),
        phase_monitors: Map.delete(state.phase_monitors, task.monitor)
    }
  end

  # A stream released while its phase is pending: the task is stopped and
  # its answer, if one came, dropped. What queued goes with the stream; the
  # holder's unacknowledged bytes go with its reset. The connection's
  # teardown stops it without the state, which it clears whole.
  defp stop_pending_phase(state, %{pending_phase: pending}) do
    PhaseTask.stop(pending.task)
    forget_phase_task(state, pending)
  end

  defp stop_pending_phase(state, _entry), do: state

  defp stop_pending_phase(%{pending_phase: %{task: task, timer: timer}}) do
    Process.cancel_timer(timer)
    PhaseTask.stop(task)
  end

  defp stop_pending_phase(_entry), do: :ok

  # `item` behind the stream's pending phase, `bytes` of response body in
  # it: `{:queued, state}`, or `:go` when no phase is pending.
  defp queue_behind_phase(state, sid, item, bytes) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{pending_phase: pending} = entry} ->
        pending = %{pending | queue: [item | pending.queue], bytes: pending.bytes + bytes}
        state = %{state | streams: Map.put(state.streams, sid, %{entry | pending_phase: pending})}
        {:queued, signal_phase_flow(state, sid)}

      _none ->
        :go
    end
  end

  # `fun` once the stream's pending phase has gone on, or now when none is
  # pending: what follows a phase on the waiting path (the trailers after a
  # buffered body's steps).
  defp after_phase(state, sid, fun) do
    case queue_behind_phase(state, sid, {:then, fun}, 0) do
      {:queued, state} -> state
      :go -> fun.(state)
    end
  end

  defp replay_phase_queue(state, sid, %{queue: queue}) do
    state =
      queue
      |> Enum.reverse()
      |> Enum.reduce(state, fn item, state ->
        if Map.has_key?(state.streams, sid), do: replay_queued(state, sid, item), else: state
      end)

    signal_phase_flow(state, sid)
  end

  defp replay_queued(state, _sid, {:holder, ref, event}),
    do: handle_holder_stream_event(state, ref, event)

  defp replay_queued(state, _sid, {:translator, ref, event}),
    do: handle_translator_event(state, ref, event)

  defp replay_queued(state, sid, {:inbound, event}), do: dispatch_to_inbound(state, sid, event)
  defp replay_queued(state, _sid, {:then, fun}), do: fun.(state)

  # A bridge stream's translator, paused or resumed on what waits for the
  # client: its send queue and what queued behind a pending phase.
  defp signal_phase_flow(state, sid) do
    case Map.fetch(state.streams, sid) do
      {:ok, entry} ->
        queued =
          Map.get(state.pending_send_bytes, sid, 0) +
            get_in(entry, [Access.key(:pending_phase, %{}), Access.key(:bytes, 0)])

        maybe_signal_bridge_flow(state, sid, queued)

      :error ->
        state
    end
  end

  # The response side of an upstream event, which queues behind a pending
  # phase; the request side's acknowledgements and flow signals go on.
  defp response_event?({:data_sent, _nbytes}), do: false
  defp response_event?({:ack_recv, _nbytes}), do: false
  defp response_event?({:upstream_key_exchange, _value}), do: false
  defp response_event?(event) when event in [:flow_paused, :flow_resumed], do: false
  defp response_event?(_event), do: true

  defp event_bytes({:data, bytes, _end_stream?}), do: byte_size(bytes)
  defp event_bytes({:response_data, bytes, _end_stream?}), do: byte_size(bytes)
  defp event_bytes(_event), do: 0

  ## ── the pending decision ──────────────────────────────────────────────
  #
  # The stream's entry while its decision runs in a task: `handle: nil`,
  # so a client reset releases it as a mock's is released; `claimed?:
  # false`, no stream-budget claim yet; `rec`, the request's head and ids
  # (`pending_recording/3`), so a stream released before the decision (a
  # reset, a body that contradicts its length, the decision's bound) still
  # records a row, as every released stream does (the task's outcome is
  # ignored by its token then). `pending_decision` holds the task, the frame the decision
  # was built from and the DATA, trailers and stream window credits that
  # arrived meanwhile, in reverse, with the bytes the stream's window is
  # withheld for.

  defp pending_decisions(state) do
    Enum.count(state.streams, fn
      {_sid, %{pending_decision: pending}} -> not is_map_key(pending, :resume)
      _other -> false
    end)
  end

  # A test's own settings-cache and engine instances, and the log metadata
  # the lines of this connection carry, for a task of this stream.
  defp task_context do
    {SettingsCache.instance_pdict_entries() ++ PipelineHook.decision_pdict_entries(),
     Logger.metadata()}
  end

  defp enter_task_context({pdict, metadata}) do
    PhaseTask.roomy_heap()
    Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)
    Logger.metadata(metadata)
  end

  # The wall-clock bound on one decision (`PhaseTask.bound_ms/0`): the
  # longest timeout a step may set with a margin, unless the installation
  # sets one. A step's own `timeout_ms` and the pipeline's deadline bound
  # the steps within it, and the watchdog stops a step at its time left
  # (`Pipelines.StepWatchdog`): the bound is the net under both.
  defp decision_bound_ms, do: PhaseTask.bound_ms()

  defp start_decision(state, sid, decoded, end_stream?, arrival, request, opts) do
    tenant_id = state.tenant_id
    token = make_ref()
    codec = self()
    context = task_context()

    limit_check = Map.get(arrival, :client_limit_check)
    reserve = dial_reservation(state, sid, decoded, arrival)

    # A deferred client limits check first (`limited_stream/6`): a refused
    # stream runs no pipeline.
    decide = fn ->
      enter_task_context(context)

      outcome =
        case limit_check && ClientLimits.check_deferred(limit_check) do
          nil ->
            request |> decide_stream(tenant_id, end_stream?, opts, decoded) |> reserve.()

          {:refuse, _reason, _retry_ms, _fields} = refused ->
            {:client_limits, refused}

          admitted ->
            {:client_limits, admitted,
             decide_stream(request, tenant_id, end_stream?, opts, decoded)}
        end

      send(codec, {:pipeline_decision, sid, token, outcome})
    end

    case Task.Supervisor.start_child(PhaseTask.supervisor(), decide) do
      {:ok, pid} ->
        timer = Process.send_after(self(), {:decision_timeout, sid, token}, decision_bound_ms())
        monitor = Process.monitor(pid)

        entry = %{
          handle: nil,
          ref: nil,
          claimed?: false,
          mock_served?: false,
          deferred?: false,
          rec: pending_recording(state, decoded, arrival),
          metadata: nil,
          spy_info: nil,
          pending_decision: %{
            token: token,
            pid: pid,
            timer: timer,
            monitor: monitor,
            decoded: decoded,
            end_stream?: end_stream?,
            arrival: arrival,
            queue: [],
            bytes: 0
          }
        }

        %{
          state
          | streams: Map.put(state.streams, sid, entry),
            decision_monitors: Map.put(state.decision_monitors, monitor, sid)
        }

      {:error, reason} ->
        Logger.error(
          "[H2HolderCodec] could not start the pipeline decision of stream #{sid}: " <>
            inspect(reason) <> "; deciding inline"
        )

        decide_inline(state, sid, decoded, end_stream?, arrival)
    end
  end

  # For the task that decided a simulated stream: waits there while the
  # highest rate of the host the stream is going to is reached, and keeps the
  # place for the dial (`Simulated.reserve/5`), which is made in the loop. A
  # function of the task's outcome, which it answers unchanged.
  defp dial_reservation(state, sid, decoded, %{auth_info: %{simulation: %{answer: :real}}} = meta) do
    # What the target is read from, without the connection's other streams.
    target_state = %{
      state
      | streams: %{},
        pending_meta: %{sid => %{empty_pending_meta() | original_decoded: decoded}}
    }

    fn outcome ->
      headers =
        case outcome do
          {:transformed, headers, _metadata} -> headers
          {:body_unread, {:transformed, headers, _metadata}} -> headers
          _unchanged -> decoded
        end

      with true <- outcome != :read_body and not answered?(outcome),
           {:ok, host, port, _scheme} <- upstream_target(target_state, sid, headers) do
        method = find_pseudo(headers, ":method")
        Simulated.reserve(meta.auth_info, meta.record_id, method, host, port)
      end

      outcome
    end
  end

  defp dial_reservation(_state, _sid, _decoded, _meta), do: & &1

  # A pipeline answered it, so nothing is dialled.
  defp answered?({:body_unread, outcome}), do: answered?(outcome)

  defp answered?({:transformed, _headers, metadata}),
    do: LocalAnswer.request_stop(metadata) != nil

  defp answered?({:unchanged, metadata}), do: LocalAnswer.request_stop(metadata) != nil

  # What a stream released while its decision is pending records: the
  # request's head and ids, as a holder's recording starts. Nothing of a
  # queued body is captured; the entry the decision makes opens a recording
  # of its own under the same id, and this one is dropped with the entry.
  defp pending_recording(state, decoded, arrival) do
    Recording.start_stream(
      request_headers: decoded,
      record_id: arrival.record_id,
      dropped_request_headers: Map.get(arrival, :dropped_forwarding),
      trace_id: Map.get(arrival, :trace_id),
      url: build_request_url_from_headers(decoded, state.upstream_scheme),
      on_overflow: :truncate,
      threshold: BodyStorage.inline_threshold(),
      record_exchange: recording(state),
      tenant_id: state.tenant_id,
      request_content_type: h2_header_value(decoded, "content-type"),
      started_at: arrival.arrived_at,
      started_mono: arrival.arrived_mono
    )
  end

  # The task answered. A token that is not the entry's is a decision of a
  # stream already released (reset, or timed out): nothing to continue.
  defp decision_result(state, sid, token, outcome) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{pending_decision: %{token: ^token} = pending}} ->
        settle_decision(state, sid, pending, outcome)

      _stale ->
        state
    end
  end

  # The decision task checked the stream's client limits first
  # (`start_decision/5`): refused, it is answered 429 as the inline check
  # answers, and what arrived meanwhile finds the stream gone; admitted,
  # it carries the fields on and settles as any decision.
  defp settle_decision(state, sid, pending, {:client_limits, refused}) do
    state = forget_pending_decision(state, pending)
    state = %{state | streams: Map.delete(state.streams, sid)}
    arrival = Map.delete(pending.arrival, :client_limit_check)

    state
    |> client_limited(sid, pending.decoded, pending.end_stream?, arrival, refused, fn
      state, _sid, _decoded, _end_stream?, _arrival -> state
    end)
    |> replay_pending(sid, pending)
  end

  defp settle_decision(state, sid, pending, {:client_limits, admitted, outcome}) do
    arrival =
      state
      |> limit_fields(Map.delete(pending.arrival, :client_limit_check), admitted)

    settle_decision(state, sid, %{pending | arrival: arrival}, outcome)
  end

  # The decision is in: the stream goes on where the inline path went on,
  # and what arrived meanwhile is replayed.
  defp settle_decision(state, sid, pending, outcome) do
    state = forget_pending_decision(state, pending)
    state = %{state | streams: Map.delete(state.streams, sid)}

    state =
      continue_decided(
        state,
        sid,
        pending.decoded,
        pending.end_stream?,
        pending.arrival,
        outcome
      )

    replay_pending(state, sid, pending)
  end

  # The decision task died before it answered. A step's timeout killed it
  # (`Pipelines.StepWatchdog`, `PipelineHook.stopped_decision/2`): the
  # stream is answered as a decision that failed closed naming the step,
  # through the paths an answering decision takes, so the answer is
  # recorded as a pipeline's. Any other death (the VM's heap kill, an
  # exit from outside) is a decision that could not be made: logged, and
  # the stream answered 502 the same way.
  defp decision_down(state, monitor, pid, reason) do
    {sid, monitors} = Map.pop(state.decision_monitors, monitor)
    state = %{state | decision_monitors: monitors}

    case sid && Map.fetch(state.streams, sid) do
      # A mock's task: the stream goes on as for a mock that raised.
      {:ok, %{pending_decision: %{pid: ^pid, resume: _resume} = pending}} ->
        Logger.error(
          "[H2HolderCodec] the mock of stream #{sid} exited: " <>
            "#{inspect(reason, limit: 10)}; going on without it"
        )

        mock_executed(state, sid, pending.token, :no_mock)

      {:ok, %{pending_decision: %{pid: ^pid} = pending}} ->
        ids = stream_ids(pending.arrival)
        request = pipeline_request_for(state, pending.decoded, pending.end_stream?, ids)

        tracked =
          case PipelineHook.stopped_decision(pid, request) do
            {:ok, tracked} ->
              tracked

            :none ->
              Logger.error(
                "[H2HolderCodec] the pipeline decision of stream #{sid} (exchange " <>
                  "#{pending.arrival.record_id}) exited: #{inspect(reason, limit: 10)}; " <>
                  "answering 500"
              )

              PipelineHook.decision_failed(
                request,
                "crashed",
                "the pipeline decision process exited: #{inspect(reason, limit: 5)}"
              )
          end

        outcome = pipeline_outcome({:unchanged, tracked, []}, pending.decoded, request)
        settle_decision(state, sid, pending, outcome)

      _released ->
        state
    end
  end

  # The pending decision's timer and monitor, done with.
  defp forget_pending_decision(state, %{timer: timer, monitor: monitor}) do
    Process.cancel_timer(timer)
    Process.demonitor(monitor, [:flush])
    %{state | decision_monitors: Map.delete(state.decision_monitors, monitor)}
  end

  # The decision ran past its bound: the task is killed, the stream answered
  # 504 and released, recording the request with the failure.
  defp decision_timeout(state, sid, token) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{pending_decision: %{token: ^token} = pending}} ->
        Process.exit(pending.pid, :kill)

        Logger.error(
          "[H2HolderCodec] the pipeline decision of stream #{sid} (exchange " <>
            "#{pending.arrival.record_id}) ran past #{decision_bound_ms()}ms and was " <>
            "stopped; answering 504"
        )

        state = forget_pending_decision(state, pending)
        body = "the pipelines did not decide the request in time\r\n"
        state = send_bridge_refused(state, sid, 504, body)

        state =
          if MapSet.member?(state.inbound_done_sids, sid),
            do: state,
            else: send_inbound_rst(state, sid, @h2_no_error)

        release_stream(state, sid, termination: {:proxy_error, :pipeline_failed})

      _stale ->
        state
    end
  end

  # What arrived for the stream while its decision was pending, in order,
  # through the paths a fresh frame takes once the entry the decision made
  # is in place (`dispatch_inbound_data/4`; the trailers as
  # `handle_inbound_trailers/4` routes them). The stream's window credit
  # was withheld for the queued bytes (`credit_tracked_data_flow/5`): a
  # stream that credits as its upstream consumes (a holder, a streamed
  # request to one) gets it back that way, since replaying through its arm
  # holds the bytes again; any other is credited now. A stream the
  # decision ended (an answer, a refusal) takes nothing more: the bytes
  # were credited to the connection on receipt, and the stream is gone.
  defp replay_pending(state, sid, pending) do
    case Map.fetch(state.streams, sid) do
      # The decision led to a mock that waits: what queued for the one
      # queues on for the other, its window credit still owed.
      {:ok, %{pending_decision: %{queue: queue, bytes: bytes} = waiting} = entry} ->
        waiting = %{waiting | queue: queue ++ pending.queue, bytes: bytes + pending.bytes}
        credit = Map.get(pending, :window_credit, 0)

        if credit > 0 do
          queue_pending_window(state, sid, %{entry | pending_decision: waiting}, credit)
        else
          %{state | streams: Map.put(state.streams, sid, %{entry | pending_decision: waiting})}
        end

      _other ->
        replay_queue(state, sid, pending)
    end
  end

  defp replay_queue(state, sid, pending) do
    state = credit_pending_bytes(state, sid, pending.bytes)

    # The send window first, as one frame: the increments the client sent
    # while the decision ran (`queue_pending_window/4`).
    state =
      case Map.get(pending, :window_credit, 0) do
        0 ->
          state

        credit ->
          if Map.has_key?(state.streams, sid),
            do: handle_inbound_frame({:window_update, sid, credit}, state),
            else: state
      end

    Enum.reduce_while(Enum.reverse(pending.queue), state, fn item, state ->
      if state.open? and Map.has_key?(state.streams, sid),
        do: {:cont, replay_item(state, sid, item)},
        else: {:halt, state}
    end)
  end

  defp replay_item(state, sid, {:data, payload, end_stream?}) do
    state
    |> dispatch_inbound_data(sid, end_stream?, payload)
    |> mark_inbound_done(sid, end_stream?)
  end

  defp replay_item(state, sid, {:trailers, decoded}) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{deferred?: true}} -> dispatch_deferred_end_stream(state, sid, decoded)
      {:ok, entry} -> forward_inbound_trailers(state, sid, entry, decoded)
      :error -> state
    end
  end

  defp apply_stream_window_update(state, sid, increment) do
    case H2FlowControl.apply_window_update(state.flow, sid, increment) do
      {:ok, new_flow} ->
        drain_pending_for_stream(%{state | flow: new_flow}, sid)

      {:error, reason} ->
        # RFC 7540 §6.9.1: a bad stream-level WINDOW_UPDATE is a STREAM error —
        # RST_STREAM(FLOW_CONTROL_ERROR) + release rather than swallowing it.
        Logger.warning(
          "[H2HolderCodec] stream #{sid} WINDOW_UPDATE error: #{inspect(reason)}; RST_STREAM(FLOW_CONTROL_ERROR)"
        )

        state = send_inbound_rst(state, sid, @h2_flow_control_error)
        # The upstream half may still be open mid-response — reset the
        # holder stream (slot + unacked-recv credit) or kill the bridge
        # translator (H1 worker checkout) before dropping the entry.
        state = abort_upstream_side(state, sid, h2_cancel())
        release_stream(state, sid, termination: {:proxy_refused, :protocol_error})
    end
  end

  defp credit_pending_bytes(state, _sid, 0), do: state

  defp credit_pending_bytes(state, sid, bytes) do
    case Map.fetch(state.streams, sid) do
      {:ok, entry} ->
        if credits_as_consumed?(entry) do
          state
        else
          state = %{state | flow: H2FlowControl.credit_held(state.flow, sid, bytes)}
          maybe_send_window_update(state, sid)
        end

      :error ->
        state
    end
  end

  # A holder stream, or a streamed request to one, credits the stream as
  # the holder sends (`{:data_sent, n}`), holding each byte it forwards
  # (`hold_stream_credit/2`); a bridge is credited as its translator acks,
  # which is clamped to what was recorded unacked, so its queued bytes are
  # credited here.
  defp credits_as_consumed?(entry) do
    is_nil(Map.get(entry, :bridge_translator)) and
      (forwards_to_holder?(entry) or Map.has_key?(entry, :request_filters))
  end

  # A DATA frame for a stream whose decision is pending: queued, with its
  # bytes; the window credit for them waits (`credit_tracked_data_flow/5`).
  defp handle_pending_data(state, sid, entry, payload, end_stream?) do
    pending = entry.pending_decision

    pending = %{
      pending
      | queue: [{:data, payload, end_stream?} | pending.queue],
        bytes: pending.bytes + byte_size(payload)
    }

    %{state | streams: Map.put(state.streams, sid, %{entry | pending_decision: pending})}
  end

  # A WINDOW_UPDATE for a stream whose decision is pending: its increment is
  # added to the one credit the stream is given when the decision promotes
  # it (`replay_queue/3`). Each frame used to queue an entry of its own, and
  # nothing counted them: a client sending WINDOW_UPDATE(+1) without end on
  # a stream whose decision took its time grew the queue by one cell a frame.
  # A credit that could never fit a window (RFC 9113 §6.9.1) is the
  # stream's FLOW_CONTROL_ERROR now, as it would be when applied.
  defp queue_pending_window(state, sid, entry, increment) do
    pending = entry.pending_decision
    credit = Map.get(pending, :window_credit, 0) + increment

    if credit > @max_flow_window do
      Logger.warning(
        "[H2HolderCodec] stream #{sid} WINDOW_UPDATE credit #{credit} past 2^31-1 while its " <>
          "decision is pending; RST_STREAM(FLOW_CONTROL_ERROR)"
      )

      state
      |> send_inbound_rst(sid, @h2_flow_control_error)
      |> release_stream(sid, termination: {:proxy_refused, :protocol_error})
    else
      pending = Map.put(pending, :window_credit, credit)
      %{state | streams: Map.put(state.streams, sid, %{entry | pending_decision: pending})}
    end
  end

  defp queue_pending_trailers(state, sid, entry, decoded) do
    pending = entry.pending_decision
    pending = %{pending | queue: [{:trailers, decoded} | pending.queue]}
    %{state | streams: Map.put(state.streams, sid, %{entry | pending_decision: pending})}
  end

  # The task of a stream released before it answered: killed, its timer
  # cancelled and its monitor dropped; a late answer is ignored by its
  # token. The connection's teardown (`cleanup_streams/2`) kills without
  # the state, which it clears whole. A mock's task killed in its queue or
  # under a slot gives the slot back through `MockConcurrency`'s monitor.
  # The pipeline answer a switched mock was going to replace is given up
  # with it, as `serve_mock_over_pipeline/6` would have.
  defp stop_pending_decision(state, %{pending_decision: pending}) do
    state = forget_pending_decision(state, pending)
    Process.exit(pending.pid, :kill)
    release_switched_answer(pending)
    state
  end

  defp stop_pending_decision(state, _entry), do: state

  defp stop_pending_decision(%{
         pending_decision: %{pid: pid, timer: timer, monitor: monitor} = pending
       }) do
    Process.cancel_timer(timer)
    Process.demonitor(monitor, [:flush])
    Process.exit(pid, :kill)
    release_switched_answer(pending)
  end

  defp stop_pending_decision(_entry), do: :ok

  defp release_switched_answer(%{resume: {:switched, _end_stream?, stop, _held}}),
    do: LocalAnswer.release(stop)

  defp release_switched_answer(_pending), do: :ok

  ## ── the mock that waits ───────────────────────────────────────────────
  #
  # A mock's delay, the queue of its concurrency limit and its response
  # script wait or run in `TestExecutor`, and this process serves every
  # stream of the connection: inline, a 500 ms mock held the others, their
  # WINDOW_UPDATEs and PINGs behind it. So a mock that can wait
  # (`TestHook.mock_waits?/1`) executes in a task, the stream tracked as for
  # a pending decision (its DATA, trailers and window credits queue), and
  # continues where the inline path did when the task answers. Every other
  # test executes inline: a task per request costs more than it does.
  #
  # `resume` says where: `{:head, end_stream?}`, matched on the request's
  # head; `{:held, trailers, body_received_mono}`, a stream held for its
  # body, which keeps its entry, budget claim included, through the wait;
  # `{:switched, end_stream?, stop, held}`, in place of a pipeline's answer.
  # The tasks are bounded by the connection's MAX_CONCURRENT_STREAMS, which
  # a client that keeps to it never reaches; past it a mock executes inline,
  # as it did. They do not count against `@max_pending_decisions`, so a
  # mock's queue cannot push decisions inline.

  defp mock_waits?({test, _match_info, _request, _record_id, _lookup_us}),
    do: TestHook.mock_waits?(test)

  defp mock_waits?(:no_match), do: false

  defp mock_execution_bound_ms(test) do
    Alternera.ScopedEnv.get(:mock_execution_bound_ms, @mock_execution_bound_ms) +
      (Map.get(test, :response_delay_ms) || 0)
  end

  # A decision, a mock or a response-side phase in a task of its own.
  defp tasks_pending?(state),
    do: map_size(state.decision_monitors) > 0 or map_size(state.phase_monitors) > 0

  # A stream bridged to an HTTP/1.1 upstream that has no response head yet.
  # Its translator sends this process nothing until then.
  defp bridge_head_pending?(state) do
    Enum.any?(state.streams, fn
      {_sid, %{bridge_translator: translator} = entry} when not is_nil(translator) ->
        not Map.get(entry, :head_sent?, false)

      _other ->
        false
    end)
  end

  defp awaiting_mocks(state) do
    Enum.count(state.streams, fn
      {_sid, %{pending_decision: %{resume: _resume}}} -> true
      _other -> false
    end)
  end

  defp await_mock(state, sid, decoded, matched, resume) do
    if awaiting_mocks(state) < state.inbound_max_streams do
      start_mock_task(state, sid, decoded, matched, resume)
    else
      resume_mock(state, sid, decoded, resume, execute_matched_test(state, matched))
    end
  end

  defp start_mock_task(state, sid, decoded, matched, resume) do
    token = make_ref()
    codec = self()
    context = task_context()
    tenant = Map.take(state, [:tenant_id])

    execute = fn ->
      enter_task_context(context)
      send(codec, {:mock_executed, sid, token, execute_matched_test(tenant, matched)})
    end

    case Task.Supervisor.start_child(PhaseTask.supervisor(), execute) do
      {:ok, pid} ->
        bound_ms = mock_execution_bound_ms(elem(matched, 0))
        timer = Process.send_after(self(), {:mock_overdue, sid, token}, bound_ms)
        monitor = Process.monitor(pid)

        pending = %{
          token: token,
          pid: pid,
          timer: timer,
          monitor: monitor,
          bound_ms: bound_ms,
          decoded: decoded,
          resume: resume,
          queue: [],
          bytes: 0
        }

        entry = mock_wait_entry(state, sid, decoded, resume)
        entry = Map.put(entry, :pending_decision, pending)

        %{
          state
          | streams: Map.put(state.streams, sid, entry),
            decision_monitors: Map.put(state.decision_monitors, monitor, sid)
        }

      {:error, reason} ->
        Logger.error(
          "[H2HolderCodec] could not start the mock of stream #{sid}: " <>
            inspect(reason) <> "; executing inline"
        )

        resume_mock(state, sid, decoded, resume, execute_matched_test(state, matched))
    end
  end

  defp mock_wait_entry(state, sid, _decoded, {:held, _trailers, _mono}),
    do: Map.fetch!(state.streams, sid)

  defp mock_wait_entry(state, sid, decoded, _resume) do
    pending = pending_meta_for(state, sid)

    %{
      handle: nil,
      ref: nil,
      claimed?: false,
      mock_served?: false,
      deferred?: false,
      rec: pending_recording(state, pending.original_decoded || decoded, pending),
      metadata: pending.metadata,
      spy_info: nil
    }
  end

  # The task answered. A token that is not the entry's is a mock of a stream
  # already released: its answer goes nowhere.
  defp mock_executed(state, sid, token, outcome) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{pending_decision: %{token: ^token} = pending} = entry} ->
        state = forget_pending_decision(state, pending)
        state = leave_mock_wait(state, sid, entry, pending.resume)
        state = resume_mock(state, sid, pending.decoded, pending.resume, outcome)
        replay_pending(state, sid, pending)

      _stale ->
        state
    end
  end

  # The task ran past every wait it can have: the stream goes on as for a
  # mock that raised (`run_executor/4`) rather than hanging. A task that
  # died is noticed sooner, by its `:DOWN` (`decision_down/4`).
  defp mock_overdue(state, sid, token) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{pending_decision: %{token: ^token} = pending}} ->
        Process.exit(pending.pid, :kill)

        Logger.error(
          "[H2HolderCodec] the mock of stream #{sid} ran past " <>
            "#{pending.bound_ms}ms and was stopped; going on without it"
        )

        mock_executed(state, sid, token, :no_mock)

      _stale ->
        state
    end
  end

  defp leave_mock_wait(state, sid, entry, {:held, _trailers, _mono}) do
    %{state | streams: Map.put(state.streams, sid, Map.delete(entry, :pending_decision))}
  end

  defp leave_mock_wait(state, sid, _entry, _resume),
    do: %{state | streams: Map.delete(state.streams, sid)}

  defp resume_mock(state, sid, decoded, {:head, end_stream?}, outcome),
    do: continue_executed(state, sid, decoded, end_stream?, outcome)

  defp resume_mock(state, sid, _decoded, {:held, trailers, body_received_mono}, outcome) do
    entry = Map.fetch!(state.streams, sid)
    continue_held(state, sid, entry, outcome, trailers, body_received_mono)
  end

  defp resume_mock(state, sid, decoded, {:switched, end_stream?, stop, held}, outcome),
    do: continue_switched(state, sid, decoded, end_stream?, stop, held, outcome)

  # A rule's body condition decides. Hold the stream for its body when it can
  # be held, and apply the rules at END_STREAM (`dispatch_deferred_end_stream/3`);
  # nothing is matched or dialled before then. A body that cannot be held (no
  # `content-length`, over the cap, a coding the buffer cannot decode) is not
  # read: the rules are applied with body conditions failing, and the stream
  # carries on as one whose body was never wanted, tests included.
  #
  # The rules for a body that is not read run where the decision ran, in its
  # task (`decide_stream/5`); they run here only for a decision made inline
  # or a cap that changed in between.
  defp dispatch_pipelines_body(state, sid, decoded) do
    cap = TestHook.cap_bytes(state.tenant_id)

    if body_holdable?(decoded, cap) do
      defer_phase_b(state, sid, decoded, cap, :pipelines)
    else
      outcome = pipelines_with_body(state, decoded, false, :unavailable, stream_ids(state, sid))
      dispatch_body_unread(state, sid, decoded, outcome)
    end
  end

  defp body_holdable?(decoded, cap),
    do: body_deferrable?(decoded, false, cap) and request_encoding(decoded) != :unsupported

  # The rules for a stream whose body is not read (body conditions fail)
  # came back with `outcome`: it updates the rule meta stashed at HEADERS
  # time, and the stream goes on with the headers it leaves.
  defp dispatch_body_unread(state, sid, decoded, outcome) do
    emit_body_match_skipped(state, decoded, TestHook.cap_bytes(state.tenant_id))
    {headers, state} = put_pipeline_outcome(state, sid, decoded, outcome)
    pending = pending_meta_for(state, sid)

    case LocalAnswer.request_stop(pending.metadata) do
      nil ->
        {match, lookup_us, mode} =
          match_without_body(state, headers, pending.original_decoded, pending.record_id)

        state = add_test_matching(state, sid, lookup_us, mode)
        dispatch_match(state, sid, headers, false, match)

      stop ->
        serve_pipeline_answer(state, sid, headers, false, stop)
    end
  end

  defp put_pipeline_outcome(state, sid, decoded, outcome) do
    {headers, metadata} =
      case outcome do
        {:transformed, new_decoded, metadata} -> {new_decoded, metadata}
        {:unchanged, metadata} -> {decoded, metadata}
      end

    # Merged, not replaced: what the stream learnt while its body was read
    # (the test lookups' time) stays; the engine's outcome is the body's.
    entry = pending_meta_for(state, sid)
    entry = %{entry | metadata: ExchangeMetadata.merge(entry.metadata, metadata)}
    {headers, %{state | pending_meta: Map.put(state.pending_meta, sid, entry)}}
  end

  defp dispatch_after_pipelines(state, sid, decoded, end_stream?) do
    case LocalAnswer.request_stop(pending_meta_for(state, sid).metadata) do
      nil -> dispatch_after_pipelines_unanswered(state, sid, decoded, end_stream?)
      stop -> serve_pipeline_answer(state, sid, decoded, end_stream?, stop)
    end
  end

  defp dispatch_after_pipelines_unanswered(state, sid, decoded, end_stream?) do
    # Mock/spy matching runs against the client's pre-rule identity (stashed by
    # `stash_pending_meta/5` just above); the rewritten `decoded` still
    # drives upstream forwarding.
    %{original_decoded: original_decoded, record_id: record_id} = pending_meta_for(state, sid)

    # Auto-mock CREATE/UPDATE/DELETE requests must reach upstream so the
    # post-emit `AutoMockDispatch` hook (in `emit_recording/4`) captures the
    # REAL response — never short-circuit them on an existing mock. Same
    # guard as `H1PoolForwarder.dispatch_after_pipelines/2`; before it, an H2
    # UPDATE that matched its own mock was answered from the mock and the
    # hook re-recorded the mock's stale answer as the upstream's. Checked on
    # the client's ORIGINAL headers, the identity the hook itself keys on.
    #
    # Otherwise match first, on the head (`BodyMatch.decide/3`). The DATA
    # frames haven't arrived yet, so the stream is held until END_STREAM, and
    # the executor re-run against the buffered body, in two cases only:
    #
    #   * `:read_body` — the tenant allows body matching and the body decides
    #     which test matches. Held up to `body_match_max_bytes`.
    #   * the matched test asserts on the REQUEST body. Held up to
    #     `body_inspect_max_bytes`; the match itself already stands.
    #   * the matched mock's response script reads `req.body`. Held up to
    #     `body_match_max_bytes`; the match stands here too.
    #
    # Every other stream is answered or forwarded here, unbuffered.
    {match, lookup_us, mode} =
      if TestHook.mutation?(
           original_decoded || decoded,
           state.reverse,
           stream_auth_info(state, sid),
           state.tenant_id
         ),
         do: {:no_match, 0, nil},
         else: match_before_dispatch(state, decoded, original_decoded, end_stream?, record_id)

    state = add_test_matching(state, sid, lookup_us, mode)

    case match do
      :read_body -> dispatch_body_match(state, sid, decoded, original_decoded, end_stream?)
      match -> dispatch_match(state, sid, decoded, end_stream?, match)
    end
  end

  # The stream's test decision window (`test_matching_time_us`): every test
  # lookup made for it adds its time, and the mode is the last one's. Kept
  # in the stream's pipeline meta, pending and (once held or open) in its
  # stream entry, which the recording reads. A lookup that never ran or
  # raised (nil mode) adds nothing: the stream records as one that never
  # reached matching (nil / `:skipped`).
  defp add_test_matching(state, _sid, _lookup_us, nil), do: state

  defp add_test_matching(state, sid, lookup_us, mode) do
    add = &add_test_matching_to_meta(&1, lookup_us, mode)

    {state, pending?} =
      case Map.fetch(state.pending_meta, sid) do
        {:ok, %{metadata: %{} = meta} = entry} ->
          entry = %{entry | metadata: add.(meta)}

          {%{state | pending_meta: Map.put(state.pending_meta, sid, entry)}, true}

        _ ->
          {state, false}
      end

    case Map.fetch(state.streams, sid) do
      {:ok, %{metadata: %{} = meta} = entry} ->
        %{state | streams: Map.put(state.streams, sid, %{entry | metadata: add.(meta)})}

      _ when pending? ->
        state

      # Neither the pending entry nor the stream carries metadata, so
      # the exchange will record no test-matching time. Say so rather than
      # drop it quietly (the H1 forwarder does the same).
      _ ->
        Logger.debug(
          "[H2HolderCodec] test-matching time (#{lookup_us} µs, #{inspect(mode)}) for " <>
            "stream #{sid} not recorded: no metadata on the pending entry or the stream"
        )

        state
    end
  end

  defp add_test_matching_to_meta(meta, lookup_us, mode) do
    meta
    |> ExchangeMetadata.put(:test_matching_time_us, lookup_us)
    |> ExchangeMetadata.put(:test_matching_mode, mode)
  end

  # A stream matched on its head: `{:matched, test, matched}` or `:no_match`.
  defp dispatch_match(state, sid, decoded, end_stream?, match) do
    case match do
      {:matched, test, matched} ->
        state = watch_mock_answer(state, sid, decoded, test, matched)
        cap = body_capture_cap(state, test, pending_meta_for(state, sid).spy_info)

        if cap != nil and body_deferrable?(decoded, end_stream?, cap) do
          # This test reads a body that hasn't arrived; the deferred path
          # re-runs the executor once it has, against the real bytes. The
          # match was decided on the head, and stays decided on it. A body
          # that cannot be held is not read: an assertion sees the empty
          # placeholder, a response script nil (`MockScript`).
          defer_phase_b(state, sid, decoded, cap, :unavailable)
        else
          dispatch_executed(state, sid, decoded, end_stream?, matched)
        end

      :no_match ->
        dispatch_executed(state, sid, decoded, end_stream?, :no_match)
    end
  end

  # The body decides which test matches. Hold the stream for it when it can
  # be held; otherwise it is not read, the body condition that made this
  # stream a candidate cannot match, and the stream is matched on its head.
  defp dispatch_body_match(state, sid, decoded, original_decoded, end_stream?) do
    cap = TestHook.cap_bytes(state.tenant_id)

    if body_deferrable?(decoded, end_stream?, cap) do
      defer_phase_b(state, sid, decoded, cap, :evaluate)
    else
      emit_body_match_skipped(state, decoded, cap)

      {matched, lookup_us, mode} =
        match_head_without_body(state, decoded, original_decoded, stream_record_id(state, sid))

      state = add_test_matching(state, sid, lookup_us, mode)
      dispatch_executed(state, sid, decoded, end_stream?, matched)
    end
  end

  defp emit_body_match_skipped(state, decoded, cap) do
    {reason, wire_size} =
      case content_length_for(decoded) do
        {:ok, n} -> {:over_cap, n}
        _ -> {:no_content_length, 0}
      end

    :telemetry.execute(
      [:alternera, :streaming, :body_inspection, :skipped],
      %{decoded_size_at_skip: 0, wire_size_at_skip: wire_size},
      %{
        tenant_id: state.tenant_id,
        reason: reason,
        cap_bytes: cap,
        encoding: h2_header_value(decoded, "content-encoding") || "identity"
      }
    )
  end

  # Match only — the execution happens once the deferral question is settled.
  # The resolved test travels with the answer so the non-deferred path FINISHES
  # this match (`TestExecutor.execute_matched/5`) instead of repeating the whole
  # lookup, and a miss here is a miss for the same request the executor would
  # have built, so it short-circuits rather than looking twice.
  #
  # Returns `{match, lookup_us, mode}`: the match, and what the lookups cost
  # and how they were answered, hit or miss, for the stream's
  # `test_matching_time_us` / `test_matching_mode` (`add_test_matching/4`).
  # A nil mode means no lookup ran.
  defp match_before_dispatch(
         %{tenant_id: nil},
         _decoded,
         _original_decoded,
         _end_stream?,
         _exchange_record_id
       ),
       do: {:no_match, 0, nil}

  # `exchange_record_id` is the stream's own (`do_dispatch_new_stream/4`): a
  # mock answered here records under it, and its test execution links to it.
  defp match_before_dispatch(state, decoded, original_decoded, end_stream?, exchange_record_id) do
    pipeline_request =
      state
      |> build_test_request(decoded, <<>>, original_decoded, exchange_record_id)
      |> put_has_body(decoded, end_stream?)

    case TestHook.decide(pipeline_request, state.tenant_id, not end_stream?) do
      {:read_body, lookup_us, mode} ->
        {:read_body, lookup_us, mode}

      {:head, pipeline_request, result, lookup_us, mode} ->
        {head_match_result(result, pipeline_request, exchange_record_id, lookup_us), lookup_us,
         mode}
    end
  rescue
    e ->
      Logger.warning(
        "[H2HolderCodec] test match error: " <> Exception.format(:error, e, __STACKTRACE__)
      )

      {:no_match, 0, nil}
  end

  # The head match of a stream whose body is there but will not be read: body
  # conditions fail.
  defp match_head_without_body(state, decoded, original_decoded, exchange_record_id) do
    case match_without_body(state, decoded, original_decoded, exchange_record_id) do
      {{:matched, _test, matched}, lookup_us, mode} -> {matched, lookup_us, mode}
      {:no_match, lookup_us, mode} -> {:no_match, lookup_us, mode}
    end
  end

  # The same, answered as `match_before_dispatch/4` answers, for a stream that
  # goes through `dispatch_match/5`. An auto-mock mutation the client may
  # send (`AutoMockDispatch.mutation?/4`) never matches.
  defp match_without_body(%{tenant_id: nil}, _decoded, _original_decoded, _exchange_record_id),
    do: {:no_match, 0, nil}

  defp match_without_body(state, decoded, original_decoded, exchange_record_id) do
    if TestHook.mutation?(
         original_decoded || decoded,
         state.reverse,
         record_auth_info(state, exchange_record_id),
         state.tenant_id
       ) do
      {:no_match, 0, nil}
    else
      pipeline_request =
        state
        |> build_test_request(decoded, <<>>, original_decoded, exchange_record_id)
        |> put_has_body(decoded, false)
        |> TestHook.unavailable()

      {result, lookup_us, mode} =
        TestHook.find_match_measured(pipeline_request, state.tenant_id)

      {head_match_result(result, pipeline_request, exchange_record_id, lookup_us), lookup_us,
       mode}
    end
  rescue
    e ->
      Logger.warning(
        "[H2HolderCodec] test match error: " <> Exception.format(:error, e, __STACKTRACE__)
      )

      {:no_match, 0, nil}
  end

  defp head_match_result(result, pipeline_request, exchange_record_id, lookup_us) do
    case result do
      {:ok, test, match_info} ->
        {:matched, test, {test, match_info, pipeline_request, exchange_record_id, lookup_us}}

      {:error, miss} when miss in [:no_match, :no_tests, :no_host_tests] ->
        # Ordinary misses: no test matched, or the tenant/host has none at all.
        :no_match

      {:error, reason} ->
        # A real match failure means mocks/spies silently stopped firing for
        # this tenant on H2 — same reasoning as `H1PoolForwarder`'s W8.19.
        Logger.warning(
          "[H2HolderCodec] TestExecutor mock dispatch failed: #{inspect(reason)} — " <>
            "forwarding without mock"
        )

        :no_match

      _ ->
        :no_match
    end
  end

  defp dispatch_executed(state, sid, decoded, end_stream?, matched) do
    if mock_waits?(matched) do
      await_mock(state, sid, decoded, matched, {:head, end_stream?})
    else
      outcome = execute_matched_test(state, matched)
      continue_executed(state, sid, decoded, end_stream?, outcome)
    end
  end

  defp continue_executed(state, sid, decoded, end_stream?, outcome) do
    case outcome do
      {:mock, mock_response} ->
        test_response = TestHook.create_response(mock_response)
        payload = response_to_mock_payload(test_response)

        serve_mock_stream(
          state,
          sid,
          decoded,
          payload,
          end_stream?,
          mock_test_meta_from(mock_response)
        )

      {:spy, spy_info} ->
        # The verdict headers echo the request's ALTERNERA-TEST-SEQ; the
        # H1 paths read it off the parsed head, here it rides on spy_info.
        spy_info =
          Map.put(spy_info, :request_seq, h2_header_value(decoded, "alternera-test-seq"))

        state = put_spy_info(state, sid, spy_info)
        open_upstream_or_hold(state, sid, decoded, end_stream?)

      :no_mock ->
        open_upstream_or_hold(state, sid, decoded, end_stream?)
    end
  end

  ## ── Request body phase (pipeline steps) ───────────────────────────

  # A rule that fired carries a body transformation for the request. With
  # the tenant's `body_transformations_enabled` on, the stream is held until
  # END_STREAM, up to `body_inspect_max_bytes` (`body_match: :transform`),
  # and `flush_deferred_to_upstream/5` sends the rewritten body. Otherwise
  # the upstream stream opens now, as for any stream.
  defp open_upstream_or_hold(state, sid, decoded, end_stream?) do
    case request_transformations(state, sid) do
      [] ->
        open_upstream_stream(state, sid, decoded, end_stream?)

      # A stream that ends on its HEADERS but declares `content-length: 0`
      # has a body, an empty one (RFC 9110 §8.6): it is held and ended as
      # an empty DATA frame with END_STREAM would be, so its steps run on
      # `""`. Without that header it has no body.
      transformations when end_stream? ->
        if declares_empty_body?(decoded) and
             Alternera.Settings.body_transformations_enabled?(state.tenant_id) do
          state
          |> hold_for_transform(sid, decoded, end_stream?, transformations)
          |> end_empty_hold(sid)
        else
          unheld_or_open(
            state,
            sid,
            decoded,
            end_stream?,
            transformations,
            Unheld.no_body(:request)
          )
        end

      transformations ->
        if Alternera.Settings.body_transformations_enabled?(state.tenant_id) do
          case stream_request(state, sid, decoded, transformations) do
            {:stream, plan} ->
              open_streamed_request(state, sid, decoded, plan)

            {:hold, _reason} ->
              hold_for_transform(state, sid, decoded, end_stream?, transformations)
          end
        else
          unheld = Unheld.transformations_off()
          unheld_or_open(state, sid, decoded, end_stream?, transformations, unheld)
        end
    end
  end

  # A non-zero length on a stream that ended on its HEADERS was refused
  # when it opened (`refuse_bodiless_request/3`); this is the `0` alone.
  defp declares_empty_body?(decoded), do: request_content_length(decoded) == 0

  # The held stream of a request that ended on its HEADERS: fed nothing,
  # with END_STREAM (`handle_deferred_data/5`). A stream not held (the
  # budget refused it) was already dealt with.
  defp end_empty_hold(state, sid) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{deferred?: true, spool: %BodySpool{}} = entry} ->
        handle_deferred_data(state, sid, entry, <<>>, true)

      _ ->
        state
    end
  end

  # Whether the request body streams through its steps to the upstream
  # instead of being held (`BodyRewrite.stream_or_hold/6`).
  defp stream_request(state, sid, decoded, transformations) do
    BodyRewrite.stream_or_hold(
      transformations,
      :request,
      h2_header_value(decoded, "content-encoding"),
      h2_header_value(decoded, "content-type"),
      pending_exchange(state, sid),
      hold: request_hold(state, sid)
    )
  end

  # A request whose body steps all stream: the upstream stream opens now,
  # without a `content-length` (the body's length is not known yet) and with
  # the content type a step set; each DATA payload the client sends then
  # goes through the steps' filters to the upstream (`stream_request_data/5`).
  # Nothing is held. The recording keeps the body as the client sent it and,
  # past it, the body as sent, teed into a spool (`streamed-request`).
  defp open_streamed_request(state, sid, decoded, plan) do
    headers =
      decoded
      |> Enum.reject(fn {name, _value} -> HeaderUtils.lower?(name, "content-length") end)
      |> BodyRewrite.put_content_type(plan.content_type)

    recorded_type = plan.content_type || h2_header_value(decoded, "content-type")

    state =
      state
      |> keep_original_request(sid, decoded, :head)
      |> put_pending_exchange(sid, plan.exchange)
      |> open_upstream_stream(sid, headers, false)

    case Map.get(state.streams, sid) do
      %{} = entry ->
        case PipelineHook.stream_start(plan.filters) do
          {:error, failure} ->
            stream_failed(state, sid, :request, plan, failure)

          {first, filters} ->
            start_streamed_request(
              state,
              sid,
              entry,
              decoded,
              plan,
              recorded_type,
              first,
              filters
            )
        end

      nil ->
        state
    end
  end

  defp start_streamed_request(state, sid, entry, decoded, plan, recorded_type, first, filters) do
    spool =
      if entry.rec,
        do: BodySpool.open(recorded_spool_opts(state, sid, "streamed-request", decoded))

    # The body goes through the steps' filters, not the hot path: a 401 to
    # it is not renewed for.
    state
    |> update_stream_entry(
      sid,
      &(&1
        |> Map.merge(%{
          request_filters: filters,
          request_plan: Map.put(plan, :recorded_type, recorded_type),
          streamed_request_spool: spool
        })
        |> unreplayable())
    )
    |> send_streamed_request_piece(sid, first, false)
  end

  # A streaming step could not go on with the body: the failed step and
  # its error go on the executions, and the termination names who is to
  # blame (`BodyRewrite.record_stream_failure/4`); the runner logged the
  # step's failure as an error.
  #
  # On the request side the upstream is still reading the body, so its
  # stream is cancelled (`abort_upstream_side/3`: `release_stream/3` never
  # touches it). A request body the step cannot read (`{:stream_filter_failed,
  # _}`, the client's fault) is answered 400 while no response head has
  # reached the client, as the H1 door answers it (`H1PoolForwarder`'s
  # `request_failure_status/1`). Otherwise the stream is reset and recorded
  # with that termination (`Termination.classify/1`): what went out cannot
  # be taken back.
  defp stream_failed(state, sid, side, plan, failure) do
    meta = stream_metadata(state, sid)
    {meta, termination} = BodyRewrite.record_stream_failure(meta, side, plan, failure)

    # The runner aborted the failed side's filters where they failed; the
    # release aborts any others still running (`abort_stream_filters/2`).
    filters_key = if side == :request, do: :request_filters, else: :response_filters

    state =
      update_stream_entry(
        state,
        sid,
        &(&1 |> Map.put(:metadata, meta) |> Map.delete(filters_key))
      )

    state = if side == :request, do: abort_upstream_side(state, sid, @h2_cancel), else: state

    if match?({:stream_filter_failed, _}, termination) and not stream_head_sent?(state, sid) do
      Logger.warning(
        "[H2HolderCodec] sid=#{sid}: a streaming step could not go on with the request body: " <>
          "#{failure.error.type}: #{failure.error.message}; answered 400"
      )

      body =
        "Bad request - a pipeline step could not read the request body " <>
          "(#{failure.error.message})\r\n"

      answer_before_head(state, sid, 400, body, termination)
    else
      Logger.warning(
        "[H2HolderCodec] sid=#{sid}: a streaming step could not go on with the #{side} body: " <>
          "#{failure.error.type}: #{failure.error.message}; stream reset"
      )

      state
      |> send_inbound_rst(sid, @h2_internal_error)
      |> release_stream(sid, termination: termination)
    end
  end

  defp stream_head_sent?(state, sid) do
    case Map.fetch(state.streams, sid) do
      {:ok, entry} -> Map.get(entry, :head_sent?, false)
      :error -> true
    end
  end

  # Streamed body filters still on a stream that ends: they never got to
  # their finish (`finish_streamed_request/3` and
  # `finish_streamed_response/4` drop them when they do), so they free what
  # they hold (`Runner.stream_abort/2`).
  defp abort_stream_filters(stream, reason) do
    for key <- [:request_filters, :response_filters],
        filters = Map.get(stream, key),
        is_list(filters),
        do: PipelineHook.stream_abort(filters, reason)

    :ok
  end

  # One DATA payload of a streamed request: recorded as the client sent it,
  # through the filters, to the upstream. The client gets stream credit for
  # what reaches the upstream (`{:data_sent, n}`); what the steps dropped
  # never will, so it is credited now.
  defp stream_request_data(state, sid, entry, payload, end_stream?) do
    case PipelineHook.stream_chunk(entry.request_filters, payload) do
      {:error, failure} ->
        stream_failed(state, sid, :request, entry.request_plan, failure)

      {out, filters} ->
        stream_request_piece(state, sid, entry, payload, end_stream?, {out, filters})
    end
  end

  defp stream_request_piece(state, sid, entry, payload, end_stream?, {out, filters}) do
    sent = min(byte_size(out), byte_size(payload))

    bridge? = bridge_stream?(state, sid)

    entry =
      %{entry | rec: Recording.capture_request_data(entry.rec, payload)}
      |> Map.put(:request_filters, filters)
      |> progress_body_floor(byte_size(payload), end_stream?)
      |> then(&if(bridge?, do: &1, else: hold_stream_credit(&1, sent)))

    state = %{state | streams: Map.put(state.streams, sid, entry)}
    state = credit_dropped(state, sid, byte_size(payload) - sent, bridge?)

    if end_stream?,
      do: finish_streamed_request(state, sid, out),
      else: send_streamed_request_piece(state, sid, out, false)
  end

  # A bridge stream is credited as the translator writes (`{:ack_recv, n}`),
  # a holder stream as the holder sends (`{:data_sent, n}`).
  defp credit_dropped(state, _sid, 0, _bridge?), do: state

  defp credit_dropped(state, sid, bytes, true) do
    state = %{state | flow: H2FlowControl.ack_recv(state.flow, sid, bytes)}
    state |> maybe_send_window_update(0) |> maybe_send_window_update(sid)
  end

  defp credit_dropped(state, sid, bytes, false) do
    state = %{state | flow: H2FlowControl.credit_held(state.flow, sid, bytes)}
    maybe_send_window_update(state, sid)
  end

  defp finish_streamed_request(state, sid, out) do
    entry = Map.fetch!(state.streams, sid)

    case PipelineHook.stream_finish(entry.request_filters) do
      {:error, failure} -> stream_failed(state, sid, :request, entry.request_plan, failure)
      {last, summaries} -> finished_streamed_request(state, sid, entry, out, {last, summaries})
    end
  end

  defp finished_streamed_request(state, sid, entry, out, {last, summaries}) do
    plan = entry.request_plan
    state = send_streamed_request_piece(state, sid, out <> last, true)
    spool = get_in(state.streams, [sid, :streamed_request_spool])
    outcomes = PipelineHook.stream_outcomes(plan.outcomes, summaries)
    body = spool && BodySpool.to_recorded_body(spool)

    update_stream_entry(state, sid, fn entry ->
      metadata = BodyRewrite.record_on(entry.metadata, :request, {:streamed, outcomes})

      {metadata, held} =
        case body do
          {:ok, body, size} ->
            {BodyRewrite.put_rewritten(metadata, :request, body, plan.recorded_type, size),
             hold_body(Map.get(entry, :held_bodies, []), body)}

          _none ->
            {metadata, Map.get(entry, :held_bodies, [])}
        end

      entry
      |> Map.drop([:request_filters, :request_plan, :streamed_request_spool])
      |> Map.merge(%{metadata: metadata, held_bodies: held})
    end)
  end

  # One piece to the upstream (the holder, or the H2→H1 bridge) and into
  # the recording's spool. END_STREAM goes on the last, even when empty.
  defp send_streamed_request_piece(state, sid, <<>>, false),
    do: keep_spool_fresh(state, sid, :streamed_request_spool)

  defp send_streamed_request_piece(state, sid, bytes, end_stream?) do
    case Map.get(state.streams, sid) do
      %{} = entry ->
        case entry do
          %{bridge_translator: translator} when not is_nil(translator) ->
            H2ToH1Translator.feed_body(translator, bytes, end_stream?)

          %{handle: handle} when not is_nil(handle) ->
            :ok = H2ConnectionHolder.send_data_async(handle, bytes, end_stream?)
        end

        spool =
          case {Map.get(entry, :streamed_request_spool), bytes} do
            {%BodySpool{} = spool, bytes} when bytes != <<>> ->
              case BodySpool.feed(spool, bytes) do
                {:ok, spool} -> spool
                {:error, _cause, _recovered} -> nil
              end

            {spool, _bytes} ->
              spool
          end

        update_stream_entry(state, sid, &Map.put(&1, :streamed_request_spool, spool))

      nil ->
        state
    end
  end

  # The request body is held for the steps only when the instance's
  # held-bytes budget takes the claim (`BodyRewrite.claim_hold/2`); the
  # claim rides on the held entry and is released when the body is flushed
  # (`flush_deferred_to_upstream/5`, `flush_deferred_overcap/3`), answered
  # (`serve_held_answer/4`) or the stream goes (`release_stream/3`).
  defp hold_for_transform(state, sid, decoded, end_stream?, transformations) do
    hold = Map.put(request_hold(state, sid), :spool, spool_opts(state, sid, :request, decoded))
    declared = BodyRewrite.declared_length(decoded)

    case BodyRewrite.claim_hold(hold, declared) do
      # A declared length over a refusing hold: refused before the body is
      # held (`refused_or_open/6`).
      {:ok, claim, hold}
      when hold.over_limit == :refuse and is_integer(declared) and declared > hold.cap ->
        HeldBytesBudget.release(claim)
        refused_or_open(state, sid, decoded, end_stream?, transformations, hold)

      {:ok, claim, hold} ->
        state
        |> defer_phase_b(sid, decoded, hold, :transform)
        |> put_held_claim(sid, :request_held_claim, claim)

      {:error, :budget_exhausted} ->
        unheld_or_open(state, sid, decoded, end_stream?, transformations, Unheld.budget())
    end
  end

  # The request steps for a body over a refusing hold (`BodyRewrite.refused/5`):
  # the stream gets the stop (On error's answer, or the refusal's 413) and
  # the upstream is never contacted; with no stop (every refusing step
  # under `continue`) the stream opens and the body goes as it comes.
  defp refused_or_open(state, sid, decoded, end_stream?, pipelines, hold) do
    content_type = h2_header_value(decoded, "content-type")

    {:unchanged, outcomes, exchange} =
      BodyRewrite.refused(pipelines, :request, hold, content_type, pending_exchange(state, sid))

    state =
      state
      |> record_request_body_outcome(sid, {:unchanged, outcomes})
      |> put_pending_exchange(sid, exchange)

    case PipelineHook.stop(exchange) do
      nil -> open_upstream_stream(state, sid, decoded, end_stream?)
      stop -> serve_pipeline_answer(state, sid, decoded, end_stream?, stop)
    end
  end

  # A claim kept on the stream's entry; released at once when the entry is
  # gone already (the stream was refused).
  defp put_held_claim(state, sid, key, claim) do
    case Map.fetch(state.streams, sid) do
      {:ok, entry} ->
        %{state | streams: Map.put(state.streams, sid, Map.put(entry, key, claim))}

      :error ->
        HeldBytesBudget.release(claim)
        state
    end
  end

  # The stream's held-bytes claims, and the bodies it held on disk
  # (`Proxy.BodySpool`): a spool still being fed and the files kept for the
  # stream (`held_bodies`).
  defp release_held_claims(entry) when is_map(entry) do
    HeldBytesBudget.release(Map.get(entry, :request_held_claim))
    HeldBytesBudget.release(Map.get(entry, :response_held_claim))

    for key <- [:spool, :response_spool, :streamed_spool, :streamed_request_spool] do
      case Map.get(entry, key) do
        %BodySpool{} = spool -> BodySpool.discard(spool)
        _ -> :ok
      end
    end

    case Map.get(entry, :upload) do
      %{} = upload -> close_source(upload)
      _ -> :ok
    end
  end

  defp release_held_claims(_entry), do: :ok

  # The files the stream held (`held_bodies`); after its recording was
  # emitted, which links a rewritten one it keeps (`Streaming.Recording`).
  defp release_held_bodies(entry) when is_map(entry),
    do: entry |> Map.get(:held_bodies, []) |> Enum.each(&release_if_file/1)

  defp release_held_bodies(_entry), do: :ok

  # A request body not held for the steps: skipped as before, unless a
  # step requires it (Validate, `BodyRewrite.unheld/5`), which fails; the
  # stream then gets the pipeline's answer (On error's, or the fail-closed
  # 502) and the upstream is never contacted. With no stop (every failing
  # step under `continue`) the stream opens and the body goes as it comes.
  defp unheld_or_open(state, sid, decoded, end_stream?, pipelines, reason) do
    content_type = h2_header_value(decoded, "content-type")

    case BodyRewrite.unheld(
           pipelines,
           :request,
           reason,
           content_type,
           pending_exchange(state, sid)
         ) do
      {:skip, reason} ->
        state
        |> record_request_body_outcome(sid, {:skipped, reason})
        |> open_upstream_stream(sid, decoded, end_stream?)

      {:unchanged, outcomes, exchange} ->
        state =
          state
          |> record_request_body_outcome(sid, {:unchanged, outcomes})
          |> put_pending_exchange(sid, exchange)

        case PipelineHook.stop(exchange) do
          nil -> open_upstream_stream(state, sid, decoded, end_stream?)
          stop -> serve_pipeline_answer(state, sid, decoded, end_stream?, stop)
        end
    end
  end

  defp request_transformations(state, sid) do
    BodyRewrite.pipelines_for(pending_meta_for(state, sid).metadata.pipelines, :request)
  end

  # The request side's hold: the tenant's cap, raised to the largest body
  # limit of the pipelines that take the request body
  # (`BodyRewrite.hold_cap/3`).
  defp request_hold(state, sid),
    do:
      BodyRewrite.hold_cap(
        request_transformations(state, sid),
        :request,
        inspection_cap_bytes(state)
      )

  # Where a body held for the stream spools (`Proxy.BodySpool`): the
  # threshold a Configuration step set, else the tenant's.
  defp spool_opts(state, sid, side, headers) do
    meta = pending_meta_for(state, sid)

    [
      exchange_id: stream_record_id(state, sid),
      side: side,
      threshold: BodySpool.threshold(meta.metadata, state.tenant_id),
      tenant_id: state.tenant_id,
      url: "#{h2_header_value(headers, ":authority")}#{h2_header_value(headers, ":path")}",
      content_type: h2_header_value(headers, "content-type"),
      declared: BodyRewrite.declared_length(headers)
    ]
  end

  # A spool nothing but the recording reads (a streamed body as sent) stops
  # at the tenant's recording limit (`BodySpool.recording_limit/1`): the
  # recorder keeps a body's start past it, so the rest would be written for
  # nothing. A spool the steps read is never capped.
  defp recorded_spool_opts(state, sid, side, headers) do
    state
    |> spool_opts(sid, side, headers)
    |> Keyword.put(:max_size, BodySpool.recording_limit(state.tenant_id))
    |> Keyword.put(:recording, true)
  end

  defp release_if_file({:file, _path, _size} = body), do: BodySpool.release_body(body)
  defp release_if_file(_body), do: :ok

  defp hold_body(list, {:file, _path, _size} = body), do: [body | list]
  defp hold_body(list, _body), do: list

  defp body_bytes(body) when is_binary(body), do: byte_size(body)
  defp body_bytes(body), do: Body.size(body)

  # The response side's hold, for the stream's response-body pipelines.
  defp response_hold(state, entry),
    do:
      BodyRewrite.hold_cap(
        Map.get(entry, :response_rewrite, []),
        :response,
        SpyInjection.body_cap(state.tenant_id)
      )

  # Rewrite a held body before it is flushed: `continue` is given the headers
  # and body to send. The recording keeps the body the client sent. A body
  # that cannot be rewritten goes as it came. Either way the pipeline
  # execution says what happened. The steps run in a task the loop does not
  # wait for (`start_phase/7`).
  defp rewrite_held_request_body(state, sid, headers, buffered, continue) do
    case request_transformations(state, sid) do
      [] ->
        continue.(state, headers, buffered)

      transformations ->
        if Alternera.Settings.body_transformations_enabled?(state.tenant_id) do
          encoding = h2_header_value(headers, "content-encoding")
          content_type = h2_header_value(headers, "content-type")
          exchange = pending_exchange(state, sid)

          hold =
            Map.put(request_hold(state, sid), :spool, spool_opts(state, sid, :request, headers))

          rewrite = fn ->
            BodyRewrite.rewrite(
              buffered,
              encoding,
              hold,
              transformations,
              :request,
              content_type,
              exchange
            )
          end

          label = "[H2HolderCodec] the request body steps of stream #{sid}"

          start_phase(state, sid, exchange, label, rewrite, fn state, outcome ->
            {state, headers, body} =
              held_request_rewritten(state, sid, headers, buffered, exchange, outcome)

            continue.(state, headers, body)
          end)
        else
          {state, headers, buffered} =
            held_but_off(state, sid, headers, buffered, transformations)

          continue.(state, headers, buffered)
        end
    end
  end

  # What a held body's steps came back with, as the headers and body to send.
  defp held_request_rewritten(state, sid, headers, buffered, exchange, outcome) do
    content_type = h2_header_value(headers, "content-type")

    case outcome do
      {:stopped, stopped} ->
        {put_pending_exchange(state, sid, stopped), headers, buffered}

      {:ok, {:ok, new_body, rewritten, skipped, new_type, new_exchange}} ->
        changes = head_changes(exchange, new_exchange, :request)

        new_headers =
          headers
          |> put_content_length(body_bytes(new_body))
          |> BodyRewrite.put_content_type(new_type)
          |> ExchangeHeads.apply(changes, lowercase_names: true)

        # The body as sent is a file of its own when a coded body was
        # compressed again into one (`BodyRewrite`'s `encode/3`).
        state =
          state
          |> hold_rewritten(sid, rewritten)
          |> hold_rewritten(sid, new_body)
          |> record_request_body_outcome(sid, {:applied, skipped})
          |> put_rewritten_request_meta(sid, rewritten, new_type || content_type)
          |> keep_original_request(sid, headers, :head)
          |> put_pending_exchange(sid, new_exchange)

        {state, new_headers, new_body}

      {:ok, {:unchanged, skipped, new_exchange}} ->
        changes = head_changes(exchange, new_exchange, :request)

        state =
          state
          |> record_request_body_outcome(sid, {:unchanged, skipped})
          |> keep_original_request(sid, headers, if(changes == [], do: nil, else: :head))
          |> put_pending_exchange(sid, new_exchange)

        {state, ExchangeHeads.apply(headers, changes, lowercase_names: true), buffered}

      {:ok, {:skip, reason}} ->
        {skip_request_body_rewrite(state, sid, headers, reason), headers, buffered}
    end
  end

  # The body was held (for body matching) but body transformations are off:
  # the steps do not run on it, a refusing pipeline's body step fails
  # (`BodyRewrite.unheld/5`); the caller serves the stop (`Runner.stop/1`).
  # An empty body is a request without one, which nothing refuses.
  defp held_but_off(state, sid, headers, buffered, transformations) do
    reason =
      if body_bytes(buffered) == 0,
        do: Unheld.no_body(:request),
        else: Unheld.transformations_off()

    content_type = h2_header_value(headers, "content-type")
    exchange = pending_exchange(state, sid)

    case BodyRewrite.unheld(transformations, :request, reason, content_type, exchange) do
      {:skip, reason} ->
        {record_request_body_outcome(state, sid, {:skipped, reason}), headers, buffered}

      {:unchanged, outcomes, exchange} ->
        state =
          state
          |> record_request_body_outcome(sid, {:unchanged, outcomes})
          |> put_pending_exchange(sid, exchange)

        {state, headers, buffered}
    end
  end

  defp skip_request_body_rewrite(state, sid, headers, reason) do
    Logger.info(
      "[H2HolderCodec] request body transformation skipped " <>
        "(#{find_pseudo(headers, ":method")} #{find_pseudo(headers, ":authority")}): #{reason}"
    )

    record_request_body_outcome(state, sid, {:skipped, reason})
  end

  # A body sent with a different length must say so. A request without a
  # `content-length` is framed by END_STREAM, and stays that way.
  defp put_content_length(headers, length) do
    Enum.map(headers, fn
      {"content-length", _} -> {"content-length", Integer.to_string(length)}
      header -> header
    end)
  end

  # The rewritten bodies, decoded, ride in the rule meta the recorder reads
  # (`BodyRewrite.put_rewritten/4`): the request side in the pending meta
  # the stream entry is built from, the response side in the entry itself.
  # A rewritten body held in a file (a step changed only the content type
  # of a spooled body) goes as its handle: the recording links it before
  # the stream's held files are released (`release_stream/3`).
  defp put_rewritten_request_meta(state, sid, {:inline, body}, content_type),
    do: put_rewritten_request_meta(state, sid, body, content_type)

  defp put_rewritten_request_meta(state, sid, body, content_type) do
    entry = pending_meta_for(state, sid)
    metadata = BodyRewrite.put_rewritten(entry.metadata, :request, body, content_type)
    entry = %{entry | metadata: metadata}
    %{state | pending_meta: Map.put(state.pending_meta, sid, entry)}
  end

  # A rewritten body changed the request head, its length if nothing else,
  # and the head is still held (the stream opens upstream after this
  # rewrite): the head as the client sent it goes to the recording
  # (`Proxy.OriginalRequest`) unless a request step already put it there.
  defp keep_original_request(state, _sid, _headers, nil), do: state

  defp keep_original_request(state, sid, headers, :head) do
    entry = pending_meta_for(state, sid)

    case entry.metadata do
      %{original_request: %{}} ->
        state

      metadata ->
        original =
          state
          |> build_pipeline_request(headers)
          |> OriginalRequest.from_pipeline_request()

        entry = %{entry | metadata: %{metadata | original_request: original}}
        %{state | pending_meta: Map.put(state.pending_meta, sid, entry)}
    end
  end

  # A body step that set the response's content type: the recorded headers
  # (captured when the head arrived) get the new value, and the ones before
  # it are kept as `original_response` unless a response step already kept
  # the upstream's.
  defp record_response_content_type(state, _sid, _before, _after, nil), do: state

  defp record_response_content_type(state, sid, before_headers, after_headers, new_type) do
    case Map.get(state.streams, sid) do
      %{metadata: %{} = metadata} = entry ->
        metadata =
          if metadata.original_response,
            do: metadata,
            else: put_original_response(metadata, before_headers, after_headers)

        rec = if entry.rec, do: Recording.put_response_content_type(entry.rec, new_type)
        entry = %{entry | metadata: metadata, rec: rec || entry.rec}
        %{state | streams: Map.put(state.streams, sid, entry)}

      _ ->
        state
    end
  end

  # A rewritten response body goes out with its length where the upstream
  # declared one (`put_content_length/2`); the recorded headers say the
  # same, so the row carries the `content-length` the client got.
  defp record_response_content_length(state, sid, length) do
    case Map.get(state.streams, sid) do
      %{rec: %Recording.Accumulator{} = rec} = entry ->
        entry = %{entry | rec: Recording.replace_response_content_length(rec, length)}
        %{state | streams: Map.put(state.streams, sid, entry)}

      _ ->
        state
    end
  end

  # Header writes of the response body steps: the recorded headers get
  # them, and the ones before are kept as `original_response` unless an
  # earlier step kept the upstream's.
  defp record_response_head_changes(state, _sid, _before, []), do: state

  defp record_response_head_changes(state, sid, before_headers, changes) do
    case Map.get(state.streams, sid) do
      %{metadata: %{} = metadata} = entry ->
        after_headers = ExchangeHeads.apply(before_headers, changes, lowercase_names: true)

        metadata =
          if metadata.original_response,
            do: metadata,
            else: put_original_response(metadata, before_headers, after_headers)

        rec =
          if entry.rec,
            do: Recording.put_response_header_changes(entry.rec, changes),
            else: entry.rec

        entry = %{entry | metadata: metadata, rec: rec}
        %{state | streams: Map.put(state.streams, sid, entry)}

      _ ->
        state
    end
  end

  defp put_rewritten_response_meta(state, sid, body, content_type, size \\ nil)

  defp put_rewritten_response_meta(state, sid, {:inline, body}, content_type, size),
    do: put_rewritten_response_meta(state, sid, body, content_type, size)

  defp put_rewritten_response_meta(state, sid, body, content_type, size) do
    case Map.get(state.streams, sid) do
      %{metadata: %{} = metadata} = entry ->
        metadata = BodyRewrite.put_rewritten(metadata, :response, body, content_type, size)
        %{state | streams: Map.put(state.streams, sid, %{entry | metadata: metadata})}

      _ ->
        state
    end
  end

  defp record_request_body_outcome(state, sid, outcome) do
    entry = pending_meta_for(state, sid)

    metadata = BodyRewrite.record_on(entry.metadata, :request, outcome)

    entry = %{entry | metadata: metadata}
    %{state | pending_meta: Map.put(state.pending_meta, sid, entry)}
  end

  ## ── Feature 026: reverse-ingress per-stream authority gate ─────────────

  # Reverse mode: a stream's `:authority` must resolve (via the live
  # SiteCache vhost table — same matcher the TLS/SNI ingress used to pin
  # the site) to the SAME site the connection was pinned to. `:authority`
  # matching the pinned site — or absent (valid in H2; the connection is
  # already routed by the pinned site) — is admitted. Anything else
  # (different site, or no known site) is refused per-stream.
  defp reverse_authority_admission(state, decoded, match \\ &SiteCache.match/1)

  defp reverse_authority_admission(%{reverse: %{site_id: pinned_site_id}}, decoded, match) do
    case reverse_stream_authority(decoded) do
      authority when is_binary(authority) ->
        case match.(authority_host_only(authority)) do
          {:ok, %{site_id: ^pinned_site_id}} -> :ok
          {:ok, %{site_id: other_site_id}} -> {:refuse, authority, {:other_site, other_site_id}}
          :no_match -> {:refuse, authority, :no_site_match}
        end

      nil ->
        # Neither `:authority` nor `host`: the stream names no site at all.
        # It used to be admitted as the pinned site's, and matched no
        # host-scoped pipeline of the tenant (its host was empty); the
        # HTTP/1.1 door refuses a request without Host.
        {:refuse, nil, :no_authority}
    end
  end

  defp reverse_authority_admission(_state, _decoded, _match), do: :ok

  # The name a reverse stream is admitted under: its `:authority`, or, when
  # it has none, its `host` field (RFC 9113 §8.3.1 lets a client that
  # converts from HTTP/1.1 leave `:authority` out, and an HTTP/2 upstream
  # then routes on `host`). A stream without `:authority` used to be admitted
  # unseen, and its `host`, whatever it named, travelled to an HTTP/2
  # upstream of a `:preserve` site. `resolve_forward_target/2` then writes
  # the admitted name as `:authority`.
  defp reverse_stream_authority(decoded) do
    case find_pseudo(decoded, ":authority") do
      authority when is_binary(authority) and authority != "" ->
        authority

      _ ->
        case List.keyfind(decoded, "host", 0) do
          {"host", host} when is_binary(host) and host != "" -> host
          _ -> nil
        end
    end
  end

  # Strip the port from an `:authority` value before vhost matching
  # (`SiteCache.match/1` normalizes case/trailing dot itself). Bracketed
  # IPv6 literals keep their brackets — they can never match a hostname
  # site, so they fall out as `:no_match` and are refused.
  defp authority_host_only("[" <> _ = authority) do
    case String.split(authority, "]", parts: 2) do
      [host, _port_part] -> host <> "]"
      _ -> authority
    end
  end

  defp authority_host_only(authority) do
    case :binary.split(authority, HeaderUtils.colon()) do
      [host, _port] -> host
      [host] -> host
    end
  end

  # Per-stream refusal (contract `ingress_behavior.md`, FR-003): a 421
  # Misdirected Request HEADERS+DATA response on the refused stream — the
  # connection survives for subsequent valid streams. The stream was never
  # promoted into `state.streams` (no StreamBudget claim, no pending meta,
  # no recording accumulator), so no release/cleanup is owed. Counted in
  # `streams_refused_reasons` for operator visibility (refused streams
  # never become http_exchanges rows — parity with the RST-refusal paths).
  defp refuse_reverse_authority_mismatch(state, sid, authority, reason, end_stream?) do
    %{site_id: pinned_site_id} = state.reverse

    Logger.warning(
      "[H2HolderCodec] refusing reverse-proxy stream #{sid}: :authority " <>
        "#{inspect(authority)} does not resolve to the connection's pinned site " <>
        "#{pinned_site_id} (tenant=#{inspect(state.tenant_id)}, " <>
        "reason=#{inspect(reason)}) — responding 421"
    )

    state = count_refusal(state, "reverse_authority_mismatch")
    state = send_bridge_refused(state, sid, 421, "misdirected request\r\n")

    # RFC 7540 §8.1: an early response to a request the client is still
    # uploading must be followed by RST_STREAM(NO_ERROR), or the client
    # keeps sending DATA into a stream nothing will ever drain.
    if end_stream?, do: state, else: send_inbound_rst(state, sid, @h2_no_error)
  end

  # `original_decoded` is the client's decoded header list captured BEFORE the
  # pipeline engine could rewrite the `:authority`/`:scheme`/`:path`
  # pseudo-headers. Recording and auto-mock use it so the exchange + generated
  # mock reflect what the CLIENT requested, not the rewritten upstream target.
  defp stash_pending_meta(
         state,
         sid,
         metadata,
         spy_info,
         original_decoded,
         arrival
       ) do
    entry = %{
      metadata: metadata || empty_metadata(),
      spy_info: spy_info,
      original_decoded: original_decoded,
      arrived_at: arrival.arrived_at,
      arrived_mono: arrival.arrived_mono,
      record_id: arrival.record_id,
      secret_token: arrival.secret_token,
      trace_id: Map.get(arrival, :trace_id),
      trace_flags: Map.get(arrival, :trace_flags),
      tracestate: Map.get(arrival, :tracestate),
      auth_info: Map.get(arrival, :auth_info),
      answer_fields: Map.get(arrival, :answer_fields),
      alternera_hops: Map.get(arrival, :alternera_hops, 0),
      dropped_forwarding: Map.get(arrival, :dropped_forwarding)
    }

    %{state | pending_meta: Map.put(state.pending_meta, sid, entry)}
  end

  # Drop a stream's stashed rule/spy meta. Refusal, budget-exhaustion and
  # target-resolution-failure paths reject a stream BEFORE it is promoted into
  # `state.streams`, so `release_stream/2` (which normally clears this entry)
  # never runs for them. Without this the `pending_meta` map grows for the
  # life of a long-lived H2 connection under sustained refusals (memory leak).
  defp drop_pending_meta(state, sid) do
    %{state | pending_meta: Map.delete(state.pending_meta, sid)}
  end

  # Request DATA flows to the upstream holder via `send_data_async/3` (cast).
  # The holder never blocked in the old synchronous `send_data` call — it
  # buffers window-blocked bytes and replies immediately — so the per-16KiB-
  # frame round-trip only head-of-line-blocked this codec's single event loop
  # across every multiplexed inbound stream. Errors the call used to return
  # now arrive on the event channel:
  #
  #   * `{:h2_stream, ref, {:send_error, :send_queue_overflow}}` — handled in
  #     `dispatch_to_inbound/3` (RST inbound + release, exactly what the old
  #     synchronous error handling did).
  #   * sends for an already-released upstream stream are dropped by the
  #     holder — the release itself was announced via `{:rst_stream, _}` /
  #     END_STREAM events that release our stream entry when processed.

  # Defensive: an orderly translator exit should already have removed its stream
  # entry (via :exchange_done/:exchange_failed). If the entry is still present,
  # the notification was lost — log so the leak is diagnosable instead of silent.
  #
  # Exception: when the inbound peer's flow-control window is exhausted,
  # `:exchange_done` intentionally DEFERS `release_stream` until the queued
  # `pending_send` bytes drain via WINDOW_UPDATE (see `stream_fully_drained?`).
  # The translator exits `:normal` while its pid is still referenced — that is
  # the expected mid-drain state, not a lost notification, so don't alarm.
  # Nor is a notification queued behind the stream's pending phase
  # (`queue_behind_phase/4`), or one whose On error is the pending phase
  # (`ends_upstream?`): the replay, or the phase's answer, releases the
  # entry.
  defp warn_if_translator_still_referenced(state, pid) do
    leaked? =
      Enum.any?(state.streams, fn {sid, entry} ->
        match?(%{pid: ^pid}, Map.get(entry, :bridge_translator)) and
          not translator_end_queued?(entry) and
          stream_fully_drained?(state, sid)
      end)

    if leaked? do
      Logger.error(
        "[H2HolderCodec] bridge translator #{inspect(pid)} exited orderly without " <>
          "notifying — stream entry may leak"
      )
    end

    :ok
  end

  defp translator_end_queued?(%{pending_phase: %{ends_upstream?: true}}), do: true

  defp translator_end_queued?(%{pending_phase: %{queue: queue}}) do
    Enum.any?(queue, fn
      {:translator, _ref, {:exchange_done, _status, _summary}} -> true
      {:translator, _ref, {:exchange_failed, _reason}} -> true
      _item -> false
    end)
  end

  defp translator_end_queued?(_entry), do: false

  defp put_spy_info(state, sid, spy_info) do
    existing = Map.get(state.pending_meta, sid, empty_pending_meta())

    new_entry = %{
      existing
      | spy_info: spy_info,
        metadata: put_test_kind(existing.metadata, :spy, Map.get(spy_info || %{}, :test_id))
    }

    %{state | pending_meta: Map.put(state.pending_meta, sid, new_entry)}
  end

  ## ── spies on the proxy's own answers ──────────────────────────────────
  #
  # A mock or a pipeline that answers ends the stream before any upstream,
  # and the spy that matches the request watches that answer as it would an
  # upstream's (`TestExecutor.watching_spy/2`). Mirrors the H1 door's
  # `H1PoolForwarder.spy_on_answer/6`.

  # A mock matched on the head: the spy watching its answer, known before the
  # stream is held for a body either of them asserts on.
  defp watch_mock_answer(state, sid, decoded, %{type: type}, {_t, _mi, request, _rid, _lus})
       when type in [:mock, "mock"],
       do: put_watching_spy(state, sid, request, decoded)

  defp watch_mock_answer(state, _sid, _decoded, _test, _matched), do: state

  # A mock about to answer: the spy watching it reads the request the mock
  # matched on, with the body when one was read. One found on the head
  # (`watch_mock_answer/5`) is kept; otherwise the spies are looked up now.
  defp watch_answer(state, sid, decoded, %{watch_request: %{} = request}) do
    case pending_meta_for(state, sid).spy_info do
      %{} = spy_info when map_size(spy_info) > 0 ->
        put_spy_info(state, sid, Map.put(spy_info, :pipeline_request, request))

      _none ->
        put_watching_spy(state, sid, request, decoded)
    end
  end

  defp watch_answer(state, _sid, _decoded, _mock_test_meta), do: state

  # A pipeline's answer: the spy the stream already carries, when the tests
  # were matched before a later step answered; otherwise the spies are
  # looked up on the request as the tests see it, with the body a held
  # stream read and body conditions failing for one still on the wire.
  defp watch_pipeline_answer(%{tenant_id: nil} = state, _sid, _decoded, _end_stream?, _held),
    do: state

  defp watch_pipeline_answer(state, sid, decoded, end_stream?, held) do
    pending = pending_meta_for(state, sid)

    case pending.spy_info do
      %{} = spy_info when map_size(spy_info) > 0 ->
        state

      _none ->
        request = pipeline_answer_request(state, pending, decoded, end_stream?, held)
        put_watching_spy(state, sid, request, decoded)
    end
  end

  # The request as the tests see it when a pipeline answered: the client's
  # identity, the headers the pipelines left, the body a held stream read,
  # body conditions failing for one still on the wire.
  defp pipeline_answer_request(state, pending, decoded, end_stream?, held) do
    {body, end_stream?, body_match} =
      case held do
        {body, body_match} -> {body, false, body_match}
        nil -> {<<>>, end_stream?, :unavailable}
      end

    request =
      state
      |> build_test_request(decoded, body, pending.original_decoded, pending.record_id)
      |> put_has_body(decoded, end_stream?)

    if body_match == :unavailable and request.has_body,
      do: TestHook.unavailable(request),
      else: request
  end

  defp put_watching_spy(state, sid, request, decoded) do
    case TestHook.watching_spy(request, state.tenant_id) do
      {:spy_and_continue, spy_info} ->
        spy_info =
          spy_info
          |> Map.put(:pipeline_request, request)
          |> Map.put(:request_seq, h2_header_value(decoded, "alternera-test-seq"))

        put_spy_info(state, sid, spy_info)

      nil ->
        state
    end
  end

  # Scores the stream's spy on an answer the proxy gives itself:
  # `{spy_result | nil, headers to send}`, the spy's
  # `alternera-test-*` lines added to the head; the recording keeps the
  # answer's own head.
  defp score_answer_spy(state, %{} = spy_info, headers, body, arrived_mono)
       when map_size(spy_info) > 0 do
    response_time_us =
      if is_integer(arrived_mono), do: System.monotonic_time(:microsecond) - arrived_mono, else: 0

    {status, results} =
      SpyInjection.evaluate(
        spy_info,
        headers,
        response_time_us,
        spy_answer_body(spy_info, body, state)
      )

    spy_result = %{
      status: status,
      assertion_results: results,
      response_time_us: response_time_us,
      evaluation_duration_us: Map.get(results, :evaluation_duration_us, 0)
    }

    {spy_result,
     SpyInjection.finalize_response_headers(
       headers,
       spy_info,
       status,
       results,
       Map.get(spy_info, :request_seq)
     )}
  end

  defp score_answer_spy(_state, _spy_info, headers, _body, _arrived_mono), do: {nil, headers}

  # The body a spy is scored on: read only for a spy that asserts on it, up
  # to the spy cap (`SpyInjection.body_cap/1`); a larger body is scored as
  # empty and the skip reported, as for an upstream's.
  defp spy_answer_body(spy_info, body, state) do
    if SpyInjection.assertions_touch_body?(spy_info) do
      handle = Body.wrap(body)
      size = Body.size(handle)
      tenant_id = state.tenant_id
      cap = SpyInjection.body_cap(tenant_id)

      if size <= cap do
        Body.read(handle)
      else
        SpyInjection.emit_body_truncated(tenant_id, nil, size, cap)
        <<>>
      end
    else
      <<>>
    end
  end

  # A mock that answered the stream or a spy selected for it, when it names
  # a test: the monitor's badge says which without loading the test.
  defp put_test_kind(metadata, _kind, nil), do: metadata
  defp put_test_kind(metadata, kind, _test_id), do: ExchangeMetadata.put_test_kind(metadata, kind)

  defp pending_meta_for(state, sid) do
    Map.get(state.pending_meta, sid, empty_pending_meta())
  end

  defp empty_pending_meta do
    %{
      metadata: empty_metadata(),
      spy_info: nil,
      original_decoded: nil,
      arrived_at: nil,
      arrived_mono: nil,
      record_id: nil,
      secret_token: nil,
      trace_id: nil,
      trace_flags: nil,
      tracestate: nil,
      auth_info: nil
    }
  end

  # Who the stream's request is from: the connection's `auth_info`, or that
  # merged with the identity the stream signed in with at a reverse site
  # (`sign_in_stream/5`). Every read of the client for one stream goes
  # through here or `record_auth_info/2`, never `state.auth_info`, which
  # stays the connection's.
  defp stream_auth_info(state, sid),
    do: Map.get(pending_meta_for(state, sid), :auth_info) || Map.get(state, :auth_info)

  # The same, for the stream whose exchange id is `record_id`
  # (`put_stream_metadata/3` finds its stream the same way); the connection's
  # for a request no stream holds that id for.
  defp record_auth_info(state, record_id) when is_binary(record_id) do
    case Enum.find(Map.values(Map.get(state, :pending_meta, %{})), &(&1.record_id == record_id)) do
      %{auth_info: %{} = auth_info} -> auth_info
      _none -> Map.get(state, :auth_info)
    end
  end

  defp record_auth_info(state, _record_id), do: Map.get(state, :auth_info)

  # The exchange id minted with the stream (`do_dispatch_new_stream/4`), or
  # nil for a stream that never got that far.
  defp stream_record_id(state, sid), do: pending_meta_for(state, sid).record_id

  defp release_cache_flights(nil), do: :ok
  defp release_cache_flights(record_id), do: PipelineHook.release_flights({self(), record_id})

  # The stream's exchange id, secret token and trace, for the request its
  # pipelines see (`pipeline_request_for/4`).
  defp stream_ids(state, sid), do: stream_ids(pending_meta_for(state, sid))

  defp stream_ids(%{record_id: record_id} = arrival),
    do: %{
      record_id: record_id,
      secret_token: Map.get(arrival, :secret_token),
      trace_id: Map.get(arrival, :trace_id),
      trace_flags: Map.get(arrival, :trace_flags),
      tracestate: Map.get(arrival, :tracestate),
      auth_info: Map.get(arrival, :auth_info)
    }

  # The stream's trace when it is not its own id, for its recording.
  defp stream_trace_id(state, sid), do: Map.get(pending_meta_for(state, sid), :trace_id)

  # The forwarding headers the reverse site dropped from the stream's
  # request (`drop_client_forwarding/3`), for its recording.
  defp stream_dropped_forwarding(state, sid),
    do: Map.get(pending_meta_for(state, sid), :dropped_forwarding)

  # The trace a stream joins: an internal sender's (`InternalAuth`), else
  # the client's valid `traceparent` with its `tracestate`; else none. An
  # invalid `traceparent` is client data: counted, not logged.
  defp stream_trace(%{auth_info: %{trace_id: trace_id}}, _decoded) when is_binary(trace_id),
    do: %{trace_id: trace_id}

  defp stream_trace(_state, decoded) do
    case TraceContext.parse_traceparent(decoded) do
      {:ok, %{trace_id: trace_id, flags: flags}} ->
        %{trace_id: trace_id, trace_flags: flags, tracestate: TraceContext.tracestate(decoded)}

      :none ->
        %{}

      {:invalid, reason} ->
        :telemetry.execute([:alternera, :trace_context, :invalid], %{count: 1}, %{
          reason: reason
        })

        %{}
    end
  end

  # A trace the proxy gave the stream itself, not the client's `traceparent`.
  defp own_trace?(%{auth_info: %{trace_id: trace_id}}), do: is_binary(trace_id)
  defp own_trace?(_state), do: false

  # The token the stream's secret references are stamped with, or nil.
  defp stream_secret_token(state, sid), do: Map.get(pending_meta_for(state, sid), :secret_token)

  # The id a stream records under: its own, or a fresh one for a stream
  # recorded without one (refused before its HEADERS were dispatched).
  defp recording_id(%{record_id: record_id}) when is_binary(record_id), do: record_id
  defp recording_id(_pending), do: Uniq.UUID.uuid7()

  ## ── Phase B: streams held for their body ──────────────────────────────

  # Can this stream's body be held at all? END_STREAM means there is no body;
  # a body without a declared length, or one over the cap, is streamed rather
  # than buffered. `cap` is `BodyMatch.cap_bytes/1` for a body held to MATCH
  # a test and `inspection_cap_bytes/1` for one held because the matched test
  # ASSERTS on it.
  defp body_deferrable?(_decoded, true, _cap), do: false

  defp body_deferrable?(decoded, _end_stream?, cap) do
    case content_length_for(decoded) do
      {:ok, n} -> n >= 0 and n <= cap
      _ -> false
    end
  end

  # The cap a matched test's body is held up to, or nil when nothing it does
  # reads the body: `body_inspect_max_bytes` for assertions on it, and
  # `body_match_max_bytes` for a mock whose response script reads `req.body`
  # (`MockScript.reads_request_body?/1`). Mirrors
  # `H1PoolForwarder.body_capture_cap/2`. A spy watching a mock's answer
  # (`watch_mock_answer/5`) reads it for its assertions too: the larger cap
  # of the two.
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
        inspection_cap_bytes(state)

      TestHook.reads_request_body?(test) ->
        TestHook.cap_bytes(state.tenant_id)

      true ->
        nil
    end
  end

  # The operator's own `body_inspect_max_bytes` — same source
  # `H1PoolForwarder.inspection_buf_cap/1` reads, so the two protocols cap
  # the same request the same way.
  defp inspection_cap_bytes(%{tenant_id: tenant_id}) when not is_nil(tenant_id) do
    case Alternera.Settings.get_body_inspect_max_bytes(tenant_id) do
      n when is_integer(n) and n > 0 -> n
      _ -> BodyStorage.inline_threshold()
    end
  end

  defp inspection_cap_bytes(_state), do: BodyStorage.inline_threshold()

  defp content_length_for(decoded) do
    case h2_header_value(decoded, "content-length") do
      nil ->
        :no_content_length

      v when is_binary(v) ->
        case Integer.parse(String.trim(v)) do
          {n, ""} -> {:ok, n}
          _ -> :invalid
        end
    end
  end

  # Map a content-encoding header value to a supported encoding atom.
  # NEVER use String.to_atom/1 on a peer-controlled header value — the atom
  # table is global and uncollected, so cycling unique values would exhaust
  # it (DoS). An unknown OR multi ("gzip, br") encoding maps to the fixed
  # `:unsupported` sentinel so `InspectionBuffer.allocate/3` transitions to
  # :encoding_unsupported and SKIPS body matchers, rather than evaluating them
  # against still-compressed bytes. The wire body is forwarded verbatim
  # regardless; this only affects inspection.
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

  # The request body's coding, from Content-Encoding; :identity by default.
  defp request_encoding(decoded) do
    case h2_header_value(decoded, "content-encoding") do
      nil -> :identity
      v -> encoding_atom(v)
    end
  end

  # `body_match` says what the body is held for. `:evaluate`: it decides which
  # test matches, so body conditions are evaluated against it. `:unavailable`:
  # the match was made on the head and the body is only there for the matched
  # test's assertions, so body conditions keep failing as they did then.
  # `:pipelines`: a pipeline's body condition decides, so nothing has been
  # matched yet; `decoded` are the client's headers from before any rule ran,
  # and the rules, then the tests, are applied to the body at END_STREAM.
  #
  # `:transform`: the stream was matched and is held only so a rule can
  # rewrite its body. The buffer then only bounds the held bytes, as they
  # arrive (`BodyRewrite` decodes and checks the decoded size itself), and
  # has no time limit of its own: the body rate floor guards a slow upload.
  #
  # The `:transform` hold keeps no InspectionBuffer: its body goes into a
  # spool (`Proxy.BodySpool`, the hold's `spool` options), in memory up to
  # the threshold and past it in a file, and the spool's size is the
  # over-the-hold check (`handle_deferred_data/5`).
  defp defer_phase_b(state, sid, decoded, %{cap: cap, spool: opts}, :transform) do
    state
    |> hold_stream(sid, decoded, nil, :transform)
    |> update_stream_entry(sid, &Map.merge(&1, %{spool: BodySpool.open(opts), hold_cap: cap}))
  end

  defp defer_phase_b(state, sid, decoded, cap, body_match) do
    inspection_buffer =
      InspectionBuffer.allocate(cap, request_encoding(decoded), tenant_id: state.tenant_id)

    hold_stream(state, sid, decoded, inspection_buffer, body_match)
  end

  # A held stream is a stream in flight: it takes its `StreamBudget` slot
  # here, not when it is forwarded, so a client cannot keep streams (and up
  # to a cap of buffered bytes each) outside the tenant's budget by never
  # finishing their bodies. The entry carries `claimed?: true`, so every
  # release path gives the slot back; a forward keeps it
  # (`open_held_upstream_stream/3`) and a mock answer returns it.
  defp hold_stream(state, sid, decoded, inspection_buffer, body_match) do
    case StreamBudget.claim_stream(state.tenant_id) do
      :ok ->
        hold_claimed_stream(state, sid, decoded, inspection_buffer, body_match)

      {:error, :budget_exhausted} ->
        Logger.debug(
          "[H2HolderCodec] StreamBudget exhausted for tenant=#{inspect(state.tenant_id)}"
        )

        :ok = release_buffer(inspection_buffer)
        state = count_refusal(state, "budget")
        state = send_inbound_rst(state, sid, @h2_refused_stream)
        drop_pending_meta(state, sid)
    end
  end

  defp hold_claimed_stream(state, sid, decoded, inspection_buffer, body_match) do
    %{metadata: metadata, spy_info: spy_info} = pending_meta_for(state, sid)

    # A stream is deferred precisely because its body is still to come, so
    # the floor is always armed here.
    entry =
      arm_body_floor(
        state,
        sid,
        %{
          handle: nil,
          ref: nil,
          claimed?: true,
          mock_served?: false,
          deferred?: true,
          deferred_headers: decoded,
          deferred_data: [],
          inspection_buffer: inspection_buffer,
          body_match: body_match,
          rec: nil,
          metadata: metadata,
          spy_info: spy_info
        },
        false
      )

    %{
      state
      | streams: Map.put(state.streams, sid, entry),
        streams_total: state.streams_total + 1
    }
  end

  # Called when the request side of a deferred stream ends — from the DATA
  # handler on a DATA frame with END_STREAM (`trailers` nil), or from the
  # trailers branch of `handle_inbound_frame` when a trailing HEADERS frame
  # carries END_STREAM (`trailers` = the decoded trailer list). Completes
  # the inspection buffer, runs TestExecutor with the decoded body, and
  # either serves a mock or flushes HEADERS+DATA (+trailers) to upstream.
  defp dispatch_deferred_end_stream(state, sid, trailers \\ nil) do
    # The request body is complete HERE (END_STREAM / final trailers just
    # arrived). TestExecutor below may sleep a mock's delay and the upstream
    # dial happens before `record_deferred_request` captures the buffered
    # bytes, so the capture must carry this stamp, not its own call time.
    body_received_mono = System.monotonic_time(:microsecond)

    case Map.fetch(state.streams, sid) do
      {:ok, %{deferred?: true, body_match: :transform} = entry} ->
        # Matched before it was held: only the rewrite and the flush remain.
        flush_deferred_to_upstream(state, sid, entry, trailers, body_received_mono)

      {:ok, %{deferred?: true} = entry} ->
        complete_held_body(state, sid, entry, fn state, entry, body, body_match ->
          case LocalAnswer.request_stop(entry.metadata) do
            nil ->
              dispatch_held_stream(
                state,
                sid,
                entry,
                body,
                body_match,
                trailers,
                body_received_mono
              )

            stop ->
              serve_held_answer(state, sid, entry.deferred_headers, stop, {body, body_match})
          end
        end)

      _ ->
        state
    end
  end

  # A held stream whose request steps answered or failed: the held entry
  # (and its budget slot) gives way to the answer, as for a mock.
  defp serve_held_answer(state, sid, headers, stop, held \\ nil) do
    release_held_claims(Map.get(state.streams, sid))
    release_held_bodies(Map.get(state.streams, sid))
    :ok = StreamBudget.release_stream(state.tenant_id)
    state = %{state | streams: Map.delete(state.streams, sid)}
    state = %{state | streams_total: state.streams_total - 1}
    serve_pipeline_answer(state, sid, headers, true, stop, held)
  end

  defp dispatch_held_stream(state, sid, entry, body, body_match, trailers, body_received_mono) do
    headers = entry.deferred_headers

    %{original_decoded: original_decoded, record_id: record_id} =
      pending_meta_for(state, sid)

    {matched, lookup_us, mode} =
      if TestHook.mutation?(
           original_decoded || headers,
           state.reverse,
           stream_auth_info(state, sid),
           state.tenant_id
         ),
         do: {:no_match, 0, nil},
         else:
           match_held_stream(
             state,
             headers,
             body,
             original_decoded,
             body_match,
             record_id
           )

    # The second pass belongs to the stream's test decision window too.
    state = add_test_matching(state, sid, lookup_us, mode)

    if mock_waits?(matched) do
      await_mock(state, sid, headers, matched, {:held, trailers, body_received_mono})
    else
      outcome = execute_matched_test(state, matched)
      continue_held(state, sid, entry, outcome, trailers, body_received_mono)
    end
  end

  defp continue_held(state, sid, entry, outcome, trailers, body_received_mono) do
    headers = entry.deferred_headers

    case outcome do
      {:mock, mock_response} ->
        test_response = TestHook.create_response(mock_response)
        payload = response_to_mock_payload(test_response)
        # Drop the deferred entry; serve_mock_stream rebuilds it, and a
        # mock-served stream holds no budget slot.
        release_held_claims(entry)
        release_held_bodies(entry)
        :ok = StreamBudget.release_stream(state.tenant_id)
        state = %{state | streams: Map.delete(state.streams, sid)}
        state = %{state | streams_total: state.streams_total - 1}

        serve_mock_stream(
          state,
          sid,
          headers,
          payload,
          true,
          mock_test_meta_from(mock_response)
        )

      {:spy, spy_info} ->
        # Body-matched spy on a deferred stream: stash the spy info (the
        # response-side handler evaluates assertions later) and forward
        # the buffered request upstream. Mirrors the non-deferred
        # `dispatch_after_pipelines/4` spy branch. Without this clause the
        # `{:spy, _}` return hits no `case` clause and crashes the codec,
        # tearing down the whole inbound H2 connection.
        #
        # The seq stamp mirrors it too: both branches end up in
        # `finalize_response_headers/5`, which echoes the request's
        # ALTERNERA-TEST-SEQ off `spy_info`. Without it here a
        # body-matched spy over H2 silently dropped that header from its
        # verdict.
        spy_info =
          Map.put(
            spy_info,
            :request_seq,
            h2_header_value(headers, "alternera-test-seq")
          )

        state = put_spy_info(state, sid, spy_info)
        flush_deferred_to_upstream(state, sid, entry, trailers, body_received_mono)

      :no_mock ->
        flush_deferred_to_upstream(state, sid, entry, trailers, body_received_mono)
    end
  end

  # The held body, decoded, and how the tests are to treat it, given to
  # `continue` with the entry. A body the buffer could not decode was not
  # read as far as matching goes: body conditions fail rather than being
  # evaluated against nothing. A stream held for the rules has them applied
  # here, and the tests are matched on the same body (`:evaluate`) unless it
  # could not be read.
  defp complete_held_body(state, sid, entry, continue) do
    {body, body_match} =
      case InspectionBuffer.complete(entry.inspection_buffer) do
        {:ok, decoded} -> {decoded, Map.get(entry, :body_match, :evaluate)}
        {:skip, _} -> {<<>>, :unavailable}
      end

    case {entry.body_match, body_match} do
      {:pipelines, :unavailable} ->
        apply_pipelines_to_held_stream(state, sid, entry, :unavailable, fn state, entry ->
          continue.(state, entry, body, :unavailable)
        end)

      {:pipelines, _} ->
        apply_pipelines_to_held_stream(state, sid, entry, {:ok, body}, fn state, entry ->
          continue.(state, entry, body, :evaluate)
        end)

      _ ->
        continue.(state, entry, body, body_match)
    end
  end

  # Apply the rules to a stream held for them (`body_match: :pipelines`), in
  # a task the loop does not wait for (`start_phase/7`), and carry on with
  # the headers they leave and their meta. The task's end answers as a
  # decision's does (`settle_request_pass/4`).
  defp apply_pipelines_to_held_stream(state, sid, entry, match_body, continue) do
    {phase, settle, label} = held_pass(state, sid, entry, match_body)

    start_phase(
      state,
      sid,
      nil,
      label,
      phase,
      fn state, outcome ->
        {state, entry} = put_held_pass(state, sid, entry.deferred_headers, outcome)
        continue.(state, entry)
      end,
      settle: settle
    )
  end

  # The same pass on a stream whose body went over its hold while the client
  # still sends it (`do_flush_deferred_overcap/4`): what arrives goes into
  # the held entry, so the loop waits for the task.
  defp apply_pipelines_to_held_stream(state, sid, entry, match_body) do
    {phase, settle, label} = held_pass(state, sid, entry, match_body)
    put_held_pass(state, sid, entry.deferred_headers, settle.(PhaseTask.run(phase, label)))
  end

  defp held_pass(state, sid, entry, match_body) do
    ids = stream_ids(state, sid)
    decoded = entry.deferred_headers
    request = pipeline_request_for(state, decoded, false, ids)
    tenant_id = state.tenant_id
    label = "[H2HolderCodec] the request steps on the held body of stream #{sid}"

    reserve = dial_reservation(state, sid, decoded, pending_meta_for(state, sid))

    {fn -> request |> body_outcome(tenant_id, match_body, [], decoded) |> reserve.() end,
     &settle_request_pass(&1, request, decoded, label), label}
  end

  defp put_held_pass(state, sid, decoded, outcome) do
    {headers, state} = put_pipeline_outcome(state, sid, decoded, outcome)

    entry = %{
      Map.fetch!(state.streams, sid)
      | deferred_headers: headers,
        metadata: pending_meta_for(state, sid).metadata
    }

    {%{state | streams: Map.put(state.streams, sid, entry)}, entry}
  end

  # A request pass's task, ended, as the decision's end is answered
  # (`decision_down/4`): its outcome; a step's timeout that killed it, or a
  # death, as a decision that failed closed; the bound passing as one that
  # timed out. The stream answers it as a stop the steps made.
  defp settle_request_pass(result, request, decoded, label) do
    case result do
      {:ok, outcome} ->
        outcome

      # An engine that raised goes on unchanged, as the decision's does
      # (`decide_outcome/5`) and the inline pass's (`body_outcome/5`): a
      # step's own failure is its policy's, inside the engine, so only an
      # engine bug lands here. A step's timeout or a death fails closed.
      {:raised, kind, reason, stacktrace} ->
        Logger.warning(
          "[H2HolderCodec] Pipelines.Engine error: " <>
            Exception.format(kind, reason, stacktrace)
        )

        decision_errored(request)

      {:died, pid, reason} ->
        tracked =
          case PipelineHook.stopped_decision(pid, request) do
            {:ok, tracked} ->
              tracked

            :none ->
              Logger.error("#{label} exited: #{inspect(reason, limit: 10)}; answering 500")

              PipelineHook.decision_failed(
                request,
                "crashed",
                "the pipeline decision process exited: #{inspect(reason, limit: 5)}"
              )
          end

        pipeline_outcome({:unchanged, tracked, []}, decoded, request)

      :bound ->
        tracked =
          PipelineHook.decision_failed(
            request,
            "timeout",
            "the pipelines did not decide the request in time"
          )

        pipeline_outcome({:unchanged, tracked, []}, decoded, request)
    end
  end

  # The claim on the held bytes goes once the body is handed on: after its
  # steps (`flush_received/6`), which may run after this returns, or here
  # when it cannot be read. A stream released meanwhile gives it back with
  # the rest of its claims (`release_held_claims/1`).
  defp flush_deferred_to_upstream(state, sid, entry, trailers, body_received_mono) do
    case received_body(entry) do
      {:ok, received} ->
        # The spool is now the received body: it is released with the
        # stream (`held_bodies`), not discarded as a spool.
        state =
          update_stream_entry(state, sid, fn entry ->
            entry
            |> Map.put(:spool, nil)
            |> Map.update(:held_bodies, hold_body([], received), &hold_body(&1, received))
          end)

        flush_received(state, sid, entry, received, trailers, body_received_mono)

      {:error, :spool_failed} ->
        HeldBytesBudget.release(Map.get(entry, :request_held_claim))
        state = send_inbound_rst(state, sid, @h2_internal_error)
        release_stream(state, sid, termination: {:proxy_error, :internal_error})
    end
  end

  # The body held for the stream: the spool's (a `Plugin.Body`) for a
  # `:transform` hold, the DATA kept in memory otherwise.
  defp received_body(%{spool: %BodySpool{} = spool}), do: BodySpool.to_body(spool)
  defp received_body(entry), do: {:ok, IO.iodata_to_binary(Enum.reverse(entry.deferred_data))}

  defp flush_received(state, sid, entry, received, trailers, body_received_mono) do
    rewrite_held_request_body(state, sid, entry.deferred_headers, received, fn state,
                                                                               headers,
                                                                               buffered ->
      HeldBytesBudget.release(Map.get(entry, :request_held_claim))
      state = hold_rewritten(state, sid, buffered)

      # A request body step answered or failed: no upstream contact.
      case PipelineHook.stop(pending_exchange(state, sid)) do
        nil ->
          flush_rewritten_to_upstream(
            state,
            sid,
            headers,
            buffered,
            received,
            trailers,
            body_received_mono
          )

        stop ->
          serve_held_answer(state, sid, headers, stop)
      end
    end)
  end

  defp flush_rewritten_to_upstream(
         state,
         sid,
         headers,
         buffered,
         received,
         trailers,
         body_received_mono
       ) do
    held = state.streams |> Map.get(sid, %{}) |> Map.get(:held_bodies, [])
    state = %{state | streams: Map.delete(state.streams, sid)}
    state = %{state | streams_total: state.streams_total - 1}

    # open_upstream_stream with end_stream:false (HEADERS only), then push
    # the buffered DATA. END_STREAM rides on the final DATA frame, or — when
    # the request ended in trailing HEADERS — on the forwarded trailers
    # (normal H2 trailer semantics; the body must be fully dispatched first).
    state = state |> open_held_upstream_stream(sid, headers) |> put_held_bodies(sid, held)

    case Map.fetch(state.streams, sid) do
      {:ok, %{handle: handle}} when not is_nil(handle) ->
        # Recorded first: an upload that finishes at once removes its file.
        state = record_deferred_request(state, sid, received, trailers, body_received_mono)

        if body_bytes(buffered) > source_high_water(state) do
          start_upload(state, sid, {:holder, handle}, buffered, trailers)
        else
          send_deferred_via_holder(handle, sid, buffered, trailers)
          state
        end

      {:ok, %{bridge_translator: %{pid: pid} = translator}} when is_pid(pid) ->
        # The dispatch routed to the H2→H1 bridge (tenant has no H2
        # outbound, explicit cross-protocol opt-in, or :force_on). Feed the
        # translator the buffered body — and the trailers when present —
        # exactly like the live DATA/trailers handlers do. Without this
        # branch the buffered request body was silently dropped and the
        # translator waited for a body that never came.
        state = record_deferred_request(state, sid, received, trailers, body_received_mono)

        if body_bytes(buffered) > source_high_water(state) do
          start_upload(state, sid, {:bridge, translator}, buffered, trailers)
        else
          send_deferred_via_bridge(translator, buffered, trailers)
          state
        end

      _ ->
        # open_upstream_stream already RST'd on failure; nothing to flush.
        state
    end
  end

  # Async forward — failures surface as a {:send_error, _} event handled in
  # `dispatch_to_inbound/3` (see the send-path note above).
  # A held body at most `source_high_water/1` goes in one send; a larger one
  # is paced (`start_upload/5`).
  defp send_deferred_via_holder(handle, sid, {:inline, buffered}, trailers),
    do: send_deferred_via_holder(handle, sid, buffered, trailers)

  defp send_deferred_via_holder(handle, sid, {:file, _path, _size} = buffered, trailers),
    do: send_deferred_via_holder(handle, sid, Body.read(buffered), trailers)

  defp send_deferred_via_holder(handle, _sid, buffered, nil) do
    :ok = H2ConnectionHolder.send_data_async(handle, buffered, true)
  end

  defp send_deferred_via_holder(handle, sid, buffered, decoded) do
    # Body first WITHOUT END_STREAM (skipped when empty — a zero-length
    # non-final DATA frame buys nothing), then the trailers HEADERS carries
    # END_STREAM (`send_trailers/2` sets it).
    if byte_size(buffered) > 0 do
      :ok = H2ConnectionHolder.send_data_async(handle, buffered, false)
    end

    case H2ConnectionHolder.send_trailers(handle, decoded) do
      :ok ->
        :ok

      {:error, reason} ->
        # The holder tears the stream down on send failures and
        # announces it via {:rst_stream, _}/{:send_error, _} events,
        # which release our entry — just surface the error here.
        Logger.warning(
          "[H2HolderCodec] deferred trailers send failed sid=#{sid}: #{inspect(reason)}"
        )
    end
  end

  # A held body goes to the upstream paced by what it has taken: the
  # holder's `{:data_sent, n}` (`dispatch_to_inbound/3`) or the H2→H1
  # bridge's `{:ack_recv, n}`. At most a quarter of the per-stream cap
  # (1 MiB at most) waits in the holder's queue or the translator's mailbox
  # at a time, so a body larger than the holder's queue is never reset and
  # the translator never holds it whole. END_STREAM rides on the last chunk,
  # or on the trailers after it. `sink`: `{:holder, handle}` or
  # `{:bridge, translator}`.
  #
  # A `follow` upload is the held start of a body that went over its hold
  # with the client still sending (`flush_overcap_body/4`): the live DATA
  # and trailers that arrive meanwhile wait behind it, in its `tail` and
  # `trailers` (`queue_behind_upload/5`), and go once it is sent; its own
  # chunks never carry END_STREAM. `follow` is whether the client's
  # END_STREAM came already.
  defp start_upload(state, sid, sink, body, trailers, follow \\ nil) do
    case open_source(body) do
      {:ok, source} ->
        upload = Map.merge(source, %{in_flight: 0, trailers: trailers, sink: sink})

        upload =
          if is_nil(follow),
            do: upload,
            else: Map.merge(upload, %{follow?: true, tail: [], end_stream?: follow})

        state
        |> update_stream_entry(sid, &Map.put(&1, :upload, upload))
        |> pump_upload(sid)

      {:error, reason} ->
        Logger.error("[H2HolderCodec] held body cannot be read: #{inspect(reason)}")
        state = send_inbound_rst(state, sid, @h2_internal_error)
        release_stream(state, sid, termination: {:proxy_error, :internal_error})
    end
  end

  defp pump_upload(state, sid) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{upload: %{} = upload}} ->
        upload = upload_chunks(upload, source_high_water(state), sid)

        update_stream_entry(state, sid, fn entry ->
          if upload, do: Map.put(entry, :upload, upload), else: Map.delete(entry, :upload)
        end)

      _ ->
        state
    end
  end

  # Sends the next chunks while under `high`; nil once the body (and the
  # trailers) are handed to the holder.
  defp upload_chunks(%{remaining: 0} = upload, _high, sid) do
    close_source(upload)
    send_upload_tail(upload)
    if upload.trailers, do: send_upload_trailers(upload, sid)
    nil
  end

  defp upload_chunks(%{in_flight: in_flight} = upload, high, _sid) when in_flight >= high,
    do: upload

  defp upload_chunks(upload, high, sid) do
    case read_source(upload, min(@source_chunk, upload.remaining)) do
      {{:ok, bytes}, upload} ->
        remaining = upload.remaining - byte_size(bytes)
        end_stream? = remaining == 0 and is_nil(upload.trailers) and not follow?(upload)
        upload_send(upload.sink, bytes, end_stream?)

        upload = %{upload | remaining: remaining, in_flight: upload.in_flight + byte_size(bytes)}
        upload_chunks(upload, high, sid)

      {other, upload} ->
        # The holder's stream is reset with the release that follows the
        # upstream's answer or its own error event.
        Logger.error("[H2HolderCodec] held body read failed sid=#{sid}: #{inspect(other)}")
        close_source(upload)
        upload_abort(upload.sink)
        nil
    end
  end

  defp follow?(upload), do: Map.get(upload, :follow?, false)

  # What a `follow` upload kept behind it: the live DATA, END_STREAM on it
  # when the client ended (and sent no trailers, which carry it then).
  defp send_upload_tail(%{follow?: true} = upload) do
    tail = IO.iodata_to_binary(upload.tail)
    end_stream? = upload.end_stream? and is_nil(upload.trailers)
    if tail != <<>> or end_stream?, do: upload_send(upload.sink, tail, end_stream?)
    :ok
  end

  defp send_upload_tail(_upload), do: :ok

  # Live DATA of a stream whose held start is still uploading
  # (`start_upload/6`'s `follow`): it waits in the upload's tail, recorded
  # and paced as if sent. On the holder its credit is held until the holder
  # writes it, as for any DATA; on the bridge the translator's ack credits.
  defp queue_behind_upload(state, sid, entry, payload, end_stream?) do
    upload = %{
      entry.upload
      | tail: [entry.upload.tail | payload],
        end_stream?: entry.upload.end_stream? or end_stream?
    }

    entry =
      %{entry | rec: Recording.capture_request_data(entry.rec, payload)}
      |> Map.put(:upload, upload)
      |> progress_body_floor(byte_size(payload), end_stream?)

    entry =
      if is_nil(Map.get(entry, :handle)),
        do: Map.put(entry, :inbound_done?, Map.get(entry, :inbound_done?, false) or end_stream?),
        else: entry |> hold_stream_credit(byte_size(payload)) |> keep_for_renewal(payload)

    %{state | streams: Map.put(state.streams, sid, entry)}
  end

  defp upload_send({:holder, handle}, bytes, end_stream?),
    do: :ok = H2ConnectionHolder.send_data_async(handle, bytes, end_stream?)

  defp upload_send({:bridge, translator}, bytes, end_stream?),
    do: H2ToH1Translator.feed_body(translator, bytes, end_stream?)

  # The upstream half cannot be completed: the holder's stream is reset; a
  # bridge translator gets no END_STREAM and ends at its idle guard.
  defp upload_abort({:holder, handle}),
    do: H2ConnectionHolder.reset_stream(handle, @h2_internal_error)

  defp upload_abort({:bridge, _translator}), do: :ok

  defp send_upload_trailers(%{sink: {:bridge, translator}} = upload, _sid),
    do: H2ToH1Translator.feed_trailers(translator, upload.trailers)

  defp send_upload_trailers(%{sink: {:holder, handle}} = upload, sid) do
    case H2ConnectionHolder.send_trailers(handle, upload.trailers) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[H2HolderCodec] deferred trailers send failed sid=#{sid}: #{inspect(reason)}"
        )
    end
  end

  defp upload_sent(state, sid, nbytes) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{upload: %{in_flight: in_flight} = upload}} ->
        state
        |> update_stream_entry(
          sid,
          &Map.put(&1, :upload, %{upload | in_flight: max(in_flight - nbytes, 0)})
        )
        |> pump_upload(sid)

      _ ->
        state
    end
  end

  # A held body in a file is fed 64 KiB at a time, read as it is fed.
  defp send_deferred_via_bridge(translator, buffered, trailers) when is_tuple(buffered) do
    buffered
    |> Body.stream()
    |> Enum.each(&H2ToH1Translator.feed_body(translator, &1, false))

    case trailers do
      nil -> H2ToH1Translator.feed_body(translator, <<>>, true)
      decoded -> H2ToH1Translator.feed_trailers(translator, decoded)
    end
  end

  defp send_deferred_via_bridge(translator, buffered, nil) do
    H2ToH1Translator.feed_body(translator, buffered, true)
  end

  defp send_deferred_via_bridge(translator, buffered, decoded) do
    if byte_size(buffered) > 0 do
      H2ToH1Translator.feed_body(translator, buffered, false)
    end

    H2ToH1Translator.feed_trailers(translator, decoded)
  end

  # Record the request body bytes we'd have captured incrementally, plus the
  # trailing HEADERS when the request ended in trailers. `body_received_mono`
  # is the END_STREAM-receipt stamp from `dispatch_deferred_end_stream/3` —
  # the capture itself runs after TestExecutor evaluation and the upstream
  # stream open, which are not upload time.
  defp record_deferred_request(state, sid, buffered, trailers, body_received_mono) do
    update_stream_rec(state, sid, fn rec ->
      rec = capture_request_body(rec, buffered, body_received_mono)
      if trailers, do: Recording.append_request_headers(rec, trailers), else: rec
    end)
  end

  # A held body (`Plugin.Body`) into the recording chunk by chunk.
  defp capture_request_body(rec, body, at) when is_binary(body),
    do: Recording.capture_request_data(rec, body, at)

  defp capture_request_body(rec, body, at),
    do: body |> Body.stream() |> Enum.reduce(rec, &Recording.capture_request_data(&2, &1, at))

  # The rewritten body the stream sends, and the request body a response
  # step keeps (`Runner.keep_request_body?/1`), released with the stream.
  defp hold_rewritten(state, sid, buffered) do
    kept = pending_exchange(state, sid) |> Map.get(:request_body)

    update_stream_entry(state, sid, fn entry ->
      Map.update(entry, :held_bodies, [], fn held ->
        held |> hold_body(buffered) |> hold_body(kept) |> Enum.uniq()
      end)
    end)
  end

  defp put_held_bodies(state, _sid, []), do: state

  defp put_held_bodies(state, sid, held) do
    if Map.has_key?(state.streams, sid) do
      update_stream_entry(state, sid, &Map.put(&1, :held_bodies, held))
    else
      # The upstream stream did not open: nothing will send these.
      Enum.each(held, &release_if_file/1)
      state
    end
  end

  defp update_stream_rec(state, sid, fun) do
    case Map.fetch(state.streams, sid) do
      {:ok, entry} ->
        %{state | streams: Map.put(state.streams, sid, %{entry | rec: fun.(entry.rec)})}

      :error ->
        state
    end
  end

  ## ── Pipelines.Engine integration (T010) ──────────────────────────────

  defp run_pipeline_engine(%{tenant_id: nil}, _headers, _end_stream?, _ids),
    do: {:unchanged, empty_metadata()}

  # Returns `{:unchanged, metadata}`, `{:transformed, headers, metadata}`,
  # or `:read_body` when a rule's body condition decides
  # (`Pipelines.BodyMatch`): the stream is then held for its body and the
  # rules applied at END_STREAM (`pipelines_with_body/4`).
  defp run_pipeline_engine(state, decoded_headers, end_stream?, ids) do
    pipeline_request = pipeline_request_for(state, decoded_headers, end_stream?, ids)

    decide_stream(
      pipeline_request,
      state.tenant_id,
      end_stream?,
      [],
      decoded_headers
    )
  end

  # The decision, and, when a rule's body condition decides on a body that
  # cannot be held (`dispatch_pipelines_body/3`), the rules again with body
  # conditions failing, in the same process: `{:body_unread, outcome}`.
  defp decide_stream(pipeline_request, tenant_id, end_stream?, opts, decoded_headers) do
    case decide_outcome(pipeline_request, tenant_id, end_stream?, opts, decoded_headers) do
      :read_body ->
        if body_holdable?(decoded_headers, TestHook.cap_bytes(tenant_id)),
          do: :read_body,
          else:
            {:body_unread,
             body_outcome(pipeline_request, tenant_id, :unavailable, opts, decoded_headers)}

      outcome ->
        outcome
    end
  end

  # The engine's decision for a request, as `continue_decided/6` takes it.
  # Shared by the inline path and the decision task (`start_decision/5`),
  # so a raise, a throw or an exit of the engine is the same outcome in
  # both: logged, and the request goes on unchanged.
  defp decide_outcome(pipeline_request, tenant_id, end_stream?, opts, decoded_headers) do
    case PipelineHook.decide(pipeline_request, tenant_id, not end_stream?, opts) do
      {:head, decision} -> pipeline_outcome(decision, decoded_headers, pipeline_request)
      :read_body -> :read_body
    end
  catch
    kind, reason ->
      Logger.warning(
        "[H2HolderCodec] Pipelines.Engine error: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )

      decision_errored(pipeline_request)
  end

  # The rules again, for a stream held for its body: `match_body` is
  # `{:ok, decoded}`, or `:unavailable` when the body could not be read, and
  # then body conditions fail. `decoded_headers` are the client's own, from
  # before any rule ran.
  defp pipelines_with_body(
         %{tenant_id: nil},
         _decoded_headers,
         _end_stream?,
         _match_body,
         _ids
       ),
       do: {:unchanged, empty_metadata()}

  defp pipelines_with_body(state, decoded_headers, end_stream?, match_body, ids) do
    state
    |> pipeline_request_for(decoded_headers, end_stream?, ids)
    |> body_outcome(state.tenant_id, match_body, [], decoded_headers)
  end

  # The rules on a request whose body is `match_body`, in whatever process
  # runs them: the loop, the decision's task or a held body's
  # (`apply_pipelines_to_held_stream/5`).
  defp body_outcome(pipeline_request, tenant_id, match_body, opts, decoded_headers) do
    pipeline_request
    |> PipelineHook.with_body(tenant_id, match_body, opts)
    |> pipeline_outcome(decoded_headers, pipeline_request)
  rescue
    e ->
      Logger.warning(
        "[H2HolderCodec] Pipelines.Engine error: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      decision_errored(pipeline_request)
  end

  # A decision that raised: the stream goes on as if no pipeline matched,
  # under the settings of the environment it runs in; a draft call is answered
  # as a decision that failed.
  defp decision_errored(pipeline_request) do
    tracked = PipelineHook.decision_errored(pipeline_request)
    {:unchanged, ExchangeMetadata.from_engine(empty_metadata(), tracked, [])}
  end

  # `id` is the stream's exchange id (`do_dispatch_new_stream/4`): a failing
  # step's log line and telemetry name the exchange by it
  # (`Pipelines.Runner`), in the request phase from the request and in the
  # later ones from the execution data the engine builds from it.
  # `secret_token` is what the steps stamp their secret references with.
  defp pipeline_request_for(state, decoded_headers, end_stream?, ids) do
    state
    |> build_pipeline_request(decoded_headers)
    |> put_has_body(decoded_headers, end_stream?)
    |> Map.put(:id, ids.record_id)
    # The decision may run in a task (`start_decision/5`): a cache flight
    # it leads is led in this process's name (`Runner.flight_owner/1`).
    |> Map.put(:pipeline_owner, self())
    |> Map.put(:secret_token, ids.secret_token)
    # The trace, when it is not the stream's own id: a Request step's call
    # inherits it, with the flags and `tracestate` it arrived with.
    |> Map.put(:trace_id, Map.get(ids, :trace_id))
    |> Map.put(:trace_flags, Map.get(ids, :trace_flags))
    |> Map.put(:tracestate, Map.get(ids, :tracestate))
    |> Map.put(:auth_info, Map.get(ids, :auth_info) || Map.get(state, :auth_info))
  end

  defp pipeline_outcome({:unchanged, tracked, applied}, _decoded_headers, _original),
    do: {:unchanged, ExchangeMetadata.from_engine(%ExchangeMetadata{}, tracked, applied)}

  # A request the pipelines changed keeps its head as the client sent it
  # (`original`, the engine's input) for the recording, so the exchange can
  # show it and the editor's preview start from it.
  defp pipeline_outcome({:transformed, mutated_req, applied}, decoded_headers, original),
    do:
      {:transformed, pipeline_request_to_h2_headers(mutated_req, decoded_headers),
       %{
         ExchangeMetadata.from_engine(%ExchangeMetadata{}, mutated_req, applied)
         | original_request: OriginalRequest.from_pipeline_request(original)
       }
       |> ExchangeMetadata.put(:target_rewritten, ForwardedTarget.moved?(original, mutated_req))}

  defp empty_metadata, do: %ExchangeMetadata{}

  # A matched pipeline's configuration directive for this stream, out of
  # the metadata stashed at dispatch (`%{}` unless a Configuration step
  # sets one — `Runner.merge_directives/1`). Consulted where the
  # tenant setting it replaces is read: the request-body floor, the bridge
  # translator's idle guard, and the bridge-or-holder decision.
  defp stream_override(state, sid, key), do: entry_override(pending_meta_for(state, sid), key)

  # The same lookup on a pending-meta entry a caller already holds.
  defp entry_override(%{metadata: %ExchangeMetadata{directives: directives}}, key),
    do: Map.get(directives, key)

  defp entry_override(_entry, _key), do: nil

  # The response head through the response steps of the applied pipelines,
  # then to the client or the answer that replaces it
  # (`response_head_or_answer/5`). The stream's pipeline meta carries the
  # steps' response outcomes for the pipeline executions
  # (`Pipelines.StepOutcomes`).
  #
  # Only the final response head (the block carrying `:status`) runs the
  # steps. The holder delivers upstream trailers as an end-of-stream
  # `{:headers, decoded, true}` without `:status`; running the steps there
  # too would put a `set` header into the trailers, replace the recorded
  # `original_response` with the trailer list and record the outcomes again.
  #
  # The steps run in a task the loop does not wait for (`start_phase/6`):
  # what the upstream sends meanwhile queues behind them. A matched
  # pipeline with no response step to run starts none.
  defp response_head_through_steps(state, sid, decoded, end_stream?) do
    case Map.get(state.streams, sid) do
      %{metadata: %ExchangeMetadata{pipelines: [_ | _] = applied}} ->
        if find_pseudo(decoded, ":status") == nil,
          do: response_head_or_answer(state, sid, decoded, decoded, end_stream?),
          else: run_response_head_steps(state, sid, decoded, end_stream?, applied)

      _ ->
        response_head_or_answer(state, sid, decoded, decoded, end_stream?)
    end
  end

  # Pseudo-headers (`:status`) are split off and preserved at the front; the
  # regular headers go through the shared duplicate-preserving /
  # casing-preserving applier (`ResponsePipelineTransforms.apply/2`, extracted
  # from the bridge translator's implementation). The old map-rebuild here
  # collapsed duplicate response headers last-wins — dropping every repeated
  # `Set-Cookie` after the first whenever any rule carried
  # response_transformations.
  defp run_response_head_steps(state, sid, decoded, end_stream?, applied) do
    {pseudo, regular} =
      Enum.split_with(decoded, fn {k, _} -> String.starts_with?(k, ":") end)

    status = status_int(find_pseudo(decoded, ":status"))

    exchange =
      ResponsePipelineTransforms.with_upstream_key_exchange(
        stream_exchange(state, sid),
        upstream_key_exchange(state, sid)
      )

    steps = fn ->
      ResponsePipelineTransforms.apply_recorded(regular, applied, exchange, status)
    end

    # A step stopped at its timeout leaves the exchange with the stop that
    # answers for it.
    continue = fn state, outcome ->
      result =
        case outcome do
          {:ok, result} -> result
          {:stopped, stopped} -> {regular, %{}, stopped}
        end

      {state, transformed} =
        record_response_head_steps(state, sid, decoded, pseudo, status, result)

      response_head_or_answer(state, sid, decoded, transformed, end_stream?)
    end

    if PipelineHook.needs_phase?(applied, :response) do
      label = "[H2HolderCodec] the response steps of exchange #{inspect(Map.get(exchange, :id))}"
      start_phase(state, sid, exchange, label, steps, continue)
    else
      continue.(state, {:ok, steps.()})
    end
  end

  # The head after the steps, with the outcomes and the upstream's head
  # kept for the recording.
  #
  # A status a step wrote (`response_status` location) replaces `:status`,
  # unless it would turn a response with a body into one without (a 1xx,
  # 204 or 304) or the reverse: the body the upstream sends still follows.
  defp record_response_head_steps(
         state,
         sid,
         decoded,
         pseudo,
         status,
         {regular, outcomes, exchange}
       ) do
    pseudo =
      case ResponsePipelineTransforms.status(exchange, status) do
        ^status ->
          pseudo

        written ->
          if bodiless_status?(written) == bodiless_status?(status) do
            List.keystore(pseudo, ":status", 0, {":status", Integer.to_string(written)})
          else
            Logger.warning(
              "[H2HolderCodec] a pipeline step set status #{written} on a #{status} " <>
                "response; kept #{status}: the body framing cannot change"
            )

            pseudo
          end
      end

    transformed = pseudo ++ regular

    state =
      state
      |> put_stream_exchange(sid, exchange)
      |> note_cache_upstream_head(sid, exchange, decoded)

    %{metadata: metadata} = entry = Map.fetch!(state.streams, sid)

    if outcomes == %{} do
      {state, transformed}
    else
      metadata =
        metadata
        |> ExchangeMetadata.update_pipelines(
          &PipelineHook.record_outcomes(&1, :response, outcomes)
        )
        |> put_original_response(decoded, transformed)

      entry = %{entry | metadata: metadata}
      {%{state | streams: Map.put(state.streams, sid, entry)}, transformed}
    end
  end

  # A response cache keeping this response (spec 062 S3, S4) keeps it as
  # the upstream sent it, before the response steps: the copy rides on the
  # stream's recording accumulator, which every path that relays the body
  # feeds (`Recording.capture_response_data/2`). The upstream's end of the
  # body stores it (`finish_cache_fill/3`); every other end of the stream
  # gives it up (`release_stream/3`'s recording).
  defp note_cache_upstream_head(state, sid, exchange, decoded) do
    case {PipelineHook.response_fills(exchange), get_in(state.streams, [sid, :rec])} do
      {[_ | _] = fills, %Recording.Accumulator{}} ->
        {pseudo, regular} = Enum.split_with(decoded, fn {k, _} -> String.starts_with?(k, ":") end)
        head = %{status: status_int(find_pseudo(pseudo, ":status")), headers: regular}
        fill = PipelineHook.open_fill(fills, head)
        update_stream_entry(state, sid, &%{&1 | rec: Recording.open_cache_fill(&1.rec, fill)})

      _none ->
        state
    end
  end

  # The upstream's body ended cleanly (its last DATA, or its trailers):
  # the response cache's copy is stored, with `trailers` when they came.
  defp finish_cache_fill(state, sid, trailers \\ []) do
    case Map.get(state.streams, sid) do
      %{rec: %Recording.Accumulator{response_cache_fill: fill} = rec} = entry
      when not is_nil(fill) ->
        rec =
          rec
          |> Recording.cache_fill_trailers(trailers)
          |> Recording.finish_cache_fill()

        %{state | streams: Map.put(state.streams, sid, %{entry | rec: rec})}

      _none ->
        state
    end
  end

  # The upstream's headers, kept for the recording when a response step
  # changed them (`Proxy.OriginalResponse`); pseudo-headers are dropped
  # when it is stored.
  defp put_original_response(metadata, before_headers, after_headers) do
    case OriginalResponse.changed(before_headers, after_headers) do
      nil -> metadata
      original -> %{metadata | original_response: original}
    end
  end

  defp status_int(nil), do: nil

  defp status_int(value) do
    case Integer.parse(value) do
      {status, ""} -> status
      _ -> nil
    end
  end

  defp bodiless_status?(status), do: status in 100..199 or status in [204, 304]

  ## ── 043: a pipeline's answer in place of the upstream's response ──────

  # A response step (head phase) or a response body step answered or failed
  # before the head went to the client: the answer goes out in place of the
  # upstream's response, which the recording keeps as `original_response`;
  # the upstream side is cancelled when it is still sending. The response
  # sides outside the step that answered already ran on it, in the runner's
  # unwinding (`Pipelines.Runner.run_response/3`), so it goes out as it stands.
  defp answer_response_stream(state, sid, upstream_decoded, stop, upstream_open?) do
    {_kind, answer} = LocalAnswer.for_stop(stop)
    entry = Map.fetch!(state.streams, sid)
    status_string = Integer.to_string(answer.status)

    with_body? =
      not (response_without_content?(entry, status_string) or answer.status in 100..199)

    body = if with_body?, do: answer.body, else: <<>>

    headers =
      [{":status", status_string} | normalize_mock_headers(answer.headers)] ++
        answer_length(with_body?, body)

    state =
      if upstream_open?, do: abort_upstream_side(state, sid, @h2_cancel), else: state

    # The spy the stream carries is scored on the answer, not the upstream's
    # response it replaces.
    {state, wire_headers} =
      maybe_apply_spy_headers(state, sid, headers, spy_answer_body(entry.spy_info, body, state))

    wire_headers = put_answer_fields(state, sid, wire_headers)

    case H2HpackCodecPair.encode(state.hpack, wire_headers) do
      {:ok, header_block, hpack} ->
        state = %{state | hpack: hpack}
        state = send_inbound(state, headers_frames(state, sid, header_block, body == <<>>))
        state = if body == <<>>, do: state, else: send_mock_body_framed(state, sid, body)

        state =
          update_stream_entry(state, sid, fn entry ->
            meta =
              entry
              |> Map.get(:metadata, %ExchangeMetadata{})
              |> LocalAnswer.put_recording(stop)
              |> put_upstream_original(upstream_decoded)

            rec =
              case Map.get(entry, :rec) do
                nil -> nil
                rec -> Recording.replace_response(rec, answer.status, tl(headers), body)
              end

            entry
            |> Map.put(:metadata, meta)
            |> Map.put(:rec, rec)
            |> Map.put(:pipeline_stop, stop)
          end)

        :telemetry.execute(
          [:alternera, :streaming, :h2_holder_codec, :pipeline_answer, :served],
          %{system_time: System.system_time()},
          %{tenant_id: state.tenant_id, inbound_stream_id: sid, stop: stop.status}
        )

        release_stream(state, sid)
    end
  end

  # The upstream's response the answer replaced, kept whole; none when the
  # upstream never answered (an On error answer to an upstream failure).
  defp put_upstream_original(meta, nil), do: meta

  defp put_upstream_original(meta, upstream_decoded) do
    {status, headers} = Enum.split_with(upstream_decoded, fn {k, _} -> k == ":status" end)
    status = status_int(pseudo_value(status, ":status"))

    %{
      meta
      | original_response: OriginalResponse.replaced(original_headers_of(meta) || headers, status)
    }
  end

  defp original_headers_of(%{original_response: %{headers: headers}}), do: headers
  defp original_headers_of(_meta), do: nil

  defp update_stream_entry(state, sid, fun) do
    case Map.fetch(state.streams, sid) do
      {:ok, entry} -> %{state | streams: Map.put(state.streams, sid, fun.(entry))}
      :error -> state
    end
  end

  # The response head after the steps, or the answer that replaces it.
  # Trailers (no `:status`) never carry a stop: the steps ran on the head.
  defp response_head_or_answer(state, sid, upstream_decoded, decoded, end_stream?) do
    stop =
      if Map.has_key?(state.streams, sid) and find_pseudo(decoded, ":status") != nil,
        do: PipelineHook.stop(stream_exchange(state, sid))

    case stop do
      nil -> handle_response_headers(state, sid, decoded, end_stream?)
      stop -> answer_response_stream(state, sid, upstream_decoded, stop, not end_stream?)
    end
  end

  # If a spy matched on this stream, evaluate assertions against the
  # response headers and body we have. Mirrors
  # `HttpProxyServer.add_assertion_result_headers/2` but operates on
  # the decoded H2 response list.
  #
  # `body_bin` is the response body bytes available at evaluation
  # time. For the non-buffered fast path this is `<<>>` (body isn't
  # known at HEADERS-arrival time on the streaming path);
  # body-assertion spies buffer via `handle_response_data/4` and pass
  # the accumulated body here at end_stream.
  # Evaluate the spy's assertions once with the body bytes available
  # at this point, stash the result on the stream entry (so
  # `emit_recording/3` can persist a `test_executions` row via the
  # recorder), and return the decoded list with the
  # `alternera-test-*` headers prepended in one go.
  #
  # The two-tuple return is so callers update both `state` (with the
  # stashed spy result) and `decoded` (with the headers) atomically.
  defp maybe_apply_spy_headers(state, sid, decoded, body_bin) do
    case Map.get(state.streams, sid) do
      %{spy_info: %{} = spy_info} = entry when map_size(spy_info) > 0 ->
        response_time_us = elapsed_us(entry)

        # Shared eval (same TestExecutor call + error fallback) — see
        # `SpyInjection.evaluate/4`.
        {status, assertion_results} =
          SpyInjection.evaluate(spy_info, decoded, response_time_us, body_bin)

        state = stash_spy_result(state, sid, status, assertion_results, response_time_us)

        decoded =
          SpyInjection.finalize_response_headers(
            decoded,
            spy_info,
            status,
            assertion_results,
            Map.get(spy_info, :request_seq)
          )

        {state, decoded}

      _ ->
        {state, decoded}
    end
  end

  # A reverse site's `Server-Timing` (`Proxy.ReverseHeaders`) on a final
  # response head, after any the upstream sent: wire only, like the spy
  # headers (the recording took the head before). A trailer block carries
  # no `:status` and gets none. `total` runs from the stream's arrival,
  # `upstream` from its HEADERS' dispatch (`note_upstream_sent/2`) to the
  # upstream's response head.
  defp put_server_timing(state, sid, decoded) do
    with true <- ReverseHeaders.server_timing?(state.reverse, stream_directives(state, sid)),
         status when is_binary(status) <- find_pseudo(decoded, ":status"),
         false <- String.starts_with?(status, "1"),
         %{rec: %Recording.Accumulator{} = rec} = entry <- Map.get(state.streams, sid),
         value when is_binary(value) <- server_timing_value(state, sid, entry, rec) do
      decoded ++ [{"server-timing", value}]
    else
      _ -> decoded
    end
  end

  defp server_timing_value(state, sid, entry, rec) do
    now = System.monotonic_time(:microsecond)

    upstream_us =
      case Map.get(pending_meta_for(state, sid), :upstream_sent_mono) do
        sent when is_integer(sent) -> (rec.first_byte_mono || now) - sent
        _ -> nil
      end

    pipeline_us =
      case entry do
        %{metadata: %ExchangeMetadata{pipeline_evaluation_time_us: us}} -> us
        _ -> nil
      end

    ReverseHeaders.server_timing(%{
      total_us: rec.started_mono && now - rec.started_mono,
      pipeline_us: pipeline_us,
      upstream_us: upstream_us
    })
  end

  defp stash_spy_result(state, sid, status, assertion_results, response_time_us) do
    case Map.fetch(state.streams, sid) do
      {:ok, entry} ->
        spy_result = %{
          status: status,
          assertion_results: assertion_results,
          response_time_us: response_time_us,
          evaluation_duration_us: Map.get(assertion_results, :evaluation_duration_us, 0)
        }

        %{state | streams: Map.put(state.streams, sid, Map.put(entry, :spy_result, spy_result))}

      :error ->
        state
    end
  end

  defp elapsed_us(%{rec: %{started_mono: started}}) when is_integer(started) do
    System.monotonic_time(:microsecond) - started
  end

  defp elapsed_us(_), do: 0

  # Does the spy on this stream have any assertion that touches the
  # response body? If yes, we must hold the response HEADERS frame
  # and accumulate DATA until end_stream so `Evaluator.evaluate/4`
  # sees the real body. Shared walker lives in `SpyInjection`.
  defp spy_needs_body_buffering?(state, sid) do
    case Map.get(state.streams, sid) do
      %{spy_info: %{assertions: assertions}} -> SpyInjection.assertions_touch_body?(assertions)
      _ -> false
    end
  end

  ## ── unified response dispatch (holder + bridge) ───────────────────────
  #
  # Both the H2 holder upstream events and the bridge translator's
  # response events land here. Spies with body-touching assertions
  # buffer the response HEADERS + DATA until end_stream so the real
  # body bytes flow into `Evaluator.evaluate/4`. All other streams
  # take the original passthrough flow (HEADERS → DATA → END_STREAM
  # forwarded as they arrive).

  defp handle_response_headers(state, sid, decoded, end_stream?) do
    cond do
      end_stream? and spy_buffering?(state, sid) ->
        # Trailing HEADERS while we're buffering the response for a
        # body-assertion spy: the buffered head + body must flush FIRST
        # (with the spy evaluated against the buffered body), then the
        # trailers go out as the final HEADERS. Checking bare `end_stream?`
        # first sent the trailers block (no `:status`) as the FIRST HEADERS
        # on the inbound stream, dropped the buffered head+body, and
        # evaluated the spy against `<<>>`.
        finish_spy_buffering_with_trailers(state, sid, decoded)

      end_stream? ->
        emit_end_stream_headers(state, sid, decoded)

      true ->
        # A pipeline's response body transformation holds the body the way a
        # body-assertion spy does (`response_body_rewrite/3`); the spy, if
        # any, evaluates the rewritten body (`flush_spy_buffer/7`).
        {state, rewrite} = response_body_rewrite(state, sid, decoded)
        emit_or_hold_response(state, sid, decoded, rewrite)
    end
  end

  # Trailers after a streamed body: the steps' last piece goes first. A
  # head that ends the stream (no body) and trailers both end the
  # upstream's body: a response cache keeps it then.
  defp emit_end_stream_headers(state, sid, decoded) do
    trailers = if find_pseudo(decoded, ":status"), do: [], else: trailer_pairs(decoded)

    if streaming_response?(state, sid) do
      state = finish_streamed_response(state, sid, <<>>, false)

      # A filter that could not finish reset the stream: no trailers then.
      if Map.has_key?(state.streams, sid),
        do:
          state
          |> finish_cache_fill(sid, trailers)
          |> emit_response_headers_without_body(sid, decoded),
        else: state
    else
      state
      |> finish_cache_fill(sid, trailers)
      |> emit_response_headers_without_body(sid, decoded)
    end
  end

  defp emit_or_hold_response(state, sid, decoded, rewrite) do
    cond do
      # A step that requires the body failed because it could not be held.
      stop = PipelineHook.stop(stream_exchange(state, sid)) ->
        answer_response_stream(state, sid, decoded, stop, true)

      plan = get_in(state.streams, [sid, :response_stream]) ->
        begin_streamed_response(state, sid, decoded, plan)

      rewrite != [] or spy_needs_body_buffering?(state, sid) ->
        begin_spy_buffering(state, sid, decoded, rewrite)

      true ->
        do_emit_response_headers(state, sid, decoded, false)
    end
  end

  ## ── Response body phase (pipeline steps) ──────────────────────────

  # The applied pipelines with a step that asks for the response body, when
  # it is to be rewritten for this response: `{state, pipelines}`, with
  # `[]` when there are none or the response is not rewritten (the setting
  # is off; a response that carries no body — a HEAD, a 204, a 304 — even
  # when the upstream ends it with an empty DATA frame rather than on the
  # HEADERS; a 206, whose body is a part of a representation; an event
  # stream, which never ends). A skip is noted on the pipeline execution.
  defp response_body_rewrite(state, sid, decoded) do
    case response_transformations(state, sid) do
      [] ->
        {state, []}

      transformations ->
        case response_skip_reason(state, sid, decoded) do
          nil ->
            case stream_response(state, sid, decoded, transformations) do
              {:stream, plan} ->
                {update_stream_entry(state, sid, &Map.put(&1, :response_stream, plan)), []}

              {:hold, _reason} ->
                claim_response_hold(state, sid, decoded, transformations)
            end

          # A response without a body by the protocol has nothing to check;
          # only a Respond or Fail after a body step runs.
          %Unheld{kind: :absent} = unheld ->
            {bodiless_response_body(state, sid, decoded, transformations, unheld.reason), []}

          unheld ->
            {unheld_response_body(state, sid, decoded, transformations, unheld), []}
        end
    end
  end

  # Whether the response body streams through its steps instead of being
  # held (`BodyRewrite.stream_or_hold/6`): never under a spy that checks the
  # body, which evaluates the body the client gets as a whole.
  defp stream_response(state, sid, decoded, transformations) do
    if spy_needs_body_buffering?(state, sid) do
      {:hold, "a spy checks the body"}
    else
      BodyRewrite.stream_or_hold(
        transformations,
        :response,
        h2_header_value(decoded, "content-encoding"),
        h2_header_value(decoded, "content-type"),
        stream_exchange(state, sid),
        hold: response_hold(state, %{response_rewrite: transformations})
      )
    end
  end

  defp streaming_response?(state, sid),
    do: Map.has_key?(Map.get(state.streams, sid) || %{}, :response_filters)

  # A response whose body steps all stream: the HEADERS go out at once
  # without a `content-length` (the body's length is not known yet), with
  # the content type a step set; each DATA payload then goes through the
  # steps' filters to the client (`handle_response_data/4`). Nothing is
  # held. The recording keeps the body as it came and, past it, the body as
  # sent, teed into a spool (`streamed-response`).
  defp begin_streamed_response(state, sid, decoded, plan) do
    typed =
      decoded
      |> Enum.reject(fn {name, _value} -> HeaderUtils.lower?(name, "content-length") end)
      |> BodyRewrite.put_content_type(plan.content_type)

    case PipelineHook.stream_start(plan.filters) do
      {:error, failure} ->
        stream_failed(state, sid, :response, plan, failure)

      {first, filters} ->
        start_streamed_response(state, sid, decoded, plan, typed, {first, filters})
    end
  end

  defp start_streamed_response(state, sid, decoded, plan, typed, {first, filters}) do
    rec? = get_in(state.streams, [sid, :rec]) != nil
    recorded_type = plan.content_type || h2_header_value(decoded, "content-type")

    spool =
      if rec?,
        do: BodySpool.open(recorded_spool_opts(state, sid, "streamed-response", decoded))

    state
    |> record_response_content_type(sid, decoded, typed, plan.content_type)
    |> put_stream_exchange(sid, plan.exchange)
    |> update_stream_entry(sid, fn entry ->
      entry
      |> Map.delete(:response_stream)
      |> Map.merge(%{
        response_filters: filters,
        streamed_plan: Map.put(plan, :recorded_type, recorded_type),
        streamed_spool: spool,
        uncredited_input: 0
      })
    end)
    |> do_emit_response_headers(sid, typed, false)
    |> send_streamed_piece(sid, first)
  end

  defp send_streamed_piece(state, sid, <<>>), do: keep_spool_fresh(state, sid, :streamed_spool)

  defp send_streamed_piece(state, sid, bytes) do
    state
    |> feed_streamed_spool(sid, bytes)
    |> send_data_with_flow_control(sid, bytes, false)
  end

  # A piece the filters let nothing out of moves no write's time, so the
  # stream's spool is kept fresh by hand (`BodySpool.keep_fresh/1`) while
  # the stream is open, or the sweep would take a body still being written.
  defp keep_spool_fresh(state, sid, key) do
    update_stream_entry(state, sid, fn
      %{^key => %BodySpool{} = spool} = entry -> %{entry | key => BodySpool.keep_fresh(spool)}
      entry -> entry
    end)
  end

  # The body as sent, for the recording; a spool that fails loses only that
  # (it logged why), never the client's bytes.
  defp feed_streamed_spool(state, _sid, <<>>), do: state

  defp feed_streamed_spool(state, sid, bytes) do
    update_stream_entry(state, sid, fn
      %{streamed_spool: %BodySpool{} = spool} = entry ->
        case BodySpool.feed(spool, bytes) do
          {:ok, spool} -> %{entry | streamed_spool: spool}
          {:error, _cause, _recovered} -> %{entry | streamed_spool: nil}
        end

      entry ->
        entry
    end)
  end

  # The filters' last piece after `out`, the outcomes and the body as sent
  # on the stream's pipeline meta (as `rewrite_buffered_response/5` puts a
  # held body's), END_STREAM on the last DATA unless trailers follow.
  defp finish_streamed_response(state, sid, out, end_stream?) do
    entry = Map.fetch!(state.streams, sid)

    case PipelineHook.stream_finish(entry.response_filters) do
      {:error, failure} ->
        stream_failed(state, sid, :response, entry.streamed_plan, failure)

      {last, summaries} ->
        finished_streamed_response(state, sid, entry, {out, end_stream?}, {last, summaries})
    end
  end

  defp finished_streamed_response(state, sid, entry, {out, end_stream?}, {last, summaries}) do
    plan = entry.streamed_plan
    state = feed_streamed_spool(state, sid, out <> last)
    spool = get_in(state.streams, [sid, :streamed_spool])
    outcomes = PipelineHook.stream_outcomes(plan.outcomes, summaries)

    state =
      state
      |> record_response_body_outcome(sid, {:streamed, outcomes})
      |> update_stream_entry(
        sid,
        &Map.drop(&1, [:response_filters, :streamed_plan, :streamed_spool])
      )
      |> put_streamed_response_body(sid, spool, plan.recorded_type)
      |> send_data_with_flow_control(sid, out <> last, end_stream?)

    if end_stream?,
      do: state |> finish_cache_fill(sid) |> release_when_end_stream(sid, true),
      else: state
  end

  defp put_streamed_response_body(state, _sid, nil, _type), do: state

  defp put_streamed_response_body(state, sid, spool, type) do
    case BodySpool.to_recorded_body(spool) do
      {:ok, body, size} ->
        state
        |> update_stream_entry(
          sid,
          &Map.update(&1, :held_bodies, hold_body([], body), fn held -> hold_body(held, body) end)
        )
        |> put_rewritten_response_meta(sid, body, type, size)

      {:error, :spool_failed} ->
        state
    end
  end

  # The response body is held for the steps only when the instance's
  # held-bytes budget takes the claim; it is released when the buffer is
  # flushed (`flush_spy_buffer/7`) or the stream goes.
  defp claim_response_hold(state, sid, decoded, transformations) do
    hold =
      state
      |> response_hold(%{response_rewrite: transformations})
      |> Map.put(:spool, spool_opts(state, sid, :response, decoded))

    declared = BodyRewrite.declared_length(decoded)

    case BodyRewrite.claim_hold(hold, declared) do
      # A declared length over a refusing hold: refused before the body is
      # read; `handle_response_headers` answers the stop.
      {:ok, claim, hold}
      when hold.over_limit == :refuse and is_integer(declared) and declared > hold.cap ->
        HeldBytesBudget.release(claim)
        {refused_response_body(state, sid, decoded, transformations, hold), []}

      {:ok, claim, hold} ->
        state =
          state
          |> put_held_claim(sid, :response_held_claim, claim)
          |> update_stream_entry(sid, &Map.put(&1, :response_hold, hold))

        {state, transformations}

      {:error, :budget_exhausted} ->
        {unheld_response_body(state, sid, decoded, transformations, Unheld.budget()), []}
    end
  end

  # Why the response body is not held (`BodyRewrite.Unheld`), or nil. A
  # response without a body by the protocol comes first: it has nothing to
  # hold, whatever the setting, and is never refused.
  defp response_skip_reason(state, sid, decoded) do
    status = find_pseudo(decoded, ":status")
    content_type = h2_header_value(decoded, "content-type")

    cond do
      response_without_content?(Map.get(state.streams, sid, %{}), status) ->
        Unheld.no_body(:response)

      not Alternera.Settings.body_transformations_enabled?(state.tenant_id) ->
        Unheld.transformations_off()

      status == "206" ->
        Unheld.partial()

      String.starts_with?(HeaderUtils.lower_value(content_type || ""), "text/event-stream") ->
        Unheld.event_stream(content_type)

      true ->
        nil
    end
  end

  # A response body not held for the steps: a step that requires it
  # (Validate) fails instead of being skipped (`BodyRewrite.unheld/5`), and
  # the head arm answers from the stream's stop before the head goes out.
  defp unheld_response_body(state, sid, decoded, pipelines, reason) do
    content_type = h2_header_value(decoded, "content-type")

    pipelines
    |> BodyRewrite.unheld(:response, reason, content_type, stream_exchange(state, sid))
    |> settle_response_without_body(state, sid)
  end

  defp refused_response_body(state, sid, decoded, pipelines, hold) do
    content_type = h2_header_value(decoded, "content-type")

    pipelines
    |> BodyRewrite.refused(:response, hold, content_type, stream_exchange(state, sid))
    |> settle_response_without_body(state, sid)
  end

  defp bodiless_response_body(state, sid, decoded, pipelines, reason) do
    content_type = h2_header_value(decoded, "content-type")

    pipelines
    |> BodyRewrite.bodiless(:response, reason, content_type, stream_exchange(state, sid))
    |> settle_response_without_body(state, sid)
  end

  defp settle_response_without_body({:skip, reason}, state, sid),
    do: record_response_body_outcome(state, sid, {:skipped, reason})

  defp settle_response_without_body({:unchanged, outcomes, exchange}, state, sid) do
    state
    |> record_response_body_outcome(sid, {:unchanged, outcomes})
    |> put_stream_exchange(sid, exchange)
  end

  # No body coming — partial eval is exact. Fast path, unless a Respond or
  # Fail after a body step answered or failed.
  defp emit_response_headers_without_body(state, sid, decoded) do
    state = skip_response_rewrite_without_body(state, sid, decoded)

    case PipelineHook.stop(stream_exchange(state, sid)) do
      nil -> do_emit_response_headers(state, sid, decoded, true)
      stop -> answer_response_stream(state, sid, decoded, stop, false)
    end
  end

  # A final response HEADERS with END_STREAM has no body to rewrite; a
  # Respond or Fail after a body step still runs (`BodyRewrite.bodiless/5`).
  defp skip_response_rewrite_without_body(state, sid, decoded) do
    case response_transformations(state, sid) do
      [_ | _] = transformations ->
        if find_pseudo(decoded, ":status") != nil,
          do:
            bodiless_response_body(state, sid, decoded, transformations, "response has no body"),
          else: state

      [] ->
        state
    end
  end

  defp response_transformations(state, sid) do
    case Map.get(state.streams, sid) do
      %{metadata: %ExchangeMetadata{pipelines: applied}} ->
        BodyRewrite.pipelines_for(applied, :response)

      _ ->
        []
    end
  end

  # The rewritten body to send for a fully buffered response, with its
  # headers, given to `continue` (`continue.(state, headers, body)`) once
  # the steps are done: they run in a task the loop does not wait for
  # (`start_phase/6`). A response that is not rewritten goes on as it was.
  defp rewrite_buffered_response(state, sid, entry, headers, body, continue) do
    case Map.get(entry, :response_rewrite, []) do
      [] ->
        continue.(state, headers, body)

      transformations ->
        encoding = h2_header_value(headers, "content-encoding")
        content_type = h2_header_value(headers, "content-type")
        exchange = stream_exchange(state, sid)
        hold = Map.get(entry, :response_hold) || response_hold(state, entry)

        rewrite = fn ->
          BodyRewrite.rewrite(
            body,
            encoding,
            hold,
            transformations,
            :response,
            content_type,
            exchange
          )
        end

        label = "[H2HolderCodec] the response body steps of stream #{sid}"

        start_phase(state, sid, exchange, label, rewrite, fn state, outcome ->
          {state, headers, body} =
            rewritten_response(state, sid, exchange, headers, body, outcome)

          continue.(state, headers, body)
        end)
    end
  end

  # What a buffered response body's steps came back with, as the headers
  # and body to send.
  defp rewritten_response(state, sid, exchange, headers, body, outcome) do
    content_type = h2_header_value(headers, "content-type")

    case outcome do
      {:stopped, stopped} ->
        {put_stream_exchange(state, sid, stopped), headers, body}

      {:ok, {:ok, new_body, rewritten, skipped, new_type, new_exchange}} ->
        typed = BodyRewrite.put_content_type(headers, new_type)
        changes = head_changes(exchange, new_exchange, :response)

        # A decoded body spooled apart (`BodyRewrite`) goes once sent, and
        # so does the body as sent when a coded body was compressed again
        # into a file of its own (`BodyRewrite`'s `encode/3`).
        held = [] |> hold_body(rewritten) |> hold_body(new_body) |> Enum.uniq()

        state =
          state
          |> update_stream_entry(sid, fn entry ->
            Map.update(entry, :held_bodies, held, &Enum.uniq(held ++ &1))
          end)
          |> record_response_body_outcome(sid, {:applied, skipped})
          |> put_rewritten_response_meta(sid, rewritten, new_type || content_type)
          |> record_response_content_type(sid, headers, typed, new_type)
          |> put_stream_exchange(sid, new_exchange)
          |> record_response_head_changes(sid, typed, changes)
          |> record_response_content_length(sid, body_bytes(new_body))

        sent = typed |> ExchangeHeads.apply(changes, lowercase_names: true)
        {state, put_content_length(sent, body_bytes(new_body)), new_body}

      {:ok, {:unchanged, skipped, new_exchange}} ->
        changes = head_changes(exchange, new_exchange, :response)

        state =
          state
          |> record_response_body_outcome(sid, {:unchanged, skipped})
          |> put_stream_exchange(sid, new_exchange)
          |> record_response_head_changes(sid, headers, changes)

        {state, ExchangeHeads.apply(headers, changes, lowercase_names: true), body}

      {:ok, {:skip, reason}} ->
        {skip_response_body_rewrite(state, sid, reason), headers, body}
    end
  end

  defp skip_response_body_rewrite(state, sid, reason) do
    Logger.info("[H2HolderCodec] response body transformation skipped (stream #{sid}): #{reason}")
    record_response_body_outcome(state, sid, {:skipped, reason})
  end

  # The stream entry carries the rule meta the recorder reads.
  defp record_response_body_outcome(state, sid, outcome) do
    case Map.get(state.streams, sid) do
      %{metadata: %{} = metadata} = entry ->
        metadata = BodyRewrite.record_on(metadata, :response, outcome)

        %{state | streams: Map.put(state.streams, sid, %{entry | metadata: metadata})}

      _ ->
        state
    end
  end

  defp spy_buffering?(state, sid) do
    match?(%{spy_buffering?: true}, Map.get(state.streams, sid))
  end

  # Trailing HEADERS (end_stream) arrived on a stream that buffered its
  # response for a body-assertion spy. Wire order: response head (with spy
  # result headers, evaluated against the buffered body) → buffered DATA →
  # trailers + END_STREAM, where the trailers respect the `pending_send`
  # drain contract. Mirrors `Bridge.H1ToH2Translator`'s
  # trailers-while-buffering handling.
  defp finish_spy_buffering_with_trailers(state, sid, trailers_decoded) do
    case Map.get(state.streams, sid) do
      %{spy_buffering?: true} = entry ->
        # Flush head + buffered body WITHOUT end_stream — END_STREAM rides
        # on the trailers HEADERS, after any window-queued DATA drains.
        state =
          flush_spy_buffer(
            state,
            sid,
            entry,
            entry.buffered_data,
            entry.buffered_size,
            _overflowed? = false,
            _end_stream? = false
          )

        # The trailers follow the body once its steps are done. A body
        # step's answer released the stream: no trailers follow it.
        after_phase(state, sid, fn state ->
          if Map.has_key?(state.streams, sid) do
            state =
              state
              |> capture_response_trailers_in_rec(sid, trailers_decoded)
              |> finish_cache_fill(sid)

            send_trailers_respecting_drain(state, sid, trailers_decoded)
          else
            state
          end
        end)

      _ ->
        do_emit_response_headers(state, sid, trailers_decoded, true)
    end
  end

  defp trailer_pairs(decoded),
    do: Enum.reject(decoded, fn {name, _value} -> String.starts_with?(to_string(name), ":") end)

  defp do_emit_response_headers(state, sid, decoded, end_stream?) do
    {state, decoded_with_spy} = maybe_apply_spy_headers(state, sid, decoded, <<>>)
    state = capture_response_headers_in_rec(state, sid, decoded)

    decoded_with_spy =
      state
      |> put_server_timing(sid, decoded_with_spy)
      |> then(&put_answer_fields(state, sid, &1))

    # Contract (see "End-of-stream handling" above send_data_with_flow_control):
    # an end-of-stream HEADERS on a stream whose earlier response DATA is
    # still window-queued in `pending_send` (trailers arriving as
    # `{:headers, decoded, true}`) must NOT bypass the queue — emitting it now
    # would fly past the queued DATA, and `release_stream` would drop the
    # queue. Defer it; the WINDOW_UPDATE drain path emits it when the queue
    # empties, then releases the stream.
    if end_stream? and not stream_fully_drained?(state, sid) do
      # defer_end_stream_headers releases the budget claim itself (the
      # exchange is complete; only the drain remains).
      defer_end_stream_headers(state, sid, decoded_with_spy)
    else
      case H2HpackCodecPair.encode(state.hpack, decoded_with_spy) do
        {:ok, header_block, hpack} ->
          frame = headers_frames(state, sid, header_block, end_stream?)
          state = mark_head_sent(%{state | hpack: hpack}, sid)
          state = send_inbound(state, frame)
          if end_stream?, do: release_stream(state, sid), else: state
      end
    end
  end

  # True when a decoded response HEADERS block is an interim (1xx) head.
  # Blocks without `:status` (trailers) are never interim.
  #
  # Public (`@doc false`) so the unit tests can pin the routing predicate.
  @doc false
  def interim_response_head?(decoded) do
    case Enum.find_value(decoded, fn
           {":status", v} -> v
           _ -> nil
         end) do
      <<?1, _::binary-size(2)>> -> true
      _ -> false
    end
  end

  # Emit an informational (1xx) response HEADERS frame verbatim — RFC 7540 §8.1
  # allows zero or more 1xx HEADERS before the final response. No recording
  # capture, no spy/transform evaluation, no END_STREAM, no stream release: this
  # is interim and the final response follows on the same stream. Only emitted
  # before any response DATA, so there's no `pending_send` drain to respect.
  # Silently skips if the stream is already gone (raced with RST/close).
  defp emit_interim_response_headers(state, sid, decoded) do
    if Map.has_key?(state.streams, sid) do
      case H2HpackCodecPair.encode(state.hpack, decoded) do
        {:ok, header_block, hpack} ->
          frame = headers_frames(state, sid, header_block, false)
          send_inbound(%{state | hpack: hpack}, frame)
      end
    else
      state
    end
  end

  defp begin_spy_buffering(state, sid, decoded, rewrite) do
    case Map.fetch(state.streams, sid) do
      {:ok, entry} ->
        new_entry =
          entry
          |> Map.put(:spy_buffering?, true)
          |> Map.put(:response_rewrite, rewrite)
          |> Map.put(:buffered_headers, decoded)
          |> Map.put(:buffered_data, [])
          |> Map.put(:buffered_size, 0)
          |> Map.put(:buffered_overflowed?, false)

        # Resolve the cap ONCE at buffering start — reading it per buffered
        # DATA frame copies the tenant-settings ETS map on every frame. One
        # buffer serves the spy and the response-body pipelines: the
        # tenant's cap, raised to the largest body limit among them
        # (`BodyRewrite.hold_cap/3`); a spy evaluates the body they held.
        #
        # A body the pipelines hold goes into a spool (`Proxy.BodySpool`,
        # the hold's `spool` options from `claim_response_hold/4`): in
        # memory up to the threshold, past it in a file.
        hold = Map.get(entry, :response_hold) || response_hold(state, new_entry)

        new_entry =
          new_entry
          |> Map.put(:response_hold, hold)
          |> Map.put(:spy_buffer_cap, hold.cap)
          |> Map.put(:response_spool, response_spool(hold, rewrite))

        # The recorder's accumulator still wants to see response
        # headers as soon as upstream sends them, independent of when
        # we flush them to the inbound socket.
        state = %{state | streams: Map.put(state.streams, sid, new_entry)}
        capture_response_headers_in_rec(state, sid, decoded)

      :error ->
        state
    end
  end

  defp handle_response_data(state, sid, bytes, end_stream?) do
    case Map.get(state.streams, sid) do
      %{spy_buffering?: true} = entry ->
        accumulate_spy_buffer(state, sid, entry, bytes, end_stream?)

      %{response_filters: filters} = entry ->
        state = capture_response_data_in_rec(state, sid, bytes)

        case PipelineHook.stream_chunk(filters, bytes) do
          {:error, failure} ->
            stream_failed(state, sid, :response, entry.streamed_plan, failure)

          {out, filters} ->
            state =
              update_stream_entry(state, sid, fn entry ->
                entry
                |> Map.put(:response_filters, filters)
                |> Map.update!(:uncredited_input, &(&1 + byte_size(bytes)))
              end)

            # The upstream is credited as bytes reach the client
            # (`credit_upstream_sent/3`); what the steps dropped never will, so
            # it is credited now, or a replace would stall the upstream.
            state = credit_upstream_sent(state, sid, byte_size(bytes) - byte_size(out))

            if end_stream?,
              do: finish_streamed_response(state, sid, out, true),
              else: send_streamed_piece(state, sid, out)
        end

      _ ->
        state = send_data_with_flow_control(state, sid, bytes, end_stream?)
        state = capture_response_data_in_rec(state, sid, bytes)
        state = if end_stream?, do: finish_cache_fill(state, sid), else: state
        release_when_end_stream(state, sid, end_stream?)
    end
  end

  # A buffered response over its hold is refused when the hold refuses and
  # the refusal leaves a stop (On error's answer or the 502).
  # The response steps of a body that goes past its hold, nothing sent yet:
  # refused over a refusing hold (`BodyRewrite.refused/5`), otherwise run
  # without the body (`skip_reason`, or over the hold), where a step that
  # requires it (Validate) fails (`BodyRewrite.unheld/5`). A stop they
  # leave is answered in place of the response (`answer_response_stream/5`);
  # none means the body goes on as it came.
  defp response_past_hold(state, sid, entry, skip_reason) do
    case {Map.get(entry, :response_hold), Map.get(entry, :response_rewrite, [])} do
      {_hold, []} ->
        state

      {%{over_limit: :refuse} = hold, pipelines} when is_nil(skip_reason) ->
        refused_response_body(state, sid, entry.buffered_headers, pipelines, hold)

      {hold, pipelines} ->
        unheld = skip_reason || Unheld.over_hold(hold || entry.spy_buffer_cap, :response)
        Logger.info("[H2HolderCodec] response body not held (stream #{sid}): #{unheld.reason}")
        unheld_response_body(state, sid, entry.buffered_headers, pipelines, unheld)
    end
  end

  # The buffered response went past its hold (or its spool failed,
  # `skip_reason`): answered with the stop the steps leave, the upstream
  # side cancelled, or flushed as it came (the overflow leg).
  defp over_response_hold(state, sid, entry, data, size, end_stream?, skip_reason) do
    state = response_past_hold(state, sid, entry, skip_reason)

    case PipelineHook.stop(stream_exchange(state, sid)) do
      nil ->
        cap = Map.get(entry, :spy_buffer_cap) || SpyInjection.body_cap(state.tenant_id)

        if is_nil(skip_reason) and spy_needs_body_buffering?(state, sid),
          do: emit_spy_body_truncated(state, sid, size, cap)

        flush_spy_buffer(
          state,
          sid,
          entry,
          held_data(data),
          size,
          _overflowed? = true,
          end_stream?
        )

      stop ->
        with {:spool, spool} <- data, do: BodySpool.discard(spool)
        HeldBytesBudget.release(Map.get(entry, :response_held_claim))
        answer_response_stream(state, sid, entry.buffered_headers, stop, not end_stream?)
    end
  end

  defp response_spool(%{spool: opts}, [_ | _]) when is_list(opts), do: BodySpool.open(opts)
  defp response_spool(_hold, _rewrite), do: nil

  # A held response spooling (`begin_spy_buffering/4`): each chunk goes into
  # the spool; the check against the hold, the refusal and the overflow
  # are the in-memory buffer's (below), the spooled prefix read back for an
  # overflow. A spool that fails at the spill hands back every byte fed:
  # they go out as they came, the steps bypassed ("spool failed"); one that
  # lost bytes resets the stream.
  defp accumulate_spy_buffer(
         state,
         sid,
         %{response_spool: %BodySpool{} = spool} = entry,
         bytes,
         end_stream?
       ) do
    new_size = entry.buffered_size + byte_size(bytes)

    if new_size > entry.spy_buffer_cap do
      # The chunk that went over joins the spool: the held start and it go
      # out together, from the spool, or are dropped with it on a refusal.
      entry = %{entry | response_spool: nil}

      case BodySpool.feed(spool, bytes) do
        {:ok, spool} ->
          over_response_hold(state, sid, entry, {:spool, spool}, new_size, end_stream?, nil)

        {:error, _cause, recovered} when is_binary(recovered) ->
          over_response_hold(state, sid, entry, [recovered], new_size, end_stream?, nil)

        {:error, _cause, nil} ->
          spool_lost(state, sid)
      end
    else
      spool_response_chunk(state, sid, entry, spool, bytes, end_stream?)
    end
  end

  defp accumulate_spy_buffer(state, sid, entry, bytes, end_stream?) do
    new_size = entry.buffered_size + byte_size(bytes)
    new_data = [bytes | entry.buffered_data]
    cap = Map.get(entry, :spy_buffer_cap) || SpyInjection.body_cap(state.tenant_id)

    cond do
      # Over-cap takes precedence over end_stream: a final DATA frame that both
      # completes the stream AND pushes the buffer past the cap must still be
      # treated as overflow (spy evaluated with `<<>>`, truncated telemetry
      # emitted) rather than materializing/inspecting the over-cap body. All
      # buffered bytes are still forwarded and END_STREAM still travels — pass
      # the real `end_stream?` so the final case isn't split into a dangling
      # half-open stream.
      # Over the hold, nothing sent yet (`over_response_hold/7`).
      new_size > cap ->
        over_response_hold(state, sid, entry, new_data, new_size, end_stream?, nil)

      end_stream? ->
        flush_spy_buffer(state, sid, entry, new_data, new_size, _overflowed? = false, true)

      true ->
        # Ack on accumulation: the chunk is consumed into a buffer bounded
        # by the spy cap, so withholding credit buys no backpressure — and
        # a tenant `body_inspect_max_bytes` at or above the holder's 4 MiB
        # advertised windows would stall the upstream before the buffer
        # could ever fill/flush. The flush path re-acks through the
        # write-time `ack_upstream_recv` in `try_send_data_chunks/4`;
        # holder-side acks are clamped to the stream's outstanding unacked
        # bytes, so the overlap is a no-op.
        ack_upstream_recv(state, sid, byte_size(bytes))

        updated =
          entry
          |> Map.put(:buffered_data, new_data)
          |> Map.put(:buffered_size, new_size)

        %{state | streams: Map.put(state.streams, sid, updated)}
    end
  end

  defp spool_response_chunk(state, sid, entry, spool, bytes, end_stream?) do
    new_size = entry.buffered_size + byte_size(bytes)

    case BodySpool.feed(spool, bytes) do
      {:ok, spool} when end_stream? ->
        entry = %{entry | response_spool: nil}

        case BodySpool.to_body(spool) do
          {:ok, body} ->
            flush_spy_buffer(state, sid, entry, {:held, body}, new_size, false, true)

          {:error, :spool_failed} ->
            spool_lost(state, sid)
        end

      {:ok, spool} ->
        # Ack on accumulation, as the in-memory buffer does (below).
        ack_upstream_recv(state, sid, byte_size(bytes))

        updated = %{entry | response_spool: spool, buffered_size: new_size}
        %{state | streams: Map.put(state.streams, sid, updated)}

      {:error, cause, recovered} when is_binary(recovered) ->
        entry = %{entry | response_spool: nil}

        over_response_hold(
          state,
          sid,
          entry,
          [recovered],
          new_size,
          end_stream?,
          Unheld.spool(cause)
        )

      {:error, _cause, nil} ->
        spool_lost(state, sid)
    end
  end

  defp spool_lost(state, sid) do
    state = send_inbound_rst(state, sid, @h2_internal_error)
    release_stream(state, sid, termination: {:proxy_error, :internal_error})
  end

  # What goes out of a response over its hold: the DATA kept in memory, or
  # the spool's body (`{:held, body}`), which `send_spy_buffer/7` sends
  # paced by the client's window, never read whole (the hold may be large).
  # A spool that lost bytes sends none of them.
  defp held_data({:spool, spool}) do
    case BodySpool.to_body(spool) do
      {:ok, body} -> {:held, body}
      {:error, :spool_failed} -> []
    end
  end

  defp held_data(data), do: data

  # Flush the buffered HEADERS + DATA to the inbound socket.
  #
  # When `overflowed?` is true we crossed the spy buffer cap mid-
  # stream: evaluate with `<<>>` (partial eval — matches the
  # pre-T097 fast path) so we don't pay the cost of inspecting a
  # body we couldn't have buffered anyway, then drain what we have
  # and transition the stream out of buffering mode so the rest of
  # the upstream DATA flows through normally.
  #
  # When `overflowed?` is false the buffer holds the complete
  # response body: evaluate with the real bytes and send HEADERS +
  # DATA + END_STREAM as one shot.
  #
  # The body's steps run in a task the loop does not wait for
  # (`rewrite_buffered_response/6`); the hold's claim goes back once the
  # body is out (`after_phase/3`), or with the stream.
  defp flush_spy_buffer(state, sid, entry, buffered_data_rev, size, overflowed?, end_stream?) do
    state
    |> do_flush_spy_buffer(sid, entry, buffered_data_rev, size, overflowed?, end_stream?)
    |> after_phase(sid, fn state ->
      HeldBytesBudget.release(Map.get(entry, :response_held_claim))
      state
    end)
  end

  defp do_flush_spy_buffer(
         state,
         sid,
         entry,
         buffered_data_rev,
         _buffered_size,
         overflowed?,
         end_stream?
       ) do
    body_bin =
      cond do
        overflowed? -> <<>>
        match?({:held, _}, buffered_data_rev) -> elem(buffered_data_rev, 1)
        true -> IO.iodata_to_binary(Enum.reverse(buffered_data_rev))
      end

    # A pipeline's response body transformation runs before the spy: the
    # client gets the rewritten body with its new `content-length`, the spy
    # evaluates exactly that, and the recorder below keeps the upstream's.
    # A body the rewrite skips reaches the client, and the spy, as it came.
    if overflowed? do
      send_spy_buffer(state, sid, entry, buffered_data_rev, overflowed?, end_stream?, {
        entry.buffered_headers,
        nil,
        body_bin
      })
    else
      rewrite_buffered_response(state, sid, entry, entry.buffered_headers, body_bin, fn
        state, decoded, sent_bin ->
          # A body step answered or failed: the head has not gone out yet,
          # the answer replaces the upstream's response.
          case PipelineHook.stop(stream_exchange(state, sid)) do
            nil ->
              send_spy_buffer(state, sid, entry, buffered_data_rev, overflowed?, end_stream?, {
                decoded,
                sent_bin,
                body_bin
              })

            stop ->
              answer_response_stream(state, sid, entry.buffered_headers, stop, not end_stream?)
          end
      end)
    end
  end

  defp send_spy_buffer(state, sid, entry, buffered_data_rev, overflowed?, end_stream?, {
         decoded,
         sent_bin,
         body_bin
       }) do
    {state, decoded} =
      maybe_apply_spy_headers(
        state,
        sid,
        decoded,
        spy_body(state, sid, entry, sent_bin || body_bin)
      )

    decoded = put_answer_fields(state, sid, put_server_timing(state, sid, decoded))

    # The rewrite (and the spy evaluation above) updated the stream entry in
    # `state` — its rule meta now carries the outcome and the rewritten body
    # for the recording. Carry on from that entry, not the one passed in, or
    # the store below puts the stale one back.
    entry = Map.get(state.streams, sid, entry)

    case H2HpackCodecPair.encode(state.hpack, decoded) do
      {:ok, header_block, hpack} ->
        state = %{state | hpack: hpack}
        # Always send HEADERS without end_stream; end_stream travels
        # on the final DATA frame (or on the empty DATA frame when
        # the buffer happened to be empty and end_stream is true).
        state = send_inbound(state, headers_frames(state, sid, header_block, false))

        # Mark the stream as no longer buffering BEFORE sending DATA
        # so downstream DATA arriving while we flush isn't redirected
        # back into the buffer. The head is now the client's.
        cleared_entry =
          entry
          |> Map.put(:head_sent?, true)
          |> Map.put(:spy_buffering?, false)
          |> Map.delete(:buffered_headers)
          |> Map.put(:buffered_data, [])
          |> Map.put(:buffered_size, 0)
          |> Map.put(:buffered_overflowed?, overflowed?)

        state = %{state | streams: Map.put(state.streams, sid, cleared_entry)}

        # Send the buffered body + capture into the recorder. When
        # the buffer overflowed and the stream is still open, we
        # send what we have without end_stream and let subsequent
        # DATA flow through the normal path.
        #
        # A held body (`{:held, body}`, spooled) or a step's result larger
        # than `source_high_water/1` goes to the client paced by its window
        # (`send_body_source/4`); a smaller one in one write. The files are
        # the stream's, released with it.
        {buffered_bin, out_bin} = held_out(buffered_data_rev, sent_bin)

        state =
          cond do
            body_bytes(out_bin) > source_high_water(state) ->
              state
              |> put_held(sid, [buffered_bin, out_bin])
              |> capture_response_body_in_rec(sid, buffered_bin)
              |> send_body_source(sid, out_bin, end_stream?)

            out_bin != <<>> ->
              out = Body.read(Body.wrap(out_bin))

              state
              |> put_held(sid, [buffered_bin, out_bin])
              |> capture_response_body_in_rec(sid, buffered_bin)
              |> send_data_with_flow_control(sid, out, end_stream?)

            # Empty body — if end_stream, send an empty DATA frame
            # carrying END_STREAM. The flow-control helper handles
            # zero-length payloads fine.
            end_stream? ->
              send_data_with_flow_control(state, sid, <<>>, true)

            true ->
              state
          end

        # The upstream's body is in the recording, whole: a response
        # cache keeps it (its copy is the upstream's, A1).
        state = if end_stream?, do: finish_cache_fill(state, sid), else: state
        release_when_end_stream(state, sid, end_stream?)
    end
  end

  # What goes to the client and what to the recording: binaries, or a
  # spooled body (`{:file, …}`) read as it goes. Its file is the stream's,
  # released with it after its recording (`put_held/3`).
  defp held_out({:held, body}, sent) do
    recorded = with {:inline, bytes} <- body, do: bytes
    out = with {:inline, bytes} <- sent || body, do: bytes
    {recorded, out}
  end

  defp held_out(buffered_data_rev, sent) do
    buffered = IO.iodata_to_binary(Enum.reverse(buffered_data_rev))
    {buffered, sent || buffered}
  end

  defp put_held(state, sid, bodies) do
    case Enum.filter(bodies, &match?({:file, _, _}, &1)) do
      [] ->
        state

      files ->
        update_stream_entry(state, sid, fn entry ->
          Map.update(entry, :held_bodies, files, &Enum.uniq(files ++ &1))
        end)
    end
  end

  defp capture_response_body_in_rec(state, sid, {:file, _path, _size} = body),
    do: body |> Body.stream() |> Enum.reduce(state, &capture_response_data_in_rec(&2, sid, &1))

  defp capture_response_body_in_rec(state, sid, bytes),
    do: capture_response_data_in_rec(state, sid, bytes)

  ## ── a held body sent paced by the peer's window ───────────────────────
  #
  # A spooled body is never read whole for the write: it is a source the
  # stream's send queue is refilled from, `@source_chunk` bytes at a time,
  # whenever what is queued for the stream is under a quarter of the
  # per-stream cap (at most 1 MiB). The queue drains as the peer's window
  # opens (`drain_pending_for_stream/2`), which pumps the source again.

  defp source_high_water(state),
    do: min(1_048_576, div(Map.get(state, :max_pending_send_per_stream, 16_777_216), 4))

  defp send_body_source(state, sid, body, end_stream?) do
    case open_source(body) do
      {:ok, source} ->
        state
        |> put_source(sid, Map.put(source, :end_stream?, end_stream?))
        |> pump_source(sid)

      {:error, reason} ->
        Logger.error("[H2HolderCodec] held body cannot be read: #{inspect(reason)}")
        state = send_inbound_rst(state, sid, @h2_internal_error)
        release_stream(state, sid, termination: {:proxy_error, :internal_error})
    end
  end

  # A held body as something to read from: a file (opened here; the file
  # itself is the stream's, released with it, `held_bodies`) or a binary
  # (sliced). A file's mtime is refreshed as it is read
  # (`Body.keep_fresh/2`), so a slow peer never lets it age into
  # `TempFileCleanup`'s sweep.
  defp open_source({:file, path, size} = body) do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, fd} -> {:ok, %{fd: fd, body: body, remaining: size, touched_at: nil}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp open_source({:inline, bytes}), do: open_source(bytes)

  defp open_source(bytes) when is_binary(bytes),
    do: {:ok, %{data: bytes, remaining: byte_size(bytes)}}

  # The next `n` bytes and the source to read on from.
  defp read_source(%{fd: fd, body: {:file, path, _size}} = source, n) do
    {:file.read(fd, n), %{source | touched_at: Body.keep_fresh(path, source.touched_at)}}
  end

  defp read_source(%{data: data, remaining: remaining} = source, n),
    do: {{:ok, binary_part(data, byte_size(data) - remaining, n)}, source}

  defp close_source(%{fd: fd}) do
    _ = :file.close(fd)
    :ok
  end

  defp close_source(_source), do: :ok

  defp put_source(state, sid, source),
    do: %{state | send_sources: Map.put(Map.get(state, :send_sources, %{}), sid, source)}

  defp drop_source(state, sid) do
    sources = Map.get(state, :send_sources, %{})

    case Map.pop(sources, sid) do
      {nil, _} ->
        state

      {source, rest} ->
        close_source(source)
        %{state | send_sources: rest}
    end
  end

  defp pump_source(state, sid) do
    with {:ok, source} <- Map.fetch(Map.get(state, :send_sources, %{}), sid),
         true <- Map.get(state.pending_send_bytes, sid, 0) < source_high_water(state) do
      pump_chunk(state, sid, source)
    else
      _ -> state
    end
  end

  defp pump_chunk(state, sid, source) do
    case read_source(source, min(@source_chunk, source.remaining)) do
      {{:ok, bytes}, source} ->
        remaining = source.remaining - byte_size(bytes)
        last? = remaining == 0

        state =
          if last?,
            do: state |> drop_source(sid) |> send_last_source_chunk(sid, source, bytes),
            else:
              state
              |> put_source(sid, %{source | remaining: remaining})
              |> send_data_now(sid, bytes, false)

        cond do
          not last? -> pump_source(state, sid)
          source.end_stream? -> release_when_end_stream(state, sid, true)
          pending_empty?(state, sid) -> maybe_emit_pending_trailers(state, sid)
          true -> state
        end

      {other, _source} ->
        Logger.error("[H2HolderCodec] held body read failed sid=#{sid}: #{inspect(other)}")
        state = state |> drop_source(sid) |> send_inbound_rst(sid, @h2_internal_error)
        release_stream(state, sid, termination: {:proxy_error, :internal_error})
    end
  end

  # The source's last chunk, then what waited behind it (its `tail`),
  # END_STREAM on whichever goes last when the stream has ended.
  defp send_last_source_chunk(state, sid, source, bytes) do
    case IO.iodata_to_binary(Map.get(source, :tail, [])) do
      <<>> ->
        send_data_now(state, sid, bytes, source.end_stream?)

      tail ->
        state
        |> send_data_now(sid, bytes, false)
        |> send_data_now(sid, tail, source.end_stream?)
    end
  end

  # What a spy evaluates of a held body: a binary as it is, a spooled one's
  # first `threshold` bytes, the most the exchange keeps in memory.
  # A body past the exchange's number, held for an all-handle pipeline
  # (`BodyRewrite.past_number?/2`), is one the spy takes as truncated.
  defp spy_body(state, sid, entry, body) do
    hold = Map.get(entry, :response_hold)

    if BodyRewrite.past_number?(hold, body) do
      size = Body.size(Body.wrap(body))

      if spy_needs_body_buffering?(state, sid),
        do: emit_spy_body_truncated(state, sid, size, BodyRewrite.cap_bytes(hold.number))

      <<>>
    else
      spy_view(entry, body)
    end
  end

  defp spy_view(_entry, body) when is_binary(body), do: body
  defp spy_view(_entry, {:inline, body}), do: body

  defp spy_view(%{response_hold: %{spool: opts}}, {:file, _path, _size} = body),
    do: Body.read_prefix(body, Keyword.fetch!(opts, :threshold))

  defp emit_spy_body_truncated(state, sid, buffered_size, cap_bytes) do
    SpyInjection.emit_body_truncated(state.tenant_id, sid, buffered_size, cap_bytes)
  end

  # The exchange the later phases share: in the pending entry's metadata
  # until the stream opens upstream (the request body phase), in the stream
  # entry's after. An empty one when no step uses it; the `put_` functions
  # keep it only where one is held, and add the parts its steps wrote
  # secrets into either way (`ExchangeMetadata.update_exchange/2`).
  defp pending_exchange(state, sid),
    do: ExchangeMetadata.exchange(pending_meta_for(state, sid).metadata)

  defp put_pending_exchange(state, sid, exchange) do
    case Map.fetch(state.pending_meta, sid) do
      {:ok, %{metadata: metadata} = entry} ->
        entry = %{entry | metadata: ExchangeMetadata.update_exchange(metadata, exchange)}
        %{state | pending_meta: Map.put(state.pending_meta, sid, entry)}

      :error ->
        state
    end
  end

  defp stream_exchange(state, sid), do: ExchangeMetadata.exchange(stream_metadata(state, sid))

  # The stream's upstream connection's key exchange: the holder's, on the
  # stream's handle, or the one the H1 bridge sent (`:upstream_key_exchange`).
  defp upstream_key_exchange(state, sid) do
    case Map.get(state.streams, sid) do
      %{upstream_key_exchange: value} -> value
      %{handle: %{key_exchange: value}} -> value
      _entry -> nil
    end
  end

  defp put_stream_exchange(state, sid, exchange) do
    case Map.get(state.streams, sid) do
      %{metadata: %ExchangeMetadata{} = metadata} = entry ->
        entry = %{entry | metadata: ExchangeMetadata.update_exchange(metadata, exchange)}
        %{state | streams: Map.put(state.streams, sid, entry)}

      _entry ->
        state
    end
  end

  # The stream entry's metadata, or an empty one for a stream with none.
  defp stream_metadata(state, sid) do
    case Map.get(state.streams, sid) do
      %{metadata: %ExchangeMetadata{} = metadata} -> metadata
      _none -> %ExchangeMetadata{}
    end
  end

  # Header writes of a body step (`Plugin.Location`) on a side's head,
  # as changes to the H2 header list (`ExchangeHeads`).
  defp head_changes(before, after_phase, side) do
    case {Map.get(before, side), Map.get(after_phase, side)} do
      {%{} = old, %{} = new} ->
        ExchangeHeads.changes(Map.get(old, :headers), Map.get(new, :headers))

      _ ->
        []
    end
  end

  # Rebuild the H2 decoded-headers list from a (possibly mutated) pipeline_request.
  @doc """
  Rebuild an H2 header list from a rule-mutated request map. Public for testing.

  Pseudo-headers come from the mutated method/scheme/authority/path; regular
  headers from the mutated headers map. The `original_decoded` list is used
  to preserve the order of any header that survived the mutation unchanged
  (best-effort — rule mutations are not byte-faithful by design).
  """
  @spec pipeline_request_to_h2_headers(map(), [{String.t(), String.t()}]) ::
          [{String.t(), String.t()}]
  def pipeline_request_to_h2_headers(req, original_decoded) do
    pseudo = [
      {":method", req.method},
      {":scheme", to_string(req.scheme)},
      {":authority", pipeline_authority(req, original_decoded)},
      {":path", pipeline_raw_path(req)}
    ]

    original_regular_order =
      original_decoded
      |> Enum.reject(fn {k, _} -> String.starts_with?(k, ":") end)
      |> Enum.map(fn {k, _} -> k end)

    pseudo ++ order_pipeline_headers(original_regular_order, req.headers || %{})
  end

  defp pipeline_raw_path(req) do
    case Map.get(req, :query_string) do
      nil -> req.path
      "" -> req.path
      q -> req.path <> "?" <> q
    end
  end

  # `rewrite_host` with a port sets `host` to the whole target
  # ("127.0.0.1:8112") as well as `port`, so a host already carrying a port is
  # an authority as it stands; appending `port` again produced
  # "127.0.0.1:8112:8112", which `extract_upstream_target/2` cannot parse.
  # The H1 door reads the port out of `host` the same way
  # (`H1PoolForwarder.apply_upstream_target_rewrite/3`).
  defp pipeline_authority(req, original_decoded) do
    case Map.get(req, :host) do
      nil ->
        pseudo_value_from(original_decoded, ":authority") || ""

      h ->
        if Regex.match?(~r/^(\[[^\]]*\]|[^:\[\]]+):\d+$/, h),
          do: h,
          else: with_port(h, req.port, req.scheme)
    end
  end

  # Emit mutated headers in the original request order where possible; append
  # any keys the rules added at the end.
  #
  # Rule-authored names arrive with whatever casing the rule author typed
  # ("X-Trace-Id"). RFC 9113 §8.2.1 requires field names on the wire to be
  # lowercase, and `HeaderTranslator.validate_request/1` runs on this
  # post-transform list — so a mixed-case rule header would reset every
  # matching H2 request (both the direct H2→H2 path and the H2→H1 bridge)
  # while working fine over HTTP/1.1. Downcase here, not in the validator.
  defp order_pipeline_headers(original_regular_order, mutated_headers) do
    mutated_headers =
      Map.new(mutated_headers, fn {k, v} -> {HeaderUtils.entering_name(to_string(k)), v} end)

    {ordered_known, seen} =
      Enum.reduce(original_regular_order, {[], MapSet.new()}, fn key, {acc, seen} ->
        if MapSet.member?(seen, key) do
          {acc, seen}
        else
          case Map.fetch(mutated_headers, key) do
            {:ok, v} -> {[{key, to_string(v)} | acc], MapSet.put(seen, key)}
            :error -> {acc, MapSet.put(seen, key)}
          end
        end
      end)

    new_keys = Enum.reject(Map.keys(mutated_headers), &MapSet.member?(seen, &1))

    appended =
      Enum.map(new_keys, fn k -> {k, to_string(Map.fetch!(mutated_headers, k))} end)

    Enum.reverse(ordered_known) ++ appended
  end

  defp pseudo_value_from(decoded, name) do
    Enum.find_value(decoded, fn
      {^name, v} -> v
      _ -> nil
    end)
  end

  defp with_port(host, port, scheme) do
    default = if to_string(scheme) == "https", do: 443, else: 80
    if port == default, do: host, else: "#{host}:#{port}"
  end

  ## ── TestExecutor integration ──────────────────────────────────────────

  @doc """
  Build a rule-engine request map from decoded H2 headers. Public for testing.
  """
  @spec build_pipeline_request(map(), [{String.t(), String.t()}]) :: map()
  def build_pipeline_request(state, decoded_headers) do
    {pseudo, regular} =
      Enum.split_with(decoded_headers, fn {k, _} -> String.starts_with?(k, ":") end)

    method = pseudo_value(pseudo, ":method") || "GET"
    scheme = pseudo_value(pseudo, ":scheme") || "http"
    authority = pseudo_value(pseudo, ":authority") || ""
    raw_path = pseudo_value(pseudo, ":path") || "/"
    {clean_path, query_params} = split_path_and_query(raw_path)
    # The call depth is the proxy's (`ForwardCall.call_depth/1`): read here,
    # never shown to the pipelines, scrubbed before the upstream.
    depth_header = ForwardCall.depth_header()
    headers_map = regular |> Enum.reject(&match?({^depth_header, _}, &1)) |> headers_list_to_map()
    {host, port} = parse_host_port(authority, scheme)

    %{
      method: method,
      url: "#{scheme}://#{authority}#{raw_path}",
      headers: headers_map,
      host: host,
      path: clean_path,
      query_string: query_string_of(raw_path),
      query_params: query_params,
      scheme: scheme,
      port: port,
      client_ip: Map.get(state, :client_ip) || "127.0.0.1",
      tenant_id: Map.get(state, :tenant_id),
      # Per-client mock/spy version pinning (TestMatcher reads this).
      auth_info: Map.get(state, :auth_info),
      # A reverse site's verified client certificate (`SSL.ClientIdentity`),
      # `${client_cert.<field>}` and a script's `req.client_cert`.
      client_cert: client_cert_of(state),
      # A `key_exchange` condition's client connection (`client_key_exchange`).
      key_exchange: Map.get(state, :client_key_exchange),
      body: <<>>,
      call_depth: ForwardCall.call_depth(regular)
    }
    |> with_no_upstream(state)
    |> with_upstream_url(state)
  end

  defp client_cert_of(%{auth_info: %{client_cert: cert}}), do: cert
  defp client_cert_of(_state), do: nil

  # An answer-only reverse site (`fixed_upstream: nil`) tells the runner so:
  # a cascade that ends at an Upstream step then fails `no_upstream` and
  # goes to On error (`Runner.finish_cascade/2`), where a Continue that
  # ends there gets the site's 404 (`refuse_no_upstream/4`).
  defp with_no_upstream(request, %{reverse: %{fixed_upstream: nil}}),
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

  @doc """
  Run TestExecutor against a pipeline_request built from `(state, headers, body)`.
  Returns `{:mock, mock_response}` or `:no_mock`. Public for testing.

  `original_decoded` is the client's decoded header list captured BEFORE the
  pipeline engine ran; when given, the request's identity
  (scheme/authority/host/port/url + Host header) reverts to it for matching —
  see `with_original_identity/2`.

  Nil-tenant short-circuit: no DB lookup, returns `:no_mock` immediately.
  """
  @spec run_test_executor(map(), [{String.t(), String.t()}], binary(), [
          {String.t(), String.t()}
        ]) ::
          {:mock, map()} | {:spy, map()} | :no_mock
  def run_test_executor(state, headers, body, original_decoded \\ nil)

  def run_test_executor(%{tenant_id: nil}, _headers, _body, _original_decoded), do: :no_mock

  def run_test_executor(state, headers, body, original_decoded) do
    exchange_record_id = Uniq.UUID.uuid7()

    pipeline_request =
      build_test_request(state, headers, body, original_decoded, exchange_record_id)

    run_executor(state, pipeline_request, exchange_record_id, fn ->
      TestHook.execute(pipeline_request, state.tenant_id)
    end)
  end

  defp match_held_stream(
         %{tenant_id: nil},
         _headers,
         _body,
         _original,
         _body_match,
         _exchange_record_id
       ),
       do: {:no_match, 0, nil}

  defp match_held_stream(
         state,
         headers,
         body,
         original_decoded,
         body_match,
         exchange_record_id
       ) do
    # A held stream's HEADERS frame did not end it.
    pipeline_request =
      state
      |> build_test_request(headers, body, original_decoded, exchange_record_id)
      |> put_has_body(headers, false)

    pipeline_request =
      case body_match do
        :evaluate -> pipeline_request
        :unavailable -> TestHook.unavailable(pipeline_request)
      end

    # Timed: what the lookup cost goes into the stream's test decision
    # window (`add_test_matching/4`), next to the head match's.
    {result, lookup_us, mode} = TestHook.find_match_measured(pipeline_request, state.tenant_id)

    case head_match_result(result, pipeline_request, exchange_record_id, lookup_us) do
      {:matched, _test, matched} -> {matched, lookup_us, mode}
      :no_match -> {:no_match, lookup_us, mode}
    end
  rescue
    e ->
      Logger.warning(
        "[H2HolderCodec] TestExecutor error: " <> Exception.format(:error, e, __STACKTRACE__)
      )

      {:no_match, 0, nil}
  end

  # What the head declares, for the `has_request_body` condition. A HEADERS
  # frame that ends the stream has no body; one that does not is followed by
  # DATA, unless it says `content-length: 0`. The body itself has not arrived,
  # and one without a declared length may still turn out empty.
  defp put_has_body(request, decoded, end_stream?) do
    has_body = not end_stream? and content_length_for(decoded) != {:ok, 0}
    Map.put(request, :has_body, has_body)
  end

  # Expose the exchange record id as `request[:id]` so a mock execution
  # recorded inside TestExecutor links to the exchange row
  # (`test_executions.http_exchange_id`). On the dispatch paths it is the
  # stream's own id, minted at HEADERS (`do_dispatch_new_stream/4`) and the
  # one every recording site records the stream under; on a mock match the
  # SAME id becomes the recording `record_id` (see `serve_mock_stream/6`).
  # Without it, mock executions record `http_exchange_id: nil` and the UI
  # can't cross-link them.
  defp build_test_request(state, headers, body, original_decoded, exchange_record_id) do
    state
    |> build_pipeline_request(headers)
    |> with_original_identity(original_decoded)
    |> Map.put(:body, body)
    |> Map.put(:id, exchange_record_id)
    |> Map.put(:auth_info, record_auth_info(state, exchange_record_id))
    |> put_stream_metadata(state, exchange_record_id)
  end

  # The parts of the stream's exchange a step left a stamped secret
  # reference in (`ExchangeMetadata`), found by the stream's exchange id:
  # a test is matched against the request without searching it for one
  # when none does (`WireSecrets.unstamp_request/1`). A request no stream
  # holds that id for (`run_test_executor/4`'s own) says nothing, and is
  # searched. With them, what the stream's matched Configuration steps add
  # to the redaction, for the execution a mock records of the request
  # (`TestExecutor`).
  defp put_stream_metadata(request, state, record_id) when is_binary(record_id) do
    case Enum.find(Map.values(Map.get(state, :pending_meta, %{})), &(&1.record_id == record_id)) do
      %{metadata: %ExchangeMetadata{secrets: secrets, directives: directives}} ->
        Map.merge(request, %{secrets: secrets, directives: directives})

      _none ->
        request
    end
  end

  defp put_stream_metadata(request, _state, _record_id), do: request

  # Finish a match `match_before_dispatch/3` already made. The lookup it
  # measured is handed back so the hot-path matching telemetry (and the
  # recorded execution's match time) reports what the match actually cost.
  defp execute_matched_test(_state, :no_match), do: :no_mock

  defp execute_matched_test(
         state,
         {test, match_info, pipeline_request, exchange_record_id, lookup_us}
       ) do
    run_executor(state, pipeline_request, exchange_record_id, fn ->
      TestHook.execute_matched(test, match_info, pipeline_request, state.tenant_id, lookup_us)
    end)
  end

  defp run_executor(_state, pipeline_request, exchange_record_id, execute) do
    case execute.() do
      {:ok, mock_response} ->
        {:mock,
         mock_response
         |> Map.put(:exchange_record_id, exchange_record_id)
         |> Map.put(:watch_request, pipeline_request)}

      {:spy_and_continue, spy_info} ->
        {:spy, Map.put(spy_info, :pipeline_request, pipeline_request)}

      _ ->
        :no_mock
    end
  rescue
    e ->
      Logger.warning(
        "[H2HolderCodec] TestExecutor error: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      :no_mock
  end

  # Override a pipeline_request's identity (scheme/authority/host/port/path/url +
  # Host header) with the client's original pseudo-headers — the SAME identity
  # H2 recording restores via `restore_original_pseudos/2` (:authority,
  # :scheme, :path) and auto-mock creation keys on (`auto_mock_request_data/2`).
  #
  # Without this, a `rewrite_host` (erp.local:443 -> localhost:8112) or
  # `rewrite_url`/`path` rule would make the matcher evaluate conditions
  # against the rewritten upstream target while every test authored from a
  # recorded exchange carries the original client URL — the two could never
  # agree and the test never fired. Restoring :path too keeps matching
  # consistent with recording for path-mutating rules, not just host rewrites.
  #
  # Rule-added/modified *headers* other than Host are preserved, so header
  # matchers still see the post-rule request. Mirrors
  # `H1PoolForwarder.with_original_identity/2` (which reverts host/scheme/port
  # but — matching H1 recording — keeps the rewritten path).
  defp with_original_identity(pipeline_request, nil), do: pipeline_request

  defp with_original_identity(pipeline_request, original_decoded) do
    scheme = pseudo_value_from(original_decoded, ":scheme") || pipeline_request.scheme

    case pseudo_value_from(original_decoded, ":authority") do
      authority when is_binary(authority) and authority != "" ->
        {host, port} = parse_host_port(authority, scheme)
        raw_path = pseudo_value_from(original_decoded, ":path") || pipeline_request.path
        {clean_path, query_params} = split_path_and_query(raw_path)

        %{
          pipeline_request
          | scheme: scheme,
            host: host,
            port: port,
            path: clean_path,
            query_string: query_string_of(raw_path),
            query_params: query_params,
            url: "#{scheme}://#{authority}#{raw_path}",
            headers: restore_original_host_header(pipeline_request.headers, original_decoded)
        }

      _ ->
        pipeline_request
    end
  end

  # A `host` regular header is legal (and sent by some H1->H2 bridged clients)
  # alongside `:authority`; revert it too so header matchers on Host see what
  # the client sent. Untouched when the original request had none.
  defp restore_original_host_header(headers, original_decoded) do
    case Enum.find_value(original_decoded, fn {k, v} ->
           if HeaderUtils.lower?(k, "host"), do: v
         end) do
      nil -> headers
      original -> Map.put(headers, "host", original)
    end
  end

  # `TestExecutor.create_response/1` returns a `%Response{}`; serve_mock_stream
  # takes the plain payload shape (`%{status:, headers:, body:}`). Bridge.
  defp response_to_mock_payload(%Alternera.Proxy.Response{
         status: status,
         headers: headers,
         body: body
       }) do
    %{status: status, headers: headers, body: body || <<>>}
  end

  defp pseudo_value(pseudo, name) do
    Enum.find_value(pseudo, fn
      {^name, v} -> v
      _ -> nil
    end)
  end

  # `regular` is a decoded request's fields: the door refuses a request
  # with a name that is not lower case (`HeaderTranslator.validate_request/1`,
  # before anything reads it), and a step's names are lower-cased where its
  # result becomes a decoded list (`order_pipeline_headers/2`). So the names
  # are the lower-cased form, taken as they are, like `parsed.headers` on
  # the HTTP/1.1 door.
  defp headers_list_to_map(regular) do
    Enum.reduce(regular, %{}, fn {key, v}, acc ->
      case Map.get(acc, key) do
        nil -> Map.put(acc, key, v)
        existing -> Map.put(acc, key, HeaderFold.join(key, existing, v))
      end
    end)
  end

  defp split_path_and_query(path) do
    case :binary.split(path, HeaderUtils.question()) do
      [p] ->
        {p, %{}}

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

        {p, params}
    end
  end

  defp query_string_of(path) do
    case :binary.split(path, HeaderUtils.question()) do
      [_] -> ""
      [_, q] -> q
    end
  end

  defp parse_host_port(authority, scheme) do
    default = if scheme == "https", do: 443, else: 80

    case :binary.split(authority, HeaderUtils.colon()) do
      [h] ->
        {h, default}

      [h, p] ->
        case Integer.parse(p) do
          {n, _} -> {h, n}
          :error -> {h, default}
        end
    end
  end

  ## ── serve mock on inbound (T009) ──────────────────────────────────────
  #
  # Encode the mock response as H2 HEADERS + DATA frames on the inbound
  # stream. No upstream is contacted; the stream entry is marked
  # `mock_served?: true` so subsequent inbound DATA frames discard
  # payload while continuing to ack flow control. Releases (emitting the
  # synthetic exchange recording) when the inbound side reaches end_stream.

  defp serve_mock_stream(
         state,
         sid,
         request_headers,
         mock_payload,
         inbound_end_stream?,
         mock_test_meta,
         stop \\ nil
       ) do
    %{status: status, headers: mock_headers, body: body} =
      Map.merge(%{headers: %{}, body: <<>>}, mock_payload)

    body_bin = mock_body_binary(body)
    state = watch_answer(state, sid, request_headers, mock_test_meta)
    pending = pending_meta_for(state, sid)
    answer = {status, normalize_mock_headers(mock_headers), body_bin}

    # The matched pipelines' response steps run on the mock's answer as on
    # an upstream's (`MockResponseSteps`); the recording keeps the mock's
    # own body as the response body. A pipeline's answer goes the same way;
    # a failure closed goes through no step (`serve_pipeline_answer/5`).
    # They run in a task the loop does not wait for (`start_phase/7`), on
    # an entry with no upstream (`enter_answer_wait/4`), when a step is
    # there to run.
    env = %{
      tenant_id: state.tenant_id,
      cap: inspection_cap_bytes(state),
      exchange_id: stream_record_id(state, sid)
    }

    steps = fn -> mock_response_steps(env, pending.metadata, request_headers, answer, stop) end
    served = {request_headers, mock_test_meta, stop}

    if answer_steps?(pending.metadata, stop) do
      exchange = ExchangeMetadata.exchange(pending.metadata)
      label = "[H2HolderCodec] the response steps on the answer to stream #{sid}"

      continue = fn state, outcome ->
        {state, end_stream?} = leave_answer_wait(state, sid, inbound_end_stream?)
        result = answer_steps_result(outcome, pending.metadata, answer)
        send_local_answer(state, sid, served, end_stream?, result)
      end

      state
      |> enter_answer_wait(sid, request_headers, pending)
      |> start_phase(sid, exchange, label, steps, continue)
    else
      send_local_answer(state, sid, served, inbound_end_stream?, steps.())
    end
  end

  defp answer_steps?(%ExchangeMetadata{pipelines: [_ | _] = applied}, stop) do
    not match?(%{upstream_failure: true}, stop) and
      not match?({:fail_closed, _answer}, LocalAnswer.for_stop(stop)) and
      (PipelineHook.needs_phase?(applied, :response) or
         PipelineHook.needs_phase?(applied, :response_body))
  end

  defp answer_steps?(_metadata, _stop), do: false

  # What the answer's steps came back with: a step stopped at its timeout
  # leaves the exchange with the stop, whose answer goes instead
  # (`mock_after_steps/3`).
  defp answer_steps_result({:ok, result}, _metadata, _answer), do: result

  defp answer_steps_result({:stopped, stopped}, metadata, {status, headers, body}),
    do:
      mock_after_steps(
        {ExchangeMetadata.update_exchange(metadata, stopped), headers, body},
        status,
        body
      )

  # The answer, after its steps, to the client and the recording.
  defp send_local_answer(state, sid, served, inbound_end_stream?, steps_result) do
    {request_headers, mock_test_meta, stop} = served
    {metadata, status, regular_headers, served_body, body_bin} = steps_result

    %{
      spy_info: spy_info,
      original_decoded: original_decoded,
      arrived_at: arrived_at,
      arrived_mono: arrived_mono
    } = pending_meta_for(state, sid)

    with_body? = answer_body?(h2_header_value(request_headers, ":method"), status)
    plan = answer_plan(stop, served_body, with_body?, metadata)

    h2_response_headers =
      [{":status", Integer.to_string(status)} | regular_headers] ++
        answer_length(with_body?, served_body)

    {spy_result, wire_headers} =
      score_answer_spy(state, spy_info, h2_response_headers, plan.body, arrived_mono)

    # A client on a plan hears where it stands on a local answer too, as on
    # an upstream's (`do_emit_response_headers/4`).
    wire_headers = put_answer_fields(state, sid, wire_headers)

    case H2HpackCodecPair.encode(state.hpack, wire_headers) do
      {:ok, header_block, hpack} ->
        state = send_answer_head(%{state | hpack: hpack}, sid, header_block, plan)

        recorded_headers = restore_original_pseudos(request_headers, original_decoded)

        url =
          build_request_url_from_headers(
            original_decoded || request_headers,
            state.upstream_scheme
          )

        request_content_type = h2_header_value(request_headers, "content-type")

        # The id the match ran under (threaded via mock_test_meta) — the
        # stream's own, minted at HEADERS — so the mock's test_executions row
        # and a failing pipeline step's log line both name this row.
        record_id =
          (mock_test_meta && Map.get(mock_test_meta, :exchange_record_id)) ||
            recording_id(pending_meta_for(state, sid))

        rec =
          Recording.start_stream(
            request_headers: recorded_headers,
            # Anchor to arrival: the mock's delay was slept before this ran.
            started_at: arrived_at,
            started_mono: arrived_mono,
            record_id: record_id,
            dropped_request_headers: stream_dropped_forwarding(state, sid),
            trace_id: stream_trace_id(state, sid),
            url: url,
            on_overflow:
              holder_overflow_strategy_for(
                state.tenant_id,
                url,
                Map.get(pending_meta_for(state, sid), :metadata)
              ),
            directives: recording_directives(Map.get(pending_meta_for(state, sid), :metadata)),
            threshold: BodyStorage.inline_threshold(),
            record_exchange: recording(state),
            tenant_id: state.tenant_id,
            request_content_type: request_content_type
          )

        rec =
          rec
          |> Recording.capture_response_headers(h2_response_headers)
          |> capture_answer_body(body_bin)
          |> Recording.capture_response_trailers(plan.trailers)

        entry =
          arm_body_floor(
            state,
            sid,
            %{
              handle: nil,
              ref: nil,
              claimed?: false,
              mock_served?: true,
              held_bodies: plan.held,
              rec: rec,
              metadata: put_test_kind(metadata, :mock, Map.get(mock_test_meta || %{}, :test_id)),
              spy_info: spy_info,
              original_decoded: original_decoded,
              mock_test_meta: mock_test_meta
            }
            |> then(fn entry ->
              if stop, do: Map.put(entry, :pipeline_stop, stop), else: entry
            end)
            |> then(fn entry ->
              if spy_result, do: Map.put(entry, :spy_result, spy_result), else: entry
            end),
            inbound_end_stream?
          )

        state = %{
          state
          | streams: Map.put(state.streams, sid, entry),
            streams_total: state.streams_total + 1
        }

        :telemetry.execute(
          [:alternera, :streaming, :h2_holder_codec, :mock, :served],
          %{system_time: System.system_time()},
          %{tenant_id: state.tenant_id, inbound_stream_id: sid, status: status}
        )

        # If the inbound HEADERS already carried end_stream the request is
        # complete; release now. Otherwise wait for inbound end_stream
        # (handled in the DATA clause) to discard the request body cleanly.
        # A paced body releases the stream once it is sent
        # (`release_when_end_stream/3`).
        answer_served(state, sid, plan, inbound_end_stream?)
    end
  end

  defp answer_served(state, sid, %{paced?: true} = plan, inbound_end_stream?) do
    if local_answers_over_limit?(state) do
      shed_local_answer(state, sid, @h2_enhance_your_calm)
    else
      state = if inbound_end_stream?, do: mark_inbound_done(state, sid), else: state
      pace_answer(state, sid, plan.body, plan.trailers)
    end
  end

  defp answer_served(state, sid, _plan, true), do: release_stream(state, sid)

  # The answer is out whole and the request is still open: RST_STREAM(NO_ERROR)
  # is what RFC 9113 §8.1 has a server send to stop the upload.
  defp answer_served(state, sid, _plan, false) do
    if local_answers_over_limit?(state),
      do: shed_local_answer(state, sid, @h2_no_error),
      else: state
  end

  # A stream answered here holds no `StreamBudget` slot (nothing upstream is
  # allocated for it), and its entry stays until the client ends its request
  # (bounded only by the body floor, the tenant's read timeout) or, for a
  # paced answer, until the client's window lets the body out. Since
  # MAX_CONCURRENT_STREAMS is advertised and not enforced (N5, the note above
  # `open_upstream_stream/4`), nothing else counts these entries: a client
  # that opens streams to a mocked path and never ends them would hold as
  # many as it cares to send, each with its recording. So they are held to
  # the tenant's ceiling, the most the connection ever advertises. Such an
  # entry lives only while the client itself counts the stream open (from
  # after its HEADERS until both sides ended it or one reset it), so a
  # client that keeps to any value we advertised is never over. The stream
  # that is over is reset and released at once, and charged to the reset
  # allowance, which ends the connection of a client that keeps at it.
  defp local_answers_over_limit?(state) do
    Enum.count(state.streams, fn {_sid, entry} -> Map.get(entry, :mock_served?, false) end) >
      state.inbound_max_streams
  end

  defp shed_local_answer(state, sid, code) do
    Logger.warning(
      "[H2HolderCodec] client #{state.client_ip} holds more than #{state.inbound_max_streams} " <>
        "locally answered streams open (stream #{sid}) — RST_STREAM, stream released"
    )

    %{state | resets_owed: state.resets_owed + 1}
    |> send_inbound_rst(sid, code)
    |> release_stream(sid)
  end

  # How an answer goes out: its body (none for a HEAD, 1xx, 204, 304), its
  # trailers, the files it holds (a response cache's pinned body, a spool
  # a body step wrote: the stream's, released with it) and whether it is
  # paced. A response cache's hit (spec 062 S4), a body in a file or one
  # with trailers goes out paced by the peer's window
  # (`send_body_source/4`), the trailers after it; any other in one write.
  # The files the answer holds (`held_bodies`, released with the stream
  # after its recording): the body served, the stop's own, and a decoded
  # copy the response steps left for the recording
  # (`MockResponseSteps.rewritten_file/2`).
  defp answer_plan(stop, served_body, with_body?, metadata) do
    rewritten = MockResponseSteps.rewritten_file(metadata, served_body)

    held =
      [served_body, answer_body(stop), rewritten] |> Enum.filter(&Body.file?/1) |> Enum.uniq()

    body = if with_body?, do: served_body, else: <<>>
    trailers = if with_body?, do: answer_trailers(stop), else: []
    cache_hit? = match?(%{answered_by: "cache"}, stop)
    paced? = with_body? and (cache_hit? or not is_binary(body) or trailers != [])
    %{held: held, body: body, trailers: trailers, paced?: paced?}
  end

  # The answer's HEADERS, and a body sent in one write: chunked into
  # DATA frames of at most the peer's max frame size, since one frame for
  # the whole body breaks RFC 7540 §4.2 for any mock larger than
  # MAX_FRAME_SIZE (default 16384), and the client RSTs with
  # FRAME_SIZE_ERROR. That write ignores the peer's window; a paced
  # answer keeps to it (`pace_answer/4`).
  defp send_answer_head(state, sid, header_block, plan) do
    end_stream_on_headers? = not plan.paced? and plan.body == <<>>
    state = send_inbound(state, headers_frames(state, sid, header_block, end_stream_on_headers?))

    if end_stream_on_headers? or plan.paced?,
      do: state,
      else: send_mock_body_framed(state, sid, plan.body)
  end

  # An answer's body sent paced by the peer's window: the stream gets its
  # send window (a mock's has none: it is written at once), the trailers
  # wait behind the body (`maybe_emit_pending_trailers/2`).
  # The credit a WINDOW_UPDATE gave the stream before its answer (while
  # its decision, a mock or the answer's steps ran) adds to the initial
  # window, as RFC 9113 §6.9.1 counts it.
  defp pace_answer(state, sid, body, trailers) do
    initial = state.flow.initial_window_size

    flow = %{
      state.flow
      | stream_send: Map.update(state.flow.stream_send, sid, initial, &(&1 + initial))
    }

    state = %{state | flow: flow}

    state =
      if trailers == [],
        do: state,
        else: %{state | pending_trailers: Map.put(state.pending_trailers, sid, trailers)}

    send_body_source(state, sid, body, trailers == [])
  end

  defp mark_inbound_done(state, sid),
    do: update_stream_entry(state, sid, &Map.put(&1, :inbound_done?, true))

  defp answer_body(%{answer: %{body: body}}), do: body
  defp answer_body(_stop), do: nil

  defp answer_trailers(%{answer: %{} = answer}) do
    for {name, value} <- Map.get(answer, :trailers) || [],
        do: {HeaderUtils.entering_name(to_string(name)), to_string(value)}
  end

  defp answer_trailers(_stop), do: []

  # A body in a file is recorded as it is read; the recording's own
  # capture bounds what it keeps.
  defp capture_answer_body(rec, {:file, _path, _size} = body),
    do: body |> Body.stream() |> Enum.reduce(rec, &Recording.capture_response_data(&2, &1))

  defp capture_answer_body(rec, {:inline, bytes}), do: Recording.capture_response_data(rec, bytes)
  defp capture_answer_body(rec, bytes), do: Recording.capture_response_data(rec, bytes)

  # `{metadata, status, headers, body_to_send, body_to_record}` for a
  # mock (`stop` nil) or a pipeline's stop (`Streaming.LocalAnswer`): an
  # answer goes through the response sides of the pipelines outside the one
  # that answered (the runner skips the others by `answered_at`), which may
  # answer or fail in turn; a failure closed through none. A stop is put on
  # the meta for the recorder.
  defp mock_response_steps(env, metadata, request_headers, {status, headers, body}, stop) do
    run_steps = fn meta, status, headers, body ->
      MockResponseSteps.apply(meta, headers, body,
        tenant_id: env.tenant_id,
        status: status,
        method: h2_header_value(request_headers, ":method"),
        cap: env.cap,
        label: "H2HolderCodec",
        lowercase_names: true,
        exchange_id: Map.get(env, :exchange_id)
      )
    end

    case {stop, LocalAnswer.for_stop(stop)} do
      {%{upstream_failure: true}, _answer} ->
        # On error's answer to an upstream failure: the steps ran there.
        {LocalAnswer.put_recording(metadata, stop), status, headers, body, body}

      # A mock's answer: a response step that answered or failed (a body
      # step refused for a body not held, a Respond or Fail after a body
      # step) ends it, as on an upstream's response.
      {nil, _} ->
        metadata
        |> run_steps.(status, headers, body)
        |> mock_after_steps(status, body)

      {stop, {:respond, _answer}} ->
        {meta, headers, served} = run_steps.(metadata, status, headers, body)

        case LocalAnswer.for_stop(PipelineHook.stop(meta && Map.get(meta, :exchange))) do
          nil ->
            {LocalAnswer.put_recording(meta, stop), status, headers, served, body}

          {_kind, second} ->
            second_headers = normalize_mock_headers(second.headers)

            {LocalAnswer.put_recording(meta, PipelineHook.stop(meta.exchange)), second.status,
             second_headers, second.body, second.body}
        end

      {stop, {:fail_closed, _answer}} ->
        {LocalAnswer.put_recording(metadata, stop), status, headers, body, body}
    end
  end

  # A mock's answer after its response steps: as they left it, unless one
  # answered or failed, whose answer (or the fail-closed one) goes instead.
  defp mock_after_steps({meta, headers, served}, status, body) do
    case LocalAnswer.for_stop(PipelineHook.stop(meta && Map.get(meta, :exchange))) do
      nil ->
        {meta, status, headers, served, body}

      {_kind, answer} ->
        {LocalAnswer.put_recording(meta, PipelineHook.stop(meta.exchange)), answer.status,
         normalize_mock_headers(answer.headers), answer.body, answer.body}
    end
  end

  # A HEAD request, a 1xx, a 204, a 205 and a 304 carry no body.
  defp answer_body?("HEAD", _status), do: false

  defp answer_body?(_method, status) when status in 100..199 or status in [204, 205, 304],
    do: false

  defp answer_body?(_method, _status), do: true

  # The `content-length` of a head the door builds for a mock or an answer:
  # HTTP/2 frames the body by DATA and END_STREAM and needs none, but a
  # head with content carries its length as most origins' do, so the
  # client and the row see it (RFC 9113 §8.2.2: it must match the DATA
  # sent, which it does). None on a head without content (HEAD, 1xx, 204,
  # 304). Any `content-length` the mock's author or a step put on the
  # list went in `normalize_mock_headers/1`.
  defp answer_length(true, body), do: [{"content-length", Integer.to_string(body_bytes(body))}]
  defp answer_length(false, _body), do: []

  # A pipeline answered the request or failed it with nothing to answer
  # (`Streaming.LocalAnswer`): served on the inbound stream as a mock is,
  # with no upstream contact, recorded with `answered_by: "pipeline"` for
  # an answer.
  #
  # A spy that matches the request watches the answer: the request has met no
  # test yet when a request pipeline answers, so the spies are looked up here
  # (`watch_pipeline_answer/5`). `held` is the body a held stream read,
  # `{body, body_match}`, or nil.
  defp serve_pipeline_answer(state, sid, decoded, end_stream?, stop, held \\ nil) do
    case switched_mock_match(state, sid, decoded, end_stream?, stop, held) do
      nil ->
        serve_pipeline_answer_as_is(state, sid, decoded, end_stream?, stop, held)

      matched ->
        if mock_waits?(matched) do
          await_mock(state, sid, decoded, matched, {:switched, end_stream?, stop, held})
        else
          outcome = execute_matched_test(state, matched)
          continue_switched(state, sid, decoded, end_stream?, stop, held, outcome)
        end
    end
  end

  # What a switched mock did, or the pipeline's answer when it did not.
  defp continue_switched(state, sid, decoded, end_stream?, stop, _held, {:mock, mock_response}),
    do: serve_mock_over_pipeline(state, sid, decoded, end_stream?, stop, mock_response)

  defp continue_switched(state, sid, decoded, end_stream?, stop, held, outcome) do
    Logger.warning(
      "[H2HolderCodec] switched mock of stream #{sid} did not execute: " <>
        "#{inspect(outcome)} — the pipeline's answer stands"
    )

    serve_pipeline_answer_as_is(state, sid, decoded, end_stream?, stop, held)
  end

  # Spec 067 FR-058: the switched mock that matches a request a pipeline
  # answered, ready for `execute_matched_test/2`, or nil. Asked only for an answer
  # (`LocalAnswer.replaceable_by_mock?/1`: never a failure) and only when
  # the tenant has a switched mock, one ETS read
  # (`TestMatcher.switched_mocks?/1`), on the request the spies see here
  # (`pipeline_answer_request/5`). A body the pipelines did not hold is not
  # read for it: its body conditions and assertions see none.
  defp switched_mock_match(%{tenant_id: nil}, _sid, _decoded, _end_stream?, _stop, _held),
    do: nil

  defp switched_mock_match(state, sid, decoded, end_stream?, stop, held) do
    if LocalAnswer.replaceable_by_mock?(stop) and TestHook.switched_mocks?(state.tenant_id) do
      pending = pending_meta_for(state, sid)
      request = pipeline_answer_request(state, pending, decoded, end_stream?, held)

      case TestHook.find_switched_mock(request, state.tenant_id) do
        {{:ok, test, match_info}, lookup_us} ->
          {test, match_info, request, recording_id(pending), lookup_us}

        {{:error, :no_match}, _lookup_us} ->
          nil

        {{:error, reason}, _lookup_us} ->
          Logger.warning(
            "[H2HolderCodec] switched mock lookup failed: #{inspect(reason)} — " <>
              "the pipeline's answer stands"
          )

          nil
      end
    end
  end

  # The switched mock's answer goes out in the stop's place
  # (`LocalAnswer.replace_with_mock/3`) the way a mock's does, with the
  # meta unchanged: only the pipelines outside the one that answered run
  # their response sides on it (`mock_response_steps/5`). The spy that
  # matches watches it (`watch_answer/4`).
  defp serve_mock_over_pipeline(state, sid, decoded, end_stream?, stop, mock_response) do
    payload = mock_response |> TestHook.create_response() |> response_to_mock_payload()
    mock_test_meta = mock_test_meta_from(mock_response)

    LocalAnswer.release(stop)

    stop =
      LocalAnswer.replace_with_mock(
        stop,
        %{
          status: payload.status,
          headers: normalize_mock_headers(payload.headers),
          body: mock_body_binary(payload.body)
        },
        mock_test_meta.test_id
      )

    :telemetry.execute(
      [:alternera, :streaming, :h2_holder_codec, :pipeline_answer, :served],
      %{system_time: System.system_time()},
      %{tenant_id: state.tenant_id, inbound_stream_id: sid, stop: stop.status}
    )

    serve_mock_stream(state, sid, decoded, payload, end_stream?, mock_test_meta, stop)
  end

  defp serve_pipeline_answer_as_is(state, sid, decoded, end_stream?, stop, held) do
    {_kind, answer} = LocalAnswer.for_stop(stop)
    state = watch_pipeline_answer(state, sid, decoded, end_stream?, held)

    :telemetry.execute(
      [:alternera, :streaming, :h2_holder_codec, :pipeline_answer, :served],
      %{system_time: System.system_time()},
      %{tenant_id: state.tenant_id, inbound_stream_id: sid, stop: stop.status}
    )

    serve_mock_stream(
      state,
      sid,
      decoded,
      %{status: answer.status, headers: answer.headers, body: answer.body},
      end_stream?,
      nil,
      stop
    )
  end

  # A mock body over the inline threshold is stored on disk and arrives from
  # `TestExecutor.create_response/1` as `{:stream_file, path, size}`; the
  # stream sends whole DATA frames, so it is read into memory here, as the
  # H1 door does (`H1PoolForwarder.resolve_mock_body/1`).
  defp mock_body_binary(nil), do: <<>>
  defp mock_body_binary(bin) when is_binary(bin), do: bin
  # A response cache's hit: a body handle, sent paced (`pace_answer/4`).
  defp mock_body_binary({:inline, bin}) when is_binary(bin), do: bin
  defp mock_body_binary({:file, _path, _size} = body), do: body

  defp mock_body_binary({:stream_file, path, _size}) do
    case File.read(path) do
      {:ok, bin} ->
        bin

      {:error, reason} ->
        Logger.warning(
          "[H2HolderCodec] mock body file read failed #{inspect(path)}: #{inspect(reason)}"
        )

        <<>>
    end
  end

  defp mock_body_binary(other), do: to_string(other)

  # Emit a mock response body as one or more DATA frames, each <= the peer's
  # MAX_FRAME_SIZE; the final frame carries END_STREAM.
  defp send_mock_body_framed(state, sid, body_bin) do
    send_mock_body_chunks(state, sid, body_bin, max_data_frame_size(state))
  end

  defp send_mock_body_chunks(state, sid, bytes, cap) when byte_size(bytes) <= cap do
    state
    |> debit_synthetic_send(byte_size(bytes))
    |> send_inbound(encode_frame(0x0, end_stream_flag(), sid, bytes))
  end

  defp send_mock_body_chunks(state, sid, bytes, cap) do
    <<chunk::binary-size(^cap), rest::binary>> = bytes

    state =
      state
      |> debit_synthetic_send(cap)
      |> send_inbound(encode_frame(0x0, 0, sid, chunk))

    send_mock_body_chunks(state, sid, rest, cap)
  end

  # Account synthetic (mock / bridge-refusal) DATA against the connection-level
  # send window. These frames bypass `try_send_data_chunks`/`consume_send` (the
  # stream has no per-stream send window allocated), but the peer still debits
  # its real connection receive window for them — see
  # `H2FlowControl.consume_connection_send/2`.
  defp debit_synthetic_send(state, 0), do: state

  defp debit_synthetic_send(state, bytes) do
    %{state | flow: H2FlowControl.consume_connection_send(state.flow, bytes)}
  end

  # Framing and connection-specific fields never travel on an H2 stream: the
  # DATA frames delimit the body, and RFC 9113 §8.2.2 forbids the rest. A
  # mock authored over the API or imported can carry a `content-length` (the
  # H1 door re-synthesizes its framing; this door forwarded the header as
  # written), and once serve-time re-compression shrinks the body a stored
  # length is simply wrong — a strict client treats the mismatch as a
  # malformed response (PROTOCOL_ERROR).
  @mock_framing_headers ~w(content-length transfer-encoding connection keep-alive proxy-connection upgrade)

  defp normalize_mock_headers(headers) when is_map(headers) or is_list(headers) do
    headers
    |> Enum.map(fn {k, v} -> {HeaderUtils.entering_name(to_string(k)), to_string(v)} end)
    |> Enum.reject(fn {k, _v} -> k in @mock_framing_headers end)
  end

  defp normalize_mock_headers(_), do: []

  defp build_request_url_from_headers(headers, default_scheme) do
    scheme =
      case h2_header_value(headers, ":scheme") do
        nil -> to_string(default_scheme)
        s -> s
      end

    authority = h2_header_value(headers, ":authority") || ""
    path = h2_header_value(headers, ":path") || "/"
    "#{scheme}://#{authority}#{path}"
  end

  # Connection already closed (GOAWAY / fatal error processed earlier in the
  # same feed batch): every remaining frame in the batch is a no-op. Without
  # this guard a RST_STREAM following a GOAWAY in one TCP segment would find
  # stale stream entries (pre-clearing `close/2` left them in place) and
  # double-release StreamBudget claims / duplicate exchange recordings.
  defp handle_inbound_frame(_frame, %{open?: false} = state), do: state

  defp handle_inbound_frame({:headers, sid, end_stream?, end_headers?, header_block}, state) do
    # Any HEADERS is request activity — even refused streams count for the
    # time-to-first-request / idle-at-close diagnostics.
    state = note_request_activity(state)

    cond do
      not end_headers? ->
        # HEADERS without END_HEADERS requires a CONTINUATION sequence we
        # don't support. Per RFC 7540 §6.10 that's a CONNECTION-level error
        # (PROTOCOL_ERROR), not a stream error: GOAWAY + close, mirroring
        # the HPACK-decode-error path below. RST_STREAM would leave the
        # connection open with the peer's CONTINUATION frames misrouted.
        Logger.warning(
          "[H2HolderCodec] inbound HEADERS without END_HEADERS (CONTINUATION unsupported) — GOAWAY(PROTOCOL_ERROR)"
        )

        state
        |> send_inbound_goaway(@h2_protocol_error)
        |> close({:protocol_error, :continuation_unsupported})

      inbound_done?(state, sid) ->
        # RFC 9113 §5.1, half-closed (remote): the client already sent
        # END_STREAM, so it may not open the request again — a second HEADERS
        # here is a STREAM error of type STREAM_CLOSED, not trailers (h2spec
        # `5.1/6`). Decoded first so the shared HPACK table stays in step.
        case H2HpackCodecPair.decode(state.hpack, header_block) do
          {:ok, _decoded, hpack} ->
            stream_closed_error(%{state | hpack: hpack}, sid, :headers)

          {:error, reason} ->
            Logger.warning("[H2HolderCodec] HPACK decode error: #{inspect(reason)}")

            state
            |> send_inbound_goaway(H2HpackCodecPair.error_code(reason))
            |> close({:hpack_error, reason})
        end

      Map.has_key?(state.streams, sid) ->
        # HEADERS on an already-open stream are trailers (request-side trailers).
        state = mark_inbound_done(state, sid, end_stream?)
        handle_open_stream_headers(state, sid, end_stream?, header_block)

      idle_headers_stream?(state, sid) ->
        # RFC 9113 §5.1.1: client-initiated streams MUST use odd identifiers,
        # and an identifier below one already used is idle for ever after —
        # both are connection PROTOCOL_ERRORs. We used to decode-and-ignore a
        # lower id by a deliberate choice, and an EVEN id ABOVE the highest we
        # had seen was not checked at all: it was dispatched as a real request,
        # opening an upstream stream and burning a StreamBudget claim on a
        # stream the client is claiming as server-initiated (h2spec
        # `5.1.1/{1,2}`).
        handle_headers_on_idle_stream(state, sid, header_block)

      true ->
        state = mark_inbound_done(state, sid, end_stream?)
        handle_headers_new_stream(state, sid, end_stream?, header_block)
    end
  end

  # RFC 9113 §6.9.1: DATA past a receive window is a FLOW_CONTROL_ERROR. The
  # codec withholds WINDOW_UPDATE to pace an upload to what the upstream takes
  # (see `credit_tracked_data_flow/5`); that bounds what is buffered here, in
  # a bridge translator's mailbox and in an upstream holder only when a client
  # that sends on regardless is stopped. A stream's own window is asked about
  # only while the stream is tracked: its bookkeeping goes with its entry.
  defp handle_inbound_frame({:data, sid, end_stream?, payload, flow_size}, state) do
    scope = if Map.has_key?(state.streams, sid), do: sid, else: 0

    case H2FlowControl.check_recv(state.flow, scope, flow_size) do
      :ok ->
        accept_inbound_data(state, sid, end_stream?, payload, flow_size)

      {:error, :connection_window} ->
        Logger.warning(
          "[H2HolderCodec] DATA on stream #{sid} overruns the connection's receive window " <>
            "— GOAWAY(FLOW_CONTROL_ERROR)"
        )

        state = send_inbound_goaway(state, @h2_flow_control_error)
        close(state, {:flow_control_error, :connection_window})

      {:error, :stream_window} ->
        Logger.warning(
          "[H2HolderCodec] DATA on stream #{sid} overruns the stream's receive window " <>
            "— RST_STREAM(FLOW_CONTROL_ERROR)"
        )

        # The frame did arrive, so the connection is debited for it, and
        # credited: nothing will consume it.
        state = credit_orphan_data_flow(state, flow_size)
        state = send_inbound_rst(state, sid, @h2_flow_control_error)
        state = abort_upstream_side(state, sid, h2_cancel())
        release_stream(state, sid, termination: {:proxy_refused, :protocol_error})
    end
  end

  defp handle_inbound_frame({:rst_stream, sid, code}, state) do
    # The CLIENT reset this stream. Record that before releasing, so a later
    # frame on it is answered with a STREAM error rather than ignored (the
    # ignore rule in §5.1 covers streams WE reset) — h2spec `5.1/8`, `5.1/9`.
    #
    # Read the request-half mark BEFORE `remember_closed_sid/3` retires it:
    # whether the client had finished uploading decides the recorded abort
    # phase (feature 038).
    request_done? = MapSet.member?(state.inbound_done_sids, sid)
    open? = Map.has_key?(state.streams, sid)

    state = if open?, do: remember_closed_sid(state, sid, :peer_reset), else: state

    state
    |> release_reset_stream(sid, code, request_done?)
    |> then(&if(open?, do: spend_reset_allowance(&1), else: &1))
  end

  defp handle_inbound_frame({:settings, false, settings_kw}, state) do
    settings = Map.new(settings_kw)

    case validate_settings(settings) do
      :ok ->
        flow = H2FlowControl.apply_settings(state.flow, settings)
        hpack = H2HpackCodecPair.apply_settings(state.hpack, settings)

        peer_max_frame_size =
          clamp_max_frame_size(Map.get(settings, :max_frame_size, state.peer_max_frame_size))

        # A SETTINGS frame replayed from `prefix_bytes` was already ACKed by
        # the dispatcher; it is still applied above, just not answered twice.
        state =
          if state.replaying_prefix?,
            do: state,
            else: send_inbound(state, encode_frame(0x4, 0x1, 0, <<>>))

        # Remember the client-advertised values for the connection row.
        # Later SETTINGS frames overwrite earlier ones, matching RFC
        # semantics. The FIRST frame carrying a value of interest is also
        # flushed to the row immediately so ACTIVE connections show it in
        # the Monitor (the close write repeats it, harmlessly).
        client_settings = Map.merge(state.client_settings, settings)

        first_settings_of_interest? =
          state.client_settings[:max_concurrent_streams] == nil and
            state.client_settings[:initial_window_size] == nil and
            (client_settings[:max_concurrent_streams] != nil or
               client_settings[:initial_window_size] != nil)

        if first_settings_of_interest? and is_binary(state.inbound_connection_id) do
          ConnectionRecorder.update_inbound_client_settings(
            state.inbound_connection_id,
            client_settings[:max_concurrent_streams],
            client_settings[:initial_window_size]
          )
        end

        state = %{
          state
          | flow: flow,
            hpack: hpack,
            peer_max_frame_size: peer_max_frame_size,
            client_settings: client_settings
        }

        # INITIAL_WINDOW_SIZE deltas applied above may have unblocked
        # streams with queued pending bytes; try draining everything. The
        # SETTINGS frame itself is charged to the control-frame allowance.
        {state, _skipped} = drain_all_pending(state)
        state

      {:error, code, reason} ->
        # RFC 9113 §6.5.2: out-of-range SETTINGS values are connection errors.
        Logger.warning("[H2HolderCodec] invalid SETTINGS: #{reason}; GOAWAY(#{code})")
        state = send_inbound_goaway(state, code)
        close(state, {:settings_error, reason})
    end
  end

  defp handle_inbound_frame({:settings, true, _}, state), do: state

  defp handle_inbound_frame({:window_update, 0, increment}, state) do
    case H2FlowControl.apply_window_update(state.flow, 0, increment) do
      {:ok, new_flow} ->
        {state, skipped} = drain_all_pending(%{state | flow: new_flow})
        charge_futile_window_update(state, skipped)

      {:error, reason} ->
        # A bad connection-level WINDOW_UPDATE is a CONNECTION error — GOAWAY +
        # close rather than silently continuing with corrupted flow-control
        # accounting. The code differs by reason: §6.9 makes a ZERO increment a
        # PROTOCOL_ERROR, while §6.9.1 makes a window pushed above 2^31-1 a
        # FLOW_CONTROL_ERROR.
        code =
          case reason do
            :zero_increment -> @h2_protocol_error
            _ -> @h2_flow_control_error
          end

        Logger.warning(
          "[H2HolderCodec] connection WINDOW_UPDATE error: #{inspect(reason)}; GOAWAY(#{h2_error_name(code)})"
        )

        state = send_inbound_goaway(state, code)
        close(state, {:flow_control_error, reason})
    end
  end

  defp handle_inbound_frame({:window_update, sid, 0}, state)
       when sid > 0 and is_map_key(state.streams, sid) do
    # RFC 9113 §6.9: "A receiver MUST treat the receipt of a WINDOW_UPDATE
    # frame with an increment of 0 as a stream error of type PROTOCOL_ERROR."
    # This clause sits ahead of the general clause, which mapped it to
    # FLOW_CONTROL_ERROR — h2spec saw whichever the timing gave it (`6.9/2`).
    #
    # It is limited to streams we actually hold. §6.9's stream error does not
    # get to run before §5.1 does: on an IDLE stream the answer is a connection
    # PROTOCOL_ERROR, and RST_STREAM on an idle stream is itself a violation
    # the peer must treat as a connection error — the opposite of what the
    # forward door's pre-HEADERS peek answers for the same bytes. Untracked
    # sids therefore fall through to the clause below, which separates "idle,
    # never opened" (GOAWAY) from "released while the peer was still crediting"
    # (ignore). h2spec `6.9/2` uses an opened stream and still lands here.
    Logger.warning(
      "[H2HolderCodec] WINDOW_UPDATE with a zero increment on stream #{sid} — RST_STREAM(PROTOCOL_ERROR)"
    )

    state = send_inbound_rst(state, sid, @h2_protocol_error)

    if Map.has_key?(state.streams, sid) do
      state = abort_upstream_side(state, sid, h2_cancel())
      release_stream(state, sid, termination: {:proxy_refused, :protocol_error})
    else
      state
    end
  end

  defp handle_inbound_frame({:window_update, sid, _increment}, state)
       when not is_map_key(state.streams, sid) do
    if idle_stream?(state, sid) do
      # RFC 9113 §5.1: WINDOW_UPDATE on an idle stream is a connection
      # PROTOCOL_ERROR (h2spec `5.1/3`). Note we still never touch
      # `flow.stream_send` for this sid — see below.
      idle_stream_goaway(state, sid, :window_update)
    else
      # WINDOW_UPDATE for a stream we no longer track (released — normally the
      # peer crediting bytes as it drains a response, racing our release).
      # Ignore: applying it would call `Map.put(stream_send, sid, ...)` and
      # resurrect a per-stream entry that nothing ever cleans up, so
      # `flow.stream_send` grows without bound on long-lived connections and is
      # directly attacker-inflatable via spammed WINDOW_UPDATEs for arbitrary
      # sids.
      state
    end
  end

  defp handle_inbound_frame({:window_update, sid, increment}, state) do
    case Map.fetch(state.streams, sid) do
      # The stream's send window is made when the decision promotes it
      # (`initial_window_size`): a credit the client sends before then is
      # queued and applied after (`replay_pending/3`), or it was lost and a
      # response larger than the window stalled.
      {:ok, %{pending_decision: _pending} = entry} ->
        queue_pending_window(state, sid, entry, increment)

      _tracked ->
        apply_stream_window_update(state, sid, increment)
    end
  end

  defp handle_inbound_frame({:ping, false, payload}, state) do
    # Same rule as the SETTINGS ACK above: a PING replayed from `prefix_bytes`
    # was already answered inline by the dispatcher, and a second PING+ACK
    # with the same opaque payload is a frame the client never asked for.
    if state.replaying_prefix?,
      do: state,
      else: send_inbound(state, encode_frame(0x6, 0x1, 0, payload))
  end

  defp handle_inbound_frame({:ping, true, _}, state), do: state

  defp handle_inbound_frame({:goaway, _last_id, code, _debug}, state) do
    state = %{
      state
      | close_initiator: state.close_initiator || "client",
        goaway_error_code: state.goaway_error_code || h2_error_name(code)
    }

    # W8.10: the client's GOAWAY announces shutdown, but its in-flight
    # requests remain valid — RFC 9113 §6.8's last_stream_id constrains
    # streams WE initiated (server pushes, which we never make), not the
    # client's own. Pre-fix this closed immediately, truncating responses
    # the client was still waiting for. Now: stop accepting new streams
    # (see the `inbound_goaway?` gate in the HEADERS handler), let the
    # in-flight ones drain, and close once `streams` empties
    # (`release_stream/3` triggers it; the idle timeout backstops a
    # never-completing drain).
    state = %{state | inbound_goaway?: true}

    if map_size(state.streams) == 0 do
      close(state, :inbound_goaway)
    else
      Logger.debug(
        "[H2HolderCodec] inbound GOAWAY — draining #{map_size(state.streams)} " <>
          "in-flight stream(s) before close"
      )

      state
    end
  end

  defp handle_inbound_frame({:push_promise, _sid, _promised_id, _block}, state) do
    # RFC 7540 §6.6: a client cannot push, so receipt of PUSH_PROMISE MUST be
    # treated as a CONNECTION error of type PROTOCOL_ERROR — not a stream RST.
    # Closing the connection also sidesteps the shared-HPACK-decoder desync that
    # a stream-level RST would cause here (we never decode `_block`, so its
    # dynamic-table entries would be lost for every later HEADERS frame).
    Logger.warning(
      "[H2HolderCodec] inbound PUSH_PROMISE from client (illegal) — GOAWAY(PROTOCOL_ERROR)"
    )

    state
    |> send_inbound_goaway(@h2_protocol_error)
    |> close({:protocol_error, :client_push_promise})
  end

  # RFC 9113 §5.3.2 deprecates the priority SCHEME, so a well-formed PRIORITY
  # frame carries no signal we act on — but the router now decodes it (F20) so
  # its §6.3 / §5.3.1 rules are enforced and so it reaches the §6.10
  # interleave check (F21). Ignoring it here is the deprecation, explicitly.
  defp handle_inbound_frame({:priority, _sid, _stream_dep}, state), do: state

  # §6.3: a PRIORITY frame with a length other than 5 octets is a STREAM error
  # of type FRAME_SIZE_ERROR, and §5.3.1 makes a stream that depends on itself
  # a STREAM error of type PROTOCOL_ERROR — reset that one stream and leave
  # the connection (and every other tenant stream multiplexed on it) alone.
  #
  # Unless the stream is IDLE: §6.4 forbids RST_STREAM on an idle stream (a
  # conformant peer must treat one as a connection error against US), and
  # `send_inbound_rst/3` would record the never-opened sid as `:we_reset`,
  # which `mark_inbound_done/3` refuses to re-arm — a stream legitimately
  # opened on that sid later would then run with half-closed(remote)
  # enforcement silently disabled. Escalate the idle case to the connection
  # error it has to be.
  defp handle_inbound_frame({:priority_error, sid, reason}, state)
       when reason in [:frame_size, :self_dependency] do
    {code, label} =
      case reason do
        :frame_size -> {@h2_frame_size_error, "a bad length"}
        :self_dependency -> {@h2_protocol_error, "a self-dependency"}
      end

    if idle_stream?(state, sid) do
      Logger.warning(
        "[H2HolderCodec] inbound PRIORITY frame with #{label} on idle stream #{sid} — GOAWAY"
      )

      state
      |> send_inbound_goaway(code)
      |> close({:protocol_error, {:priority_error, reason, sid}})
    else
      Logger.warning(
        "[H2HolderCodec] inbound PRIORITY frame with #{label} sid=#{sid} — RST_STREAM"
      )

      state = send_inbound_rst(state, sid, code)
      abort_and_release_if_tracked(state, sid)
    end
  end

  # §5.3.1: a HEADERS frame whose priority field depends on itself is a
  # STREAM error of type PROTOCOL_ERROR. The router carries the header block
  # along so the shared HPACK decoder stays in step with the peer's encoder
  # before the stream is refused; `highest_inbound_sid` is bumped so a replay
  # of the sid answers as a closed stream instead of reopening.
  defp handle_inbound_frame({:headers_priority_error, sid, header_block}, state) do
    case H2HpackCodecPair.decode(state.hpack, header_block) do
      {:ok, _decoded, hpack} ->
        state = %{state | hpack: hpack, highest_inbound_sid: max(state.highest_inbound_sid, sid)}

        Logger.warning(
          "[H2HolderCodec] inbound HEADERS with a self-dependent priority field sid=#{sid} — RST_STREAM(PROTOCOL_ERROR)"
        )

        state = send_inbound_rst(state, sid, @h2_protocol_error)
        abort_and_release_if_tracked(state, sid)

      {:error, reason} ->
        Logger.warning("[H2HolderCodec] HPACK decode error: #{inspect(reason)}")

        state
        |> send_inbound_goaway(H2HpackCodecPair.error_code(reason))
        |> close({:hpack_error, reason})
    end
  end

  defp handle_inbound_frame({:continuation, _sid, _end_headers?, _block}, state) do
    # We don't support CONTINUATION (single-frame HEADERS only). A
    # CONTINUATION reaching us is either part of an unsupported sequence or
    # unsolicited — both are CONNECTION-level PROTOCOL_ERRORs per RFC 7540
    # §6.10. GOAWAY + close rather than silently ignoring it.
    Logger.warning(
      "[H2HolderCodec] inbound CONTINUATION frame (unsupported) — GOAWAY(PROTOCOL_ERROR)"
    )

    state
    |> send_inbound_goaway(@h2_protocol_error)
    |> close({:protocol_error, :continuation_unsupported})
  end

  defp handle_inbound_frame(_other, state), do: state

  defp release_reset_stream(state, sid, code, request_done?) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{bridge_translator: translator}} when not is_nil(translator) ->
        # Bridge-served stream — the translator is blocked inside
        # `H1Connection.recv_response_head` (or similar), waiting on a
        # slow upstream. `:abort` alone would only be processed once
        # that recv returns naturally, which for a 5-second sleep handler
        # means the upstream worker (and TestServer's GenServer) is
        # blocked the full duration. Kill the translator outright; the
        # link is severed first so the EXIT message lands in our mailbox
        # for the trap-exit handler to drain. NimblePool sees the caller
        # die mid-checkout and drops the worker, which closes the H1
        # socket — Bandit upstream sees TCP RST and aborts the in-flight
        # Plug invocation.
        kill_bridge_translator(translator)

        state = %{
          state
          | dying_translators: MapSet.put(state.dying_translators, translator.pid)
        }

        release_stream(state, sid, termination: {:rst_stream, code}, request_done?: request_done?)

      {:ok, %{handle: nil}} ->
        # Mock-served stream — no upstream to reset.
        release_stream(state, sid, termination: {:rst_stream, code}, request_done?: request_done?)

      {:ok, %{handle: handle}} ->
        H2ConnectionHolder.reset_stream(handle, code)
        # The CLIENT cancelled (feature 038): its reset code is the reason,
        # and the termination is what keeps this row out of rate-limit
        # sampling (FR-007).
        release_stream(state, sid, termination: {:rst_stream, code}, request_done?: request_done?)

      :error ->
        if idle_stream?(state, sid) do
          # RFC 9113 §5.1 / §6.4: RST_STREAM on a stream that has never been
          # opened is a connection PROTOCOL_ERROR (h2spec `5.1/2`, `6.4/2`).
          idle_stream_goaway(state, sid, :rst_stream)
        else
          # A stream we already released — the peer resetting something we
          # finished with is the §5.1 race, not an error.
          state
        end
    end
  end

  # One reset of an open stream out of the allowance. The stream itself is
  # released first, like any other; what ends is the connection, once the
  # bucket is empty.
  # A stream the codec had to reset because of the client's own frame costs
  # what a client reset costs, and the client chooses when: HEADERS followed by
  # a WINDOW_UPDATE of zero, a DATA frame past the window, a second HEADERS or
  # a bad PRIORITY each end in `send_inbound_rst/3`, an aborted upstream
  # request and a recorded row, with concurrency never rising. Only the
  # client's RST_STREAM was counted, so that loop ran free (CVE-2025-8671,
  # "MadeYouReset"). `send_inbound_rst/3` notes the debt and it is settled
  # here, once the frame that caused it has been handled in full: the callers
  # go on to release the stream, and must not do that on a closed state.
  defp charge_owed_resets(%{resets_owed: 0} = state), do: state

  defp charge_owed_resets(%{resets_owed: owed} = state) do
    Enum.reduce(1..owed, %{state | resets_owed: 0}, fn _n, acc -> spend_reset_allowance(acc) end)
  end

  defp spend_reset_allowance(%{open?: false} = state), do: state

  defp spend_reset_allowance(state) do
    now = System.monotonic_time(:millisecond)
    refill = (now - state.reset_tokens_at) * state.reset_refill_per_second
    tokens = min(state.reset_tokens_milli + refill, state.reset_burst_milli)

    if tokens >= 1_000 do
      %{state | reset_tokens_milli: tokens - 1_000, reset_tokens_at: now}
    else
      Logger.warning(
        "[H2HolderCodec] client #{state.client_ip} reset more open streams than the " <>
          "allowance of #{div(state.reset_burst_milli, 1_000)} plus " <>
          "#{state.reset_refill_per_second}/s — GOAWAY(ENHANCE_YOUR_CALM)"
      )

      state = send_inbound_goaway(state, @h2_enhance_your_calm)
      close(state, {:protocol_error, :reset_allowance_spent})
    end
  end

  defp accept_inbound_data(state, sid, end_stream?, payload, flow_size) do
    # `flow_size` (Pad Length + Data + Padding) is what the peer debited from
    # its send window; credit WINDOW_UPDATE against it, not the unpadded
    # `byte_size(payload)`, or a padded peer under-credits and stalls.
    state = credit_inbound_data_flow(state, sid, flow_size, byte_size(payload))

    # RFC 9113 §5.1, half-closed (remote): the client sent END_STREAM, so its
    # request half is finished and DATA on it is a STREAM error of type
    # STREAM_CLOSED (h2spec `5.1/5`). We used to forward it to the upstream.
    if inbound_done?(state, sid) do
      stream_closed_error(state, sid, :data)
    else
      # Mark only sids we actually track: for an untracked sid the dispatch
      # below either refuses the frame or ignores it, and the ignore branch
      # (a sid evicted from the bounded `closed_sids`) never cleans the mark
      # up — `inbound_done_sids` would grow one entry per old sid for the
      # life of the connection, defeating the @max_closed_sids bound.
      state =
        if Map.has_key?(state.streams, sid),
          do: mark_inbound_done(state, sid, end_stream?),
          else: state

      case count_request_length(state, sid, byte_size(payload), end_stream?) do
        {:ok, state} -> dispatch_inbound_data(state, sid, end_stream?, payload)
        {:malformed, reason} -> refuse_malformed_request(state, sid, reason)
      end
    end
  end

  # ── handle_inbound_frame HEADERS/DATA branch helpers ────────────────────
  defp dispatch_inbound_data(state, sid, end_stream?, payload) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{pending_decision: _pending} = entry} ->
        handle_pending_data(state, sid, entry, payload, end_stream?)

      {:ok, %{answer_wait?: true}} ->
        # A phase before the stream's answer runs (`enter_answer_wait/4`):
        # the body, credited on receipt, has nowhere to go.
        state

      # Behind a held start still uploading (`start_upload/6`'s `follow`).
      {:ok, %{upload: %{follow?: true}} = entry} ->
        queue_behind_upload(state, sid, entry, payload, end_stream?)

      entry ->
        dispatch_tracked_data(state, sid, end_stream?, payload, entry)
    end
  end

  defp dispatch_tracked_data(state, sid, end_stream?, payload, entry) do
    case entry do
      {:ok, %{mock_served?: true} = entry} ->
        # Mock already served on this stream — discard the request body
        # but keep acking flow control (above) so the client can finish.
        # Release on end_stream so the synthetic exchange is recorded; an
        # answer still being sent paced is released when it is out.
        if end_stream? do
          if stream_fully_drained?(state, sid),
            do: release_stream(state, sid),
            else: mark_inbound_done(state, sid)
        else
          entry = progress_body_floor(entry, byte_size(payload), false)
          %{state | streams: Map.put(state.streams, sid, entry)}
        end

      {:ok, %{request_filters: _filters} = entry} ->
        stream_request_data(state, sid, entry, payload, end_stream?)

      {:ok, %{bridge_translator: translator, rec: rec} = entry} ->
        # T026: H2→H1 bridge — forward DATA chunks to the translator,
        # which writes them to the outbound H1 socket. Recording captures
        # the request body bytes.
        H2ToH1Translator.feed_body(translator, payload, end_stream?)
        new_rec = Recording.capture_request_data(rec, payload)

        new_entry = %{
          entry
          | rec: new_rec,
            inbound_done?: Map.get(entry, :inbound_done?, false) or end_stream?
        }

        %{state | streams: Map.put(state.streams, sid, new_entry)}

      {:ok, %{deferred?: true} = entry} ->
        handle_deferred_data(state, sid, entry, payload, end_stream?)

      {:ok, %{handle: handle} = entry} when not is_nil(handle) ->
        # Per-DATA-frame hot path: async forward (cast). The old synchronous
        # GenServer.call per 16 KiB frame head-of-line-blocked the codec's
        # event loop for every multiplexed inbound stream; the reply was only
        # used to map errors to RST+release, which now arrives as a
        # {:send_error, _} event (see the send-path note above).
        :ok = H2ConnectionHolder.send_data_async(handle, payload, end_stream?)
        new_rec = Recording.capture_request_data(entry.rec, payload)

        entry =
          %{entry | rec: new_rec}
          |> progress_body_floor(byte_size(payload), end_stream?)
          |> hold_stream_credit(byte_size(payload))
          |> keep_for_renewal(payload)

        %{state | streams: Map.put(state.streams, sid, entry)}

      _ ->
        dispatch_data_without_stream(state, sid)
    end
  end

  # DATA arrived for a stream we hold no entry for: either it was never opened,
  # or it is already gone. Which of those decides between a connection error, a
  # stream error and silence.
  defp dispatch_data_without_stream(state, sid) do
    cond do
      idle_stream?(state, sid) ->
        # RFC 9113 §5.1: any frame other than HEADERS or PRIORITY on a
        # stream in the idle state is a connection PROTOCOL_ERROR (h2spec
        # `5.1/1`). The connection-level flow credit already happened, so
        # the window does not leak on the way out.
        idle_stream_goaway(state, sid, :data)

      Map.get(state.closed_sids, sid) == :completed ->
        # Closed by the client's own END_STREAM — a CONNECTION error
        # (h2spec `5.1/11`, `6.1/2`).
        stream_closed_connection_error(state, sid, :data)

      Map.get(state.closed_sids, sid) == :peer_reset ->
        # The client reset it and then kept sending — a STREAM error
        # (h2spec `5.1/8`).
        stream_closed_error(state, sid, :data)

      true ->
        # A stream WE reset (§5.1: frames the peer already had in flight
        # MUST be ignored), or one that has fallen off the bounded set.
        state
    end
  end

  defp handle_inbound_trailers(state, sid, end_stream?, header_block) do
    case H2HpackCodecPair.decode(state.hpack, header_block) do
      {:ok, decoded, hpack} ->
        # Decode BEFORE deciding anything, even when we are about to refuse:
        # the HPACK table is shared by every stream on the connection, so
        # skipping a block desynchronises our decoder from the peer's encoder
        # and the failure resurfaces later as a confusing COMPRESSION_ERROR.
        state = %{state | hpack: hpack}
        entry = Map.fetch!(state.streams, sid)

        # Deferred Phase-B entry whose request ends in these trailers
        # (HEADERS + END_STREAM): the DATA handler's end_stream dispatch
        # never fires for this shape, so dispatch HERE — evaluate the
        # buffered body (mock/spy), open the upstream stream, flush the
        # buffered DATA WITHOUT END_STREAM, and forward the trailers so
        # THEY carry END_STREAM upstream (normal H2 trailer semantics).
        # Before this, the entry fell to the record-only clause below,
        # the upstream stream never opened, and the client stalled.
        cond do
          # RFC 9113 §8.1: a second HEADERS block on a stream is the trailer
          # section, and "the trailer section MUST carry END_STREAM". Without
          # it this is a second REQUEST head on an open stream — h2spec
          # `http2/8.1/1`, which we served with a normal 200. `%{true -> :ok}`
          # in forward_inbound_trailers/4 used to note this violation and
          # forward it anyway.
          not end_stream? ->
            Logger.warning(
              "[H2HolderCodec] second HEADERS without END_STREAM on stream #{sid} — RST_STREAM(PROTOCOL_ERROR)"
            )

            state = send_inbound_rst(state, sid, @h2_protocol_error)
            state = abort_upstream_side(state, sid, h2_cancel())
            release_stream(state, sid, termination: {:proxy_refused, :protocol_error})

          # RFC 9113 §8.3: pseudo-header fields are defined only for the
          # leading header block (`http2/8.1.2.1/3`); names and values are
          # held to the header block's rules.
          match?({:error, _}, HeaderTranslator.validate_trailers(decoded)) ->
            {:error, reason} = HeaderTranslator.validate_trailers(decoded)

            Logger.warning(
              "[H2HolderCodec] malformed request trailers (#{inspect(reason)}) on stream #{sid} " <>
                "— RST_STREAM(PROTOCOL_ERROR)"
            )

            state = send_inbound_rst(state, sid, @h2_protocol_error)
            state = abort_upstream_side(state, sid, h2_cancel())
            release_stream(state, sid, termination: {:proxy_refused, :protocol_error})

          is_map_key(entry, :pending_decision) ->
            queue_pending_trailers(state, sid, entry, decoded)

          Map.get(entry, :deferred?, false) ->
            dispatch_deferred_end_stream(state, sid, decoded)

          true ->
            forward_inbound_trailers(state, sid, entry, decoded)
        end

      {:error, reason} ->
        Logger.warning("[H2HolderCodec] HPACK decode error: #{inspect(reason)}")

        state
        |> send_inbound_goaway(H2HpackCodecPair.error_code(reason))
        |> close({:hpack_error, reason})
    end
  end

  # Route decoded request trailers by entry kind:
  #   * mock-served — synthetic response, no upstream; record only.
  #   * bridge stream (`handle: nil`, translator handle on the entry) —
  #     forward to the H2→H1 translator, which writes them as H1 chunked
  #     trailers. Calling `H2ConnectionHolder.send_trailers/2` with the
  #     bridge's nil handle was a FunctionClauseError that tore down the
  #     WHOLE inbound connection (every multiplexed stream) via
  #     handle_connection's catch.
  #   * holder stream — forward upstream via the holder.
  #   * anything else (deferred entry without END_STREAM — a peer protocol
  #     violation, RFC 9113 §8.1; `handle: nil`) — record only.
  defp forward_inbound_trailers(state, sid, entry, decoded) do
    # A draft token names a draft in the head alone; one sent as a trailer
    # reaches neither the upstream nor the recording.
    {_presented, decoded} = DraftCall.take(decoded)

    # Behind a held start still uploading (`start_upload/6`'s `follow`):
    # the trailers go after it and its tail.
    entry =
      case entry do
        %{upload: %{follow?: true} = upload} ->
          trailers = if Map.get(entry, :handle), do: forwardable_trailers(decoded), else: decoded
          %{entry | upload: %{upload | trailers: trailers}}

        _ ->
          entry
      end

    cond do
      Map.get(entry, :mock_served?, false) ->
        :ok

      match?(%{follow?: true}, Map.get(entry, :upload)) ->
        :ok

      match?(%{pid: pid} when is_pid(pid), Map.get(entry, :bridge_translator)) ->
        H2ToH1Translator.feed_trailers(entry.bridge_translator, decoded)

      # The bridge's translator drops the fields a trailer section may not
      # carry (RFC 9110 §6.5.1); the holder path re-encodes onto a shared
      # upstream connection and has to drop them too.
      not is_nil(Map.get(entry, :handle)) ->
        _ = H2ConnectionHolder.send_trailers(entry.handle, forwardable_trailers(decoded))

      true ->
        :ok
    end

    new_rec =
      if is_nil(entry.rec),
        do: entry.rec,
        else: Recording.append_request_headers(entry.rec, decoded)

    # Trailers are not kept: a request that sent them is not sent again.
    entry = unreplayable(%{entry | rec: new_rec})
    %{state | streams: Map.put(state.streams, sid, entry)}
  end

  defp forwardable_trailers(decoded) do
    forbidden = H1Grammar.forbidden_trailer_fields()
    hop_set = HeaderTranslator.compute_hop_set(decoded)

    # `decoded` passed `HeaderTranslator.validate_trailers/1` before it was
    # routed or queued: its names are lower case, matched as they are.
    Enum.reject(decoded, fn {k, _v} -> k in forbidden or k in hop_set end)
  end

  # HEADERS on a stream id we already opened-and-closed (or an out-of-
  # order lower id): RFC 9113 §5.1 STREAM_CLOSED. Dispatching it as a new
  # request would open a phantom upstream stream (forward-proxy authority
  # mode) or burn a StreamBudget claim + RST with INTERNAL_ERROR. Drop it
  # — but still decode the HPACK block so the SHARED decoder dynamic table
  # stays in lockstep (skipping the decode desyncs every later HEADERS).
  # HEADERS on a stream that was never opened — an even identifier (the client
  # claiming a server-initiated stream) or one below an identifier already used.
  # The block is DECODED first and only then refused: the HPACK dynamic table is
  # shared by every stream on the connection, so skipping a block desynchronises
  # our decoder from the peer's encoder and the real failure resurfaces later as
  # a confusing COMPRESSION_ERROR. That was the original reason this path
  # decoded-and-ignored; the ignoring is what changed.
  defp handle_headers_on_idle_stream(state, sid, header_block) do
    case H2HpackCodecPair.decode(state.hpack, header_block) do
      {:ok, _decoded, hpack} ->
        state = %{state | hpack: hpack}

        case Map.get(state.closed_sids, sid) do
          # Closed by the client's END_STREAM: §5.1 makes this a CONNECTION
          # error, and h2spec `5.1/12` accepts nothing weaker — it rejects the
          # RST_STREAM that a plain "closed means stream error" reading emits.
          :completed ->
            stream_closed_connection_error(state, sid, :headers)

          # The client reset it: a STREAM error (h2spec `5.1/9`).
          :peer_reset ->
            stream_closed_error(state, sid, :headers)

          # A stream WE reset: §5.1 says ignore what was already in flight.
          :we_reset ->
            state

          # Never opened — an even identifier, or one below the highest that
          # was skipped. §5.1.1 makes that a connection error.
          #
          # Unless the record simply aged out: `closed_sids` holds only
          # @max_closed_sids entries, and past that the oldest is evicted. A
          # sid at or below the eviction watermark WAS opened and closed, so
          # answering the connection error here would tear down a healthy
          # multiplexed connection — every other tenant's streams with it —
          # over nothing but our own bookkeeping limit. Treat it as the closed
          # stream it is. Streams above the watermark are unaffected, so a
          # fresh connection (h2spec `5.1.1/2`, where nothing has been evicted)
          # still gets the connection error.
          # ODD sids only: an even id can never have been client-opened
          # (§5.1.1), so it cannot have aged out of the record — HEADERS on
          # it stays the mandated connection PROTOCOL_ERROR (and an RST on
          # that idle stream would itself violate §6.4).
          nil ->
            if not even_stream_id?(sid) and sid <= state.evicted_sid_watermark do
              stream_closed_error(state, sid, :headers)
            else
              idle_stream_goaway(state, sid, :headers)
            end
        end

      {:error, reason} ->
        Logger.warning("[H2HolderCodec] HPACK decode error: #{inspect(reason)}")

        state
        |> send_inbound_goaway(H2HpackCodecPair.error_code(reason))
        |> close({:hpack_error, reason})
    end
  end

  # RFC 9113 §5.1: a stream is idle until a HEADERS opens it. Client-initiated
  # streams are odd (§5.1.1), so ANY even identifier is idle for ever — the
  # client is claiming a stream only a server may open. An odd identifier is
  # idle while it is above the highest we have seen; at or below that it was
  # opened once and is closed, which is a STREAM error rather than a connection
  # one and is handled elsewhere.
  #
  # NOTE while step 5 of the H2 conformance plan is outstanding: an odd
  # identifier at or below `highest_inbound_sid` that is not tracked is treated
  # as idle here, because we cannot yet tell "never opened" from "opened and
  # closed". That is what h2spec `5.1.1/2` sends. Once the bounded closed-sid
  # set lands, the closed ones must answer STREAM_CLOSED instead.
  # For DATA / RST_STREAM / WINDOW_UPDATE. A LOWER, untracked identifier is
  # deliberately NOT idle here: that stream was opened and closed, and §5.1 says
  # frames the peer already had in flight when we reset it MUST be ignored. That
  # exception is the whole reason those three frame kinds were dropped silently,
  # and turning it into a refusal is a STREAM error, not this connection one.
  defp idle_stream?(state, sid) do
    not Map.has_key?(state.streams, sid) and
      (even_stream_id?(sid) or sid > state.highest_inbound_sid)
  end

  # For HEADERS, where the rule is the other way round: an identifier ABOVE the
  # highest opens a new stream (that is the normal case), while one at or below
  # it can never be opened again (§5.1.1) — h2spec `5.1.1/2`.
  defp idle_headers_stream?(state, sid) do
    even_stream_id?(sid) or sid <= state.highest_inbound_sid
  end

  defp even_stream_id?(sid), do: rem(sid, 2) == 0

  # Remember how a stream ended. `send_inbound_rst/3` marks `:we_reset` and
  # `release_stream/3` marks `:closed`, and the first mark for a sid wins — so
  # a stream we reset stays `:we_reset` even though the RST is followed by a
  # release. That distinction is the §5.1 exception: frames the peer already
  # had in flight when we reset MUST be ignored, while frames on a stream that
  # ended any other way are answered with STREAM_CLOSED.
  defp remember_closed_sid(state, sid, how) do
    if Map.has_key?(state.closed_sids, sid) or sid == 0 do
      state
    else
      # This sid is finished, so its inbound-half bookkeeping is spent. Dropping
      # it HERE is what bounds `inbound_done_sids`: the mark is written before a
      # stream is promoted, so a stream refused before promotion (a budget
      # RST_STREAM(REFUSED_STREAM), say) never reaches `release_stream/3`'s
      # delete and used to leave an entry behind for the life of the
      # connection — an uncapped MapSet next to a 256-entry `closed_sids`.
      # `mark_inbound_done/3` refuses to re-add a closed sid, so this holds.
      state = %{state | inbound_done_sids: MapSet.delete(state.inbound_done_sids, sid)}

      closed = Map.put(state.closed_sids, sid, how)
      fifo = :queue.in(sid, state.closed_sids_fifo)

      if map_size(closed) > @max_closed_sids do
        {{:value, oldest}, fifo} = :queue.out(fifo)

        %{
          state
          | closed_sids: Map.delete(closed, oldest),
            closed_sids_fifo: fifo,
            evicted_sid_watermark: max(state.evicted_sid_watermark, oldest)
        }
      else
        %{state | closed_sids: closed, closed_sids_fifo: fifo}
      end
    end
  end

  # §5.1: a frame received after the stream was closed by END_STREAM is a
  # CONNECTION error of type STREAM_CLOSED.
  defp stream_closed_connection_error(state, sid, frame_kind) do
    Logger.warning(
      "[H2HolderCodec] #{frame_kind} on stream #{sid}, closed by END_STREAM — GOAWAY(STREAM_CLOSED)"
    )

    state
    |> send_inbound_goaway(@h2_stream_closed)
    |> close({:protocol_error, {:stream_closed, frame_kind}})
  end

  # After an inbound RST_STREAM on a sid we may still be holding: tear the
  # upstream half down and drop the entry. Without this the upstream keeps
  # streaming into a stream the client has discarded, and both the `streams`
  # entry and its StreamBudget claim leak until the connection closes.
  defp abort_and_release_if_tracked(state, sid) do
    if Map.has_key?(state.streams, sid) do
      state = abort_upstream_side(state, sid, h2_cancel())
      release_stream(state, sid, termination: {:proxy_refused, :protocol_error})
    else
      state
    end
  end

  # A stream error on a stream that has ended: RST_STREAM(STREAM_CLOSED) and,
  # if anything is still tracked for it, tear the upstream half down first.
  defp stream_closed_error(state, sid, frame_kind) do
    Logger.debug(
      "[H2HolderCodec] #{frame_kind} on closed stream #{sid} — RST_STREAM(STREAM_CLOSED)"
    )

    state = send_inbound_rst(state, sid, @h2_stream_closed)

    if Map.has_key?(state.streams, sid) do
      state = abort_upstream_side(state, sid, h2_cancel())
      release_stream(state, sid, termination: {:proxy_refused, :protocol_error})
    else
      state
    end
  end

  # True once the client has sent END_STREAM for this stream's request half.
  defp inbound_done?(state, sid), do: MapSet.member?(state.inbound_done_sids, sid)

  # Never re-arm a sid that is already closed. Frames the peer had in flight
  # when we reset a stream keep arriving (§5.1 says to ignore them); marking
  # those would put the entry back after `remember_closed_sid/3` dropped it,
  # and would also make the `inbound_done?` checks answer STREAM_CLOSED where
  # the `:we_reset` branches are supposed to stay silent.
  defp mark_inbound_done(state, sid, true) do
    if Map.has_key?(state.closed_sids, sid) do
      state
    else
      %{state | inbound_done_sids: MapSet.put(state.inbound_done_sids, sid)}
      |> start_pending_head_timer(sid)
    end
  end

  defp mark_inbound_done(state, _sid, false), do: state

  defp idle_stream_goaway(state, sid, frame_kind) do
    Logger.warning(
      "[H2HolderCodec] #{frame_kind} on idle stream #{sid} " <>
        "(highest=#{state.highest_inbound_sid}) — GOAWAY(PROTOCOL_ERROR)"
    )

    state
    |> send_inbound_goaway(@h2_protocol_error)
    |> close({:protocol_error, {:idle_stream, frame_kind}})
  end

  # Request trailers: the `content-length` count must be complete once they
  # end the stream (see `count_request_length/4`).
  defp handle_open_stream_headers(state, sid, end_stream?, header_block) do
    case count_request_length(state, sid, 0, end_stream?) do
      {:ok, state} ->
        handle_inbound_trailers(state, sid, end_stream?, header_block)

      {:malformed, reason} ->
        # Decoded first so the shared HPACK table stays in step.
        case H2HpackCodecPair.decode(state.hpack, header_block) do
          {:ok, _decoded, hpack} ->
            refuse_malformed_request(%{state | hpack: hpack}, sid, reason)

          {:error, hpack_reason} ->
            Logger.warning("[H2HolderCodec] HPACK decode error: #{inspect(hpack_reason)}")

            state
            |> send_inbound_goaway(H2HpackCodecPair.error_code(hpack_reason))
            |> close({:hpack_error, hpack_reason})
        end
    end
  end

  defp handle_headers_new_stream(state, sid, end_stream?, header_block) do
    case H2HpackCodecPair.decode(state.hpack, header_block) do
      {:ok, decoded, hpack} ->
        state = %{state | hpack: hpack, highest_inbound_sid: sid}

        if state.inbound_goaway? do
          # W8.10: the client already sent GOAWAY — refuse streams it
          # opens after it (racing its own shutdown). Decoding above
          # still ran, so the shared HPACK dynamic table stays in sync.
          state |> send_inbound_rst(sid, @h2_refused_stream) |> count_refusal("client_goaway")
        else
          case request_content_length(decoded) do
            declared when end_stream? and is_integer(declared) and declared > 0 ->
              refuse_bodiless_request(state, sid, declared)

            declared ->
              state
              |> dispatch_new_stream(sid, decoded, end_stream?)
              |> start_request_count(sid, declared, end_stream?)
          end
        end

      {:error, reason} ->
        Logger.warning("[H2HolderCodec] HPACK decode error: #{inspect(reason)}")

        state
        |> send_inbound_goaway(H2HpackCodecPair.error_code(reason))
        |> close({:hpack_error, reason})
    end
  end

  # Credit inbound DATA against flow control, routing by stream kind (bridge
  # backpressure, same-protocol H2→H2 upload held until the holder has written
  # it, any other tracked stream, or orphan).
  defp credit_inbound_data_flow(state, _sid, 0, _payload_size), do: state

  defp credit_inbound_data_flow(state, sid, flow_size, payload_size) do
    case Map.fetch(state.streams, sid) do
      {:ok, entry} -> credit_tracked_data_flow(state, sid, entry, flow_size, payload_size)
      :error -> credit_orphan_data_flow(state, flow_size)
    end
  end

  defp credit_tracked_data_flow(state, sid, entry, flow_size, payload_size) do
    cond do
      # A stream whose decision is pending queues the bytes
      # (`handle_pending_data/5`): the connection is credited at once, the
      # stream once the queue is replayed (`replay_pending/3`), so what one
      # stream can queue is its receive window.
      is_map_key(entry, :pending_decision) ->
        flow = H2FlowControl.record_recv_held(state.flow, sid, flow_size, payload_size)
        maybe_send_window_update(%{state | flow: flow}, 0)

      bridge_stream?(state, sid) ->
        # H2->H1 request backpressure (W2): shrink the recv window but DO NOT
        # credit WINDOW_UPDATE yet. `H2ToH1Translator` acks each chunk after it
        # writes it to the (blocking) H1 upstream socket; `{:ack_recv, n}` then
        # drives the crediting. This chains the client's send rate to the
        # upstream's drain — without it a fast uploader against a slow upstream
        # grows the translator's mailbox without bound (OOM).
        %{state | flow: H2FlowControl.record_recv_unacked(state.flow, sid, flow_size)}

      forwards_to_holder?(entry) ->
        # Same-protocol (H2→H2) upload: `dispatch_inbound_data/4` casts the
        # payload to the upstream holder, and the STREAM's credit waits for the
        # holder's `{:data_sent, n}` (see that event). Crediting on receipt let
        # a fast uploader outrun the holder in two ways no cap inside the
        # holder could see: window-blocked bytes in its `pending` (it aborts
        # the stream at 16 MiB), and — when the upstream leaves its H2 windows
        # open but stops reading its TCP socket — casts piling up in the
        # mailbox of a holder blocked in `send`, without any bound. Held, one
        # stream has at most its receive window (`@initial_window_size`) on
        # the way to the holder. The CONNECTION is credited at once, so the
        # client's other streams are not stalled behind this one. Padding
        # never reaches the holder, so it is credited here.
        flow = H2FlowControl.record_recv_held(state.flow, sid, flow_size, payload_size)

        %{state | flow: flow}
        |> maybe_send_window_update(0)
        |> maybe_send_window_update(sid)

      true ->
        # The codec consumes these bytes itself (body inspection, a mock that
        # was already served): credit on receipt. The inspection buffer's cap
        # bounds what that can hold.
        flow = H2FlowControl.record_recv(state.flow, sid, flow_size)

        %{state | flow: flow}
        |> maybe_send_window_update(0)
        |> maybe_send_window_update(sid)
    end
  end

  # DATA for a stream we no longer (or never) track — typically the client
  # racing our own RST_STREAM. Credit at the CONNECTION level only:
  # `record_recv/3` would resurrect per-sid stream_recv / stream_drained
  # entries that nothing ever cleans up, and the stream-level WINDOW_UPDATE
  # would target a closed stream.
  defp credit_orphan_data_flow(state, flow_size) do
    flow = H2FlowControl.record_recv_orphan(state.flow, flow_size)
    maybe_send_window_update(%{state | flow: flow}, 0)
  end

  # The arm of `dispatch_inbound_data/4` that hands DATA to the upstream
  # holder — keep the two in step.
  defp forwards_to_holder?(%{mock_served?: true}), do: false
  defp forwards_to_holder?(%{deferred?: true}), do: false
  defp forwards_to_holder?(%{handle: handle}) when not is_nil(handle), do: true
  defp forwards_to_holder?(_entry), do: false

  # Phase B (T011): accumulate raw bytes + feed the inspection buffer, then
  # decide whether to keep buffering, flush early (terminal inspection state),
  # or dispatch on end_stream.
  #
  # A `:transform` hold feeds its spool instead (`defer_phase_b/5`), and its
  # size is the check against the hold's cap. A spool that fails at the
  # spill hands back every byte fed: the stream goes on untouched, the
  # steps bypassed ("spool failed"); one that lost bytes resets the stream.
  defp handle_deferred_data(
         state,
         sid,
         %{spool: %BodySpool{} = spool} = entry,
         payload,
         end_stream?
       ) do
    case BodySpool.feed(spool, payload) do
      {:ok, spool} ->
        entry = progress_body_floor(%{entry | spool: spool}, byte_size(payload), end_stream?)
        state = %{state | streams: Map.put(state.streams, sid, entry)}

        cond do
          BodySpool.size(spool) > entry.hold_cap ->
            flush_deferred_overcap(state, sid, end_stream?)

          end_stream? ->
            dispatch_deferred_end_stream(state, sid)

          true ->
            state
        end

      {:error, cause, recovered} when is_binary(recovered) ->
        entry =
          %{entry | spool: nil, deferred_data: [recovered]}
          |> Map.put(:skip_reason, Unheld.spool(cause))
          |> progress_body_floor(byte_size(payload), end_stream?)

        state = %{state | streams: Map.put(state.streams, sid, entry)}
        flush_deferred_overcap(state, sid, end_stream?)

      # The disk budget is full and the bytes already written are gone:
      # the request is refused with a 503 and `Retry-After`, as one whose
      # spool could not start is (`Unheld.status/2`).
      {:error, :disk_budget, nil} ->
        exchange =
          state
          |> pending_exchange(sid)
          |> BodyRewrite.codec_refusal(Unheld.disk_budget(), :request)

        serve_held_answer(state, sid, entry.deferred_headers, PipelineHook.stop(exchange))

      {:error, :spool_failed, nil} ->
        state = send_inbound_rst(state, sid, @h2_internal_error)
        release_stream(state, sid, termination: {:proxy_error, :internal_error})
    end
  end

  defp handle_deferred_data(state, sid, entry, payload, end_stream?) do
    new_buffer =
      case InspectionBuffer.feed(entry.inspection_buffer, payload) do
        {:ok, b} -> b
        {:over_cap, b} -> b
        {:over_time, b} -> b
        {:encoding_unsupported, b} -> b
        _ -> entry.inspection_buffer
      end

    new_entry =
      %{
        entry
        | deferred_data: [payload | entry.deferred_data],
          inspection_buffer: new_buffer
      }
      |> progress_body_floor(byte_size(payload), end_stream?)

    state = %{state | streams: Map.put(state.streams, sid, new_entry)}

    cond do
      # Any terminal inspection state (`:over_cap`, `:over_time`,
      # `:encoding_unsupported`) means body matchers can no longer fire and
      # `InspectionBuffer.feed/2` has become a no-op that no longer accounts
      # size — so `:over_cap` can never trip again. If we kept the
      # `true -> state` "keep accumulating" branch for `:over_time` /
      # `:encoding_unsupported`, `deferred_data` would grow unbounded for the
      # rest of the (still window-credited) request body. Flushing here stops
      # the accumulation for all three, mirroring the over-cap precedence over
      # end_stream (so the mid-stream early-flush path runs even when the
      # final DATA frame both crosses the terminal state and carries
      # end_stream).
      new_buffer.state in [:over_cap, :over_time, :encoding_unsupported] ->
        flush_deferred_overcap(state, sid, end_stream?)

      end_stream? ->
        dispatch_deferred_end_stream(state, sid)

      true ->
        state
    end
  end

  # Mid-stream over-cap dispatch. The decoded request body has exceeded
  # the inspection cap — body matchers can't fire. We open upstream,
  # flush the buffered DATA, finalize the InspectionBuffer for
  # `:skipped` telemetry, and emit `:phase_b :over_cap_dispatched` with
  # outcome `:flush`.
  #
  # No mock is served here, not even one that matches on the head alone:
  # the request body is still arriving, and the stream goes to the upstream.
  # Only a body whose DECODED size passes the cap gets here, since a declared
  # length over the cap is never deferred.
  #
  # A stream held for the pipelines (`body_match: :pipelines`) has had none applied
  # yet: they are applied here with body conditions failing, and the stream
  # goes to the target they leave. No test is matched, as above.
  # A body held for the steps that crossed a refusing hold is answered in
  # place of the held stream (`refused_held_stream/4`); the body still
  # coming goes nowhere. So is one whose request steps fail or answer
  # without the body (`unheld_held_stream/4`: a Validate step fails rather
  # than letting the body through unchecked). Otherwise the held bytes are
  # flushed upstream and the rest streams.
  defp flush_deferred_overcap(state, sid, end_stream?) do
    with {:ok, %{deferred?: true, body_match: :transform} = entry} <-
           Map.fetch(state.streams, sid),
         nil <- Map.get(entry, :skip_reason),
         {:answered, state} <- refused_held_stream(state, sid, entry, request_hold(state, sid)) do
      state
    else
      {:go, state} -> do_flush_deferred_overcap(state, sid, end_stream?, :refused)
      _ -> do_flush_deferred_overcap(state, sid, end_stream?, :unheld)
    end
  end

  # A held body that crossed a refusing hold: the request steps run without
  # it (`BodyRewrite.refused/5`). A stop (On error's answer or the 413) is
  # served in place of the held stream; none means it goes on as it came,
  # with the refused outcomes recorded (`{:go, state}`).
  defp refused_held_stream(state, sid, entry, %{over_limit: :refuse} = hold) do
    pipelines = request_transformations(state, sid)
    content_type = h2_header_value(entry.deferred_headers, "content-type")

    {:unchanged, outcomes, exchange} =
      BodyRewrite.refused(pipelines, :request, hold, content_type, pending_exchange(state, sid))

    state =
      state
      |> record_request_body_outcome(sid, {:unchanged, outcomes})
      |> put_pending_exchange(sid, exchange)

    case PipelineHook.stop(exchange) do
      nil ->
        {:go, state}

      stop ->
        _ = release_buffer(entry.inspection_buffer)
        {:answered, serve_held_answer(state, sid, entry.deferred_headers, stop)}
    end
  end

  defp refused_held_stream(_state, _sid, _entry, _hold), do: :bypass

  # `steps`: `:refused` when the request steps ran already
  # (`refused_held_stream/4`), `:unheld` when they run here.
  defp do_flush_deferred_overcap(state, sid, end_stream?, steps) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{deferred?: true} = entry} ->
        HeldBytesBudget.release(Map.get(entry, :request_held_claim))

        # Held for a pipeline's body transformation: the body is forwarded as it
        # came, and the pipeline execution says why; a step that requires
        # the body (Validate) fails instead (`unheld_held_stream/4`).
        {state, entry, reason} =
          case entry.body_match do
            :pipelines ->
              {state, entry} = apply_pipelines_to_held_stream(state, sid, entry, :unavailable)
              {state, entry, Unheld.matching_cap(:request)}

            :transform when steps == :refused ->
              {state, entry, nil}

            :transform ->
              reason =
                Map.get(entry, :skip_reason) ||
                  Unheld.over_hold(request_hold(state, sid), :request)

              {state, entry, reason}

            _ ->
              {state, entry, nil}
          end

        case unheld_held_stream(state, sid, entry, reason) do
          {:answered, state} -> state
          {:go, state} -> flush_overcap_upstream(state, sid, entry, end_stream?)
        end

      _ ->
        state
    end
  end

  # The request steps of a held stream that goes on without its body
  # (`reason`; nil for a stream held for matching alone): skipped, unless a
  # step requires the body (Validate) or answers or fails wherever the walk
  # reaches it (`BodyRewrite.unheld/5`), as the H1 door does for a body over
  # its hold. A stop is served in place of the held stream; the body still
  # coming goes nowhere.
  defp unheld_held_stream(state, _sid, _entry, nil), do: {:go, state}

  defp unheld_held_stream(state, sid, entry, reason) do
    headers = entry.deferred_headers

    case request_transformations(state, sid) do
      [] ->
        {:go, state}

      pipelines ->
        content_type = h2_header_value(headers, "content-type")

        case BodyRewrite.unheld(
               pipelines,
               :request,
               reason,
               content_type,
               pending_exchange(state, sid)
             ) do
          {:skip, reason} ->
            {:go, skip_request_body_rewrite(state, sid, headers, reason)}

          {:unchanged, outcomes, exchange} ->
            state =
              state
              |> record_request_body_outcome(sid, {:unchanged, outcomes})
              |> put_pending_exchange(sid, exchange)

            case PipelineHook.stop(exchange) do
              nil ->
                {:go, state}

              stop ->
                _ = release_buffer(entry.inspection_buffer)
                {:answered, serve_held_answer(state, sid, headers, stop)}
            end
        end
    end
  end

  defp flush_overcap_upstream(state, sid, entry, end_stream?) do
    emit_phase_b_over_cap_dispatched(state, sid, :flush)
    if entry.inspection_buffer, do: _ = InspectionBuffer.complete(entry.inspection_buffer)

    buffered = held_prefix(entry)
    state = %{state | streams: Map.delete(state.streams, sid)}
    state = %{state | streams_total: state.streams_total - 1}
    state = open_held_upstream_stream(state, sid, entry.deferred_headers)
    flush_overcap_body(state, sid, buffered, end_stream?)
  end

  # What was held before the stream went over the hold: the spool's body
  # (a binary, or a file that `flush_overcap_body/4` uploads paced, never
  # read whole: a refusing pipeline's steps may let a body over a large
  # limit go on) or the DATA kept in memory.
  defp held_prefix(%{spool: %BodySpool{} = spool}) do
    case BodySpool.to_body(spool) do
      {:ok, {:inline, bytes}} -> bytes
      {:ok, {:file, _path, _size} = body} -> body
      {:error, :spool_failed} -> <<>>
    end
  end

  defp held_prefix(entry), do: IO.iodata_to_binary(Enum.reverse(entry.deferred_data))

  defp release_buffer(nil), do: :ok
  defp release_buffer(buffer), do: InspectionBuffer.release(buffer)

  # Flush the over-cap buffered prefix to the opened upstream stream (holder or
  # bridge), then record the captured body bytes. A spooled prefix goes as a
  # paced upload that the live DATA follows (`start_upload/6`); its file is
  # the stream's, released with it.
  defp flush_overcap_body(state, sid, {:file, _path, size} = body, end_stream?) do
    case Map.fetch(state.streams, sid) do
      {:ok, entry} ->
        sink =
          case entry do
            %{handle: handle} when not is_nil(handle) -> {:holder, handle}
            %{bridge_translator: translator} when not is_nil(translator) -> {:bridge, translator}
            _ -> nil
          end

        flush_overcap_upload(state, sid, sink, body, size, end_stream?)

      :error ->
        release_if_file(body)
        state
    end
  end

  defp flush_overcap_body(state, sid, buffered, end_stream?) do
    send_es? = end_stream? or byte_size(buffered) == 0

    case Map.fetch(state.streams, sid) do
      {:ok, %{handle: handle}} when not is_nil(handle) ->
        # Send the buffered body (or an empty END_STREAM so the upstream
        # finalises its half). Async forward — a holder-side overflow
        # surfaces as a {:send_error, _} event handled in
        # `dispatch_to_inbound/3`.
        if byte_size(buffered) > 0 or end_stream? do
          :ok = H2ConnectionHolder.send_data_async(handle, buffered, send_es?)
        end

        # The prefix was credited on receipt, while it sat in the inspection
        # buffer; the holder's `{:data_sent, _}` for it must release nothing.
        state =
          update_stream_entry(state, sid, &Map.put(&1, :precredited_bytes, byte_size(buffered)))

        # Default (call-time) upload stamp is fine here: the body usually
        # continues past the cap, and each live DATA capture overwrites the
        # stamp with its accurate arrival time. Only a body that ENDS exactly
        # at the cap crossing keeps this one, off by the upstream open above.
        update_stream_rec(state, sid, fn rec ->
          Recording.capture_request_data(rec, buffered)
        end)

      {:ok, %{bridge_translator: translator}} when not is_nil(translator) ->
        # H2->H1 bridge dispatch: the buffered prefix must reach the
        # translator too, or the upstream H1 request body is truncated (the
        # deferred bytes are silently dropped). Mirrors the live-DATA bridge
        # feed in `handle_inbound_frame({:data, ...})`. Without this, a
        # tenant with body inspection + H1-only upstream (bridge auto-
        # engages) sends a corrupted body whenever the request crosses the
        # inspection cap; with end_stream already true the translator would
        # never receive end-of-body and idle until its recv timeout.
        if byte_size(buffered) > 0 or end_stream? do
          H2ToH1Translator.feed_body(translator, buffered, send_es?)
        end

        update_stream_rec(state, sid, fn rec ->
          Recording.capture_request_data(rec, buffered)
        end)

      _ ->
        state
    end
  end

  defp flush_overcap_upload(state, _sid, nil, body, _size, _end_stream?) do
    release_if_file(body)
    state
  end

  defp flush_overcap_upload(state, sid, sink, body, size, end_stream?) do
    # As for a prefix sent whole: credited on receipt, so the holder's
    # `{:data_sent, _}` for it releases nothing.
    state =
      case sink do
        {:holder, _handle} ->
          update_stream_entry(state, sid, &Map.put(&1, :precredited_bytes, size))

        {:bridge, _translator} ->
          state
      end

    state
    |> put_held_bodies(sid, [body])
    |> update_stream_rec(sid, fn rec ->
      body |> Body.stream() |> Enum.reduce(rec, &Recording.capture_request_data(&2, &1))
    end)
    |> start_upload(sid, sink, body, nil, end_stream?)
  end

  defp emit_phase_b_over_cap_dispatched(state, sid, outcome) do
    :telemetry.execute(
      [:alternera, :streaming, :phase_b, :over_cap_dispatched],
      %{system_time: System.system_time()},
      %{
        tenant_id: state.tenant_id,
        inbound_stream_id: sid,
        outcome: outcome
      }
    )
  end

  # Orderly-exit reasons we drain quietly when a linked process dies:
  # `:normal` is the post-completion exit shape for `H2ToH1Translator`
  # after the bridged exchange finishes; `:shutdown` / `{:shutdown, _}`
  # is the OTP convention for supervisor stops.
  defp orderly_exit?(:normal), do: true
  defp orderly_exit?(:shutdown), do: true
  defp orderly_exit?({:shutdown, _}), do: true
  defp orderly_exit?(_), do: false

  # Forcibly tear down a bridge translator. The codec traps exits and the
  # link stays in place, so the kill delivers as an `{:EXIT, pid, :killed}`
  # message to our mailbox; the `dying_translators` drain in `loop/1`
  # consumes it (membership is checked before the exit reason, so `:killed`
  # never reaches the re-raise clause). Unlinking first would suppress the
  # EXIT entirely — the pid would then sit in `dying_translators` for the
  # connection lifetime.
  defp kill_bridge_translator(%{pid: pid}) when is_pid(pid) do
    if Process.alive?(pid) do
      Process.exit(pid, :kill)
    end

    :ok
  end

  defp kill_bridge_translator(_), do: :ok

  ## ── stream open ────────────────────────────────────────────────────────

  # NOTE (2026-07-10 review follow-up): per-connection enforcement of
  # `advertised_max_streams` was implemented here (count claimed entries,
  # refuse beyond the advertised value with a 10s reduction-grace window)
  # to close the promise-sum bypass — a non-compliant client piling all of
  # its N connections' promised streams onto one socket. It was REVERTED
  # the same day: even with the transition grace it refused tens of
  # thousands of streams from the COMPLIANT load-test client at Overload
  # (claimed-entry counts diverge from the client's own open-stream view
  # under bridge timing in a way that needs proper analysis first). The
  # bypass remains a documented open finding; any retry needs an
  # accounting that provably matches the client's view of open streams.
  #
  # DECIDED 2026-08-24 (operator call, conformance arc): leave it unenforced
  # and WAIVE the h2spec case that measures it (`http2/5.1.2/1`, at both
  # doors — see `@waived_cases` in `Conformance.H2specRunner` and N5 in
  # docs/CONFORMANCE_FINDINGS.md). Rejected on the way: "stop advertising
  # the setting so h2spec skips the case" — h2spec does skip it when the
  # value is absent, but the advertised value is not decoration. It is the
  # cooperative signal `apply_stream_budget_update/2` broadcasts when the
  # AIMD budget tightens, and H2 clients pace new streams on it; the
  # load-test client waits for it before bursting precisely because not
  # having it once produced a 20k-instant-stream REFUSED_STREAM storm
  # (see `load_test/support/http2_client.exs` `process_initial_settings/1`).
  # Removing it to satisfy a test would have traded a real throttle for a
  # green tick.
  #
  # ⚠️ THIS IS EXPECTED TO BE REVISITED, not settled for ever. Reopen it if
  # the promise-sum bypass is ever exploited, or when someone can do the
  # accounting properly: count the CLIENT's view — +1 when a HEADERS opens a
  # stream, -1 when it ends (our END_STREAM, or either side's RST_STREAM) —
  # rather than claimed entries, whose lifetime does not line up with a
  # stream's, especially across the H2→H1 bridge. It is hot-path code, so it
  # cannot ship without an Overload `http2` load run on BOTH payload sizes;
  # and if that run shows refusals, the proxy is what gets fixed, never the
  # load-test client.
  defp open_upstream_stream(state, inbound_sid, decoded_headers, end_stream?) do
    # FR-016a: claim a per-tenant StreamBudget slot before allocating
    # any upstream resources. On exhaustion, RST the inbound stream
    # with REFUSED_STREAM — RFC 7540 §8.1.4 says clients SHOULD retry
    # on a fresh stream. Per-tenant adaptive limiting protects the
    # proxy under sustained load.
    case StreamBudget.claim_stream(state.tenant_id) do
      :ok ->
        do_open_upstream_stream(
          state,
          inbound_sid,
          decoded_headers,
          end_stream?,
          _claimed? = true
        )

      {:error, :budget_exhausted} ->
        Logger.debug(
          "[H2HolderCodec] StreamBudget exhausted for tenant=#{inspect(state.tenant_id)}"
        )

        state = count_refusal(state, "budget")
        state = send_inbound_rst(state, inbound_sid, @h2_refused_stream)
        drop_pending_meta(state, inbound_sid)
    end
  end

  # Opens the upstream stream of a stream that was held for its body. The
  # slot was claimed when the stream was held (`hold_stream/5`) and is
  # carried over, not claimed a second time. HEADERS only: the buffered body
  # follows.
  #
  # Its body goes from the hold, not the hot path, so a 401 to it is not
  # renewed for: only a stream opened for live forwarding keeps its body
  # (`renewal_for/4`).
  defp open_held_upstream_stream(state, inbound_sid, decoded_headers) do
    state
    |> do_open_upstream_stream(inbound_sid, decoded_headers, false, _claimed? = true)
    |> update_stream_entry(inbound_sid, &unreplayable/1)
  end

  defp do_open_upstream_stream(state, inbound_sid, decoded_headers, end_stream?, claimed?) do
    # The forward door's target conventions (an absolute URI in `:path`, the
    # connection's host override) were folded into `:authority` before the
    # rules ran (`resolve_forward_target/2`), so the dial reads `:authority`
    # as the rules left it.
    case dial_target(state, inbound_sid, decoded_headers) do
      {:ok, host, port, scheme} ->
        # Reverse mode: apply forwarded-header injection + Host/:authority
        # policy toward the upstream ONCE here, so both downstream dispatch
        # paths see the same header list — the H2→H2 holder re-encodes the
        # (possibly rewritten) `:authority`, and the H2→H1 bridge
        # synthesizes its H1 `Host` from that same `:authority`
        # (`HeaderTranslator.h2_to_h1/2`), which is exactly how the
        # `host_header_policy` must reach the bridge. No-op when
        # `state.reverse` is nil.
        decoded_headers =
          decoded_headers
          |> apply_reverse_request_headers(state)
          |> apply_reverse_trace_headers(state, pending_meta_for(state, inbound_sid))
          |> put_reverse_correlation_id(state, pending_meta_for(state, inbound_sid))
          |> apply_reverse_hops(state, pending_meta_for(state, inbound_sid))

        # The upstream's wait in a reverse site's `Server-Timing` runs from here.
        state = note_upstream_sent(state, inbound_sid)

        # Two outbound atoms in play:
        #
        #   * `h1_atom` (`:http1`/`:https1`) — what the wire would speak
        #     if the H2→H1 bridge engages. Also drives the `:explicit`
        #     bridge-key lookup in `explicit_cross_protocol_allowed?`
        #     (which names pairs like `:h2c_http1`).
        #   * `h2_atom` (`:h2`/`:h2c`) — what the wire speaks when the
        #     holder fires (proxy speaks H2 to upstream).
        #
        # The policy check has to use the atom that matches what the
        # downstream dispatch will actually put on the wire:
        #
        #   * Bridge will fire (operator opted in, explicit cross-protocol
        #     rule, or tenant has no H2 outbound) → check `h1_atom`.
        #   * Tenant has BOTH H1 and H2 outbound allowed → check `h1_atom`
        #     too, because that's where cross-protocol bridge policies
        #     (`:same_only`, `:upgrade_only`, `:explicit` with cross keys)
        #     express their refusals. Operators using those modes want a
        #     clean 403 when a (h2-in, h1-out) attempt would violate
        #     policy — regardless of whether the holder could ALSO serve
        #     the request via h2-out.
        #   * Tenant has only H2 outbound (no H1 in allowed) → only the
        #     holder path is viable; check `h2_atom`. This is the case
        #     that the 2de83de4 hardcoded-H1 check got wrong (it refused
        #     h2c-only tenants with `:protocol_not_allowed`).
        {h1_atom, policy_atom} = resolve_h2_policy_atom(state, scheme)

        case check_h2_outbound_policy(state, policy_atom) do
          :ok ->
            dispatch_to_bridge_or_holder(
              state,
              inbound_sid,
              decoded_headers,
              end_stream?,
              claimed?,
              host,
              port,
              scheme,
              h1_atom
            )

          {:error, reason} ->
            refuse_h2_bridge_policy(
              state,
              inbound_sid,
              decoded_headers,
              host,
              port,
              scheme,
              policy_atom,
              reason,
              claimed?
            )
        end

      {:error, :no_upstream} ->
        if claimed?, do: StreamBudget.release_stream(state.tenant_id)
        refuse_no_upstream(state, inbound_sid, decoded_headers, end_stream?)

      {:refuse, {reason, text}} ->
        if claimed?, do: StreamBudget.release_stream(state.tenant_id)

        refuse_locally(
          state,
          inbound_sid,
          decoded_headers,
          end_stream?,
          {502, text <> "\n", reason}
        )

      {:error, reason} ->
        Logger.warning("[H2HolderCodec] open_upstream_stream failed: #{inspect(reason)}")
        if claimed?, do: StreamBudget.release_stream(state.tenant_id)
        state = count_refusal_if_refused(state, reason)
        state = send_inbound_rst(state, inbound_sid, h2_internal_error_for(reason))
        drop_pending_meta(state, inbound_sid)
    end
  end

  # The target, when the stream may go there: a simulated one goes only where
  # its run allows (`Simulated.dial/5`). Its place in the host's rate was kept
  # by the task that decided it; without one (the target changed since) a
  # reached rate refuses it, for this loop does not wait.
  defp dial_target(state, sid, headers) do
    with {:ok, host, port, _scheme} = target <- upstream_target(state, sid, headers) do
      method = find_pseudo(headers, ":method")
      record_id = stream_record_id(state, sid)

      case Simulated.dial(stream_auth_info(state, sid), method, host, port, record_id) do
        :ok -> target
        {:hold, _ms} -> {:refuse, Simulated.rate_refusal(host)}
        {:refuse, _refusal} = refused -> refused
      end
    end
  end

  # The head as it goes to the upstream: the secret references the pipeline
  # steps left in it resolved (`Pipelines.WireSecrets`), after the recording
  # takes the head as the steps left it. One that cannot be resolved is
  # logged here, naming no value, and the caller answers it with a 502
  # (`refuse_secret_reference/7`).
  defp wire_request_headers(state, sid, decoded_headers) do
    case PipelineHook.resolve_headers(
           decoded_headers,
           PipelineHook.secret_owner(state.tenant_id, stream_auth_info(state, sid)),
           stream_secret_token(state, sid)
         ) do
      {:ok, headers} ->
        {:ok, headers}

      {:error, reason} ->
        Logger.error("[H2HolderCodec] secret reference in the request head: #{reason}")
        {:error, {:secret_reference, reason}}
    end
  end

  # Pick the outbound protocol atom the policy check must use — the one that
  # matches what the downstream dispatch will actually put on the wire.
  #
  #   * `h1_atom` (`:http1`/`:https1`) — what the wire would speak if the
  #     H2→H1 bridge engages. Also drives the `:explicit` bridge-key lookup
  #     in `explicit_cross_protocol_allowed?` (which names pairs like
  #     `:h2c_http1`).
  #   * `h2_atom` (`:h2`/`:h2c`) — what the wire speaks when the holder fires
  #     (proxy speaks H2 to upstream).
  #
  # Bridge will fire (operator opted in, explicit cross-protocol rule, or
  # tenant has no H2 outbound) → check `h1_atom`. Tenant has BOTH H1 and H2
  # outbound allowed → check `h1_atom` too, because that's where
  # cross-protocol bridge policies express their refusals. Tenant has only H2
  # outbound → only the holder path is viable; check `h2_atom`. Returns
  # `{h1_atom, policy_atom}`.
  defp resolve_h2_policy_atom(state, scheme) do
    h1_atom = h1_outbound_atom_for(scheme)
    h2_atom = h2_outbound_atom_for(scheme)
    inbound_atom = if scheme == :https, do: :h2, else: :h2c

    bridge_setting = bridge_h2_to_h1_setting(state.tenant_id)

    bridge_will_fire? =
      bridge_setting == :force_on or
        (bridge_setting != :disabled and
           (reverse_plaintext_upstream?(state, scheme) or
              explicit_cross_protocol_allowed?(state.tenant_id, inbound_atom, h1_atom) or
              h2_outbound_disallowed?(state.tenant_id)))

    policy_atom =
      cond do
        bridge_will_fire? -> h1_atom
        h1_in_allowed_outbound?(state.tenant_id, h1_atom) -> h1_atom
        true -> h2_atom
      end

    {h1_atom, policy_atom}
  end

  # BridgePolicy already logged. The default refusal is the status and body
  # every door answers (`BridgePolicy.refusal_status/0`). FR-013:
  # tenants who opted into :retry_on_h1 still get RST_STREAM(HTTP_1_1_REQUIRED)
  # here — the action is honored on the policy-refusal path, not only on the
  # :disabled kill-switch.
  defp refuse_h2_bridge_policy(
         state,
         inbound_sid,
         decoded_headers,
         host,
         port,
         scheme,
         policy_atom,
         reason,
         claimed?
       ) do
    :telemetry.execute(
      [:alternera, :streaming, :bridge, :refused],
      %{system_time: System.system_time()},
      %{
        tenant_id: state.tenant_id,
        inbound_stream_id: inbound_sid,
        bridge_key: BridgePolicy.bridge_key("HTTP/2", policy_atom),
        reason: reason,
        source: :h2_holder_codec
      }
    )

    if claimed?, do: StreamBudget.release_stream(state.tenant_id)

    send_bridge_refused_by_action(state, inbound_sid, %{
      decoded_headers: decoded_headers,
      host: host,
      port: port,
      scheme: scheme,
      upstream_protocol: upstream_protocol_for(policy_atom),
      error_status: BridgePolicy.refusal_status(),
      termination: BridgePolicy.refusal_termination(),
      error_body: refused_body(reason)
    })
  end

  defp h1_outbound_atom_for(:https), do: :https1
  defp h1_outbound_atom_for(_), do: :http1

  defp h2_outbound_atom_for(:https), do: :h2
  defp h2_outbound_atom_for(_), do: :h2c

  # True when the tenant's allowed_outbound_protocols includes the H1
  # outbound atom for this request's scheme. Used to decide whether to
  # gate cross-protocol bridge policies on the H1 atom (when h1 is in
  # allowed, the operator expects policies like `:same_only` to refuse
  # h2→h1 attempts at the proxy edge even when the holder COULD speak
  # h2→h2).
  defp h1_in_allowed_outbound?(nil, _h1_atom), do: false

  defp h1_in_allowed_outbound?(tenant_id, h1_atom) when is_binary(tenant_id) do
    allowed = Alternera.Settings.get_allowed_outbound_protocols(tenant_id)
    h1_atom in allowed
  rescue
    e ->
      Logger.error(
        "[H2HolderCodec] h1_in_allowed_outbound? settings lookup failed " <>
          "(tenant=#{tenant_id}): #{Exception.message(e)}"
      )

      false
  end

  defp dispatch_to_bridge_or_holder(
         state,
         inbound_sid,
         decoded_headers,
         end_stream?,
         claimed?,
         host,
         port,
         scheme,
         outbound_atom
       ) do
    inbound_atom = if scheme == :https, do: :h2, else: :h2c
    bridge_setting = bridge_h2_to_h1_setting(state.tenant_id)

    cond do
      # T110: :disabled → treat protocol mismatch as bridge refusal — but ONLY
      # when the bridge would actually be the selected path (same auto-engage
      # conditions as the clauses below: explicit cross-protocol opt-in, or no
      # H2 outbound allowed). When the H2→H2 holder path is viable, `:disabled`
      # must NOT refuse the stream — it falls through to the holder exactly
      # like `:auto` does when no bridge condition holds. (A bare
      # `bridge_setting == :disabled` here refused ALL inbound H2 streams.)
      bridge_setting == :disabled and
          bridge_auto_engages?(state, inbound_sid, scheme, inbound_atom, outbound_atom) ->
        :telemetry.execute(
          [:alternera, :streaming, :bridge, :refused],
          %{system_time: System.system_time()},
          %{
            tenant_id: state.tenant_id,
            inbound_stream_id: inbound_sid,
            bridge_key: BridgePolicy.bridge_key("HTTP/2", outbound_atom),
            reason: :bridge_not_allowed,
            source: :tenant_flag,
            setting_source: :tenant_flag
          }
        )

        if claimed?, do: StreamBudget.release_stream(state.tenant_id)

        send_bridge_refused_by_action(state, inbound_sid, %{
          decoded_headers: decoded_headers,
          host: host,
          port: port,
          scheme: scheme,
          upstream_protocol: upstream_protocol_for(outbound_atom),
          error_status: BridgePolicy.refusal_status(),
          termination: BridgePolicy.refusal_termination(),
          error_body: refused_body(:bridge_not_allowed)
        })

      # T110: :force_on → always bridge regardless of auto-engage conditions.
      bridge_setting == :force_on ->
        :telemetry.execute(
          [:alternera, :streaming, :bridge, :decided],
          %{system_time: System.system_time()},
          %{
            tenant_id: state.tenant_id,
            inbound_stream_id: inbound_sid,
            bridge_key: BridgePolicy.bridge_key("HTTP/2", outbound_atom),
            decision: :allowed,
            setting_source: :tenant_flag
          }
        )

        open_bridged_h2_to_h1_stream(
          state,
          inbound_sid,
          decoded_headers,
          end_stream?,
          claimed?,
          host,
          port,
          scheme
        )

      # Any auto-engage condition (see bridge_auto_engages?/5) → bridge.
      bridge_auto_engages?(state, inbound_sid, scheme, inbound_atom, outbound_atom) ->
        open_bridged_h2_to_h1_stream(
          state,
          inbound_sid,
          decoded_headers,
          end_stream?,
          claimed?,
          host,
          port,
          scheme
        )

      true ->
        do_open_holder_stream(
          state,
          inbound_sid,
          decoded_headers,
          end_stream?,
          claimed?,
          host,
          port,
          scheme
        )
    end
  end

  # The H2→H1 bridge auto-engages (under `:auto`, and defines when
  # `:disabled` refuses rather than falling through to the holder) when any
  # of these hold:
  #
  #   * Feature 026 (FR-022): reverse-proxy site with a plaintext (http)
  #     upstream. A cleartext dial has no ALPN, and origins behind a
  #     reverse proxy overwhelmingly speak HTTP/1.1 — the holder's h2c
  #     prior-knowledge preface against an H1-only origin would hang the
  #     SETTINGS exchange and surface a 502. The bridge still runs
  #     `BridgePolicy.check_outbound_policy` inside. An https site upstream
  #     keeps the holder path: its ALPN fallback already bridges H1-only
  #     TLS origins.
  #   * When `:explicit` bridge policy names an H2→H1 wire pair, the
  #     operator IS asking for the bridge — auto-engage the translator
  #     rather than letting the holder try (and fail) to speak H2 to an
  #     HTTP/1.1 upstream. Same-protocol pairs (h2_h2c/h2c_h2c) still take
  #     the holder path.
  #   * When the tenant's allowed_outbound_protocols has NO H2 variant,
  #     the holder would fail trying to speak H2 to an H1 upstream.
  #     PathSelector accepts the H2 inbound connection (so requests with
  #     mocks/rules can be served and so we can return clean answers on policy
  #     refusal); the bridge is the only viable serving path here.
  #
  # A matched rule's `protocol_preference` override decides ahead of those:
  # `http1` engages the bridge (BridgePolicy inside it still refuses an H1
  # atom the tenant's outbound set lacks), `http2` keeps the holder path
  # even for a plaintext reverse upstream or an explicit cross-protocol
  # policy, except when the outbound set has no H2 variant at all — an
  # override never enables a protocol the tenant forbids.
  defp bridge_auto_engages?(state, inbound_sid, scheme, inbound_atom, outbound_atom) do
    case stream_override(state, inbound_sid, :protocol_preference) do
      :http1 ->
        true

      :http2 ->
        h2_outbound_disallowed?(state.tenant_id)

      nil ->
        reverse_plaintext_upstream?(state, scheme) or
          explicit_cross_protocol_allowed?(state.tenant_id, inbound_atom, outbound_atom) or
          h2_outbound_disallowed?(state.tenant_id)
    end
  end

  # Skip enforcement when we have no tenant context.
  # Bridge-policy defaults sourced from tenant settings. With no tenant
  # context we stay permissive — matches `check_h2_outbound_policy/2`'s
  # `tenant_id: nil -> :ok` bypass.
  defp tenant_bridge_policy_defaults(nil) do
    %{
      allowed_outbound_protocols_set: MapSet.new([:http1, :https1, :h2c, :h2]),
      protocol_bridging: :any,
      allowed_protocol_bridges: []
    }
  end

  defp tenant_bridge_policy_defaults(tenant_id) do
    %{
      allowed_outbound_protocols_set:
        Alternera.Settings.get_allowed_outbound_protocols_set(tenant_id),
      protocol_bridging: Alternera.Settings.get_protocol_bridging(tenant_id),
      allowed_protocol_bridges: Alternera.Settings.get_allowed_protocol_bridges(tenant_id)
    }
  end

  defp check_h2_outbound_policy(%{tenant_id: nil}, _outbound), do: :ok

  defp check_h2_outbound_policy(state, outbound_atom) do
    opts = [
      allowed_outbound_protocols_set:
        Alternera.Settings.get_allowed_outbound_protocols_set(state.tenant_id),
      inbound_protocol: "HTTP/2",
      protocol_bridging: Alternera.Settings.get_protocol_bridging(state.tenant_id),
      allowed_protocol_bridges: Alternera.Settings.get_allowed_protocol_bridges(state.tenant_id)
    ]

    BridgePolicy.check_outbound_policy(outbound_atom, opts, state.tenant_id)
  end

  # Feature 026: true when this connection is a reverse-proxy ingress and
  # the pinned site's fixed upstream is plaintext (`:http`). Drives the
  # bridge auto-engage (see the dispatch clause) and, symmetrically, the
  # `:disabled` refusal + `resolve_h2_policy_atom`'s `bridge_will_fire?`
  # so policy checks gate on the atom the wire will actually speak.
  defp reverse_plaintext_upstream?(%{reverse: reverse}, scheme),
    do: is_map(reverse) and scheme == :http

  # True when the tenant's allowed_outbound_protocols contains neither
  # `:h2` nor `:h2c` — i.e., the operator has constrained outbound to
  # HTTP/1.1 only. In that case the H2 holder cannot serve any request
  # (it speaks H2 to upstream), and the bridge is the only viable path.
  defp h2_outbound_disallowed?(nil), do: false

  defp h2_outbound_disallowed?(tenant_id) when is_binary(tenant_id) do
    allowed = Alternera.Settings.get_allowed_outbound_protocols(tenant_id)
    not Enum.any?([:h2, :h2c, :http2, :https2], &(&1 in allowed))
  rescue
    e ->
      Logger.error(
        "[H2HolderCodec] h2_outbound_disallowed? settings lookup failed " <>
          "(tenant=#{tenant_id}): #{Exception.message(e)}"
      )

      false
  end

  defp explicit_cross_protocol_allowed?(nil, _inbound, _outbound), do: false

  defp explicit_cross_protocol_allowed?(tenant_id, inbound, outbound) do
    inbound_v = if inbound in [:h2, :h2c], do: 2, else: 1
    outbound_v = if outbound in [:h2, :h2c], do: 2, else: 1

    cond do
      inbound_v == outbound_v ->
        false

      Alternera.Settings.get_protocol_bridging(tenant_id) != :explicit ->
        false

      true ->
        # Key on OUTBOUND only, to match `BridgePolicy.bridge_key("HTTP/2", _)`
        # and the two persisted/UI keys (`h2c_http1`, `h2_https1`). The inbound
        # h2/h2c distinction is deliberately NOT in the key: the version string
        # `BridgePolicy` keys on is "HTTP/2" for both. Producing `:h2_http1` /
        # `:h2c_https1` here (the inbound-aware names) could never match a stored
        # key, so `bridge_will_fire?` and `check_h2_outbound_policy` disagreed —
        # greenlighting a bridge one check then refusing it in the other.
        key =
          case outbound do
            :http1 -> :h2c_http1
            :https1 -> :h2_https1
            _ -> nil
          end

        key in Alternera.Settings.get_allowed_protocol_bridges(tenant_id)
    end
  end

  # The words every door uses (`BridgePolicy.refusal_body/1`), ended by
  # CRLF like the codec's other synthesized bodies.
  defp refused_body(reason), do: BridgePolicy.refusal_body(reason) <> "\r\n"

  defp do_open_holder_stream(
         state,
         inbound_sid,
         decoded_headers,
         end_stream?,
         claimed?,
         host,
         port,
         scheme
       ) do
    # On the direct H2→H2 holder path the decoded request is HPACK-re-encoded
    # onto a SHARED upstream H2 connection, so a request the upstream considers
    # malformed draws a connection-level error that RSTs every OTHER tenant's
    # in-flight stream on that holder — `connection` and `te` are the ones with
    # teeth. This used to be a forbidden-octet scan only, calling itself "the
    # missing parity guard"; it now runs the SAME validator as the bridge
    # (F22), so both dispatch paths enforce RFC 9113 §8.2 / §8.3 identically.
    # Refuse just this one stream with PROTOCOL_ERROR.
    case HeaderTranslator.validate_request(decoded_headers) do
      {:error, reason} ->
        Logger.warning(
          "[H2HolderCodec] refusing H2→H2 stream #{inbound_sid}: malformed request (#{inspect(reason)})"
        )

        if claimed?, do: StreamBudget.release_stream(state.tenant_id)

        # This stream is refused before promotion into `state.streams`, so the
        # `pending_meta` entry stashed at dispatch is never cleared by
        # `release_stream/2` — drop it here or it leaks one entry per poisoned
        # request on the long-lived, tenant-shared holder connection (parity
        # with the budget-exhausted / target-failure / bridge-refusal RST
        # sites).
        state = send_inbound_rst(state, inbound_sid, @h2_protocol_error)
        drop_pending_meta(state, inbound_sid)

      :ok ->
        open_holder_stream_upstream(
          state,
          inbound_sid,
          decoded_headers,
          end_stream?,
          claimed?,
          host,
          port,
          scheme
        )
    end
  end

  defp open_holder_stream_upstream(
         state,
         inbound_sid,
         decoded_headers,
         end_stream?,
         claimed?,
         host,
         port,
         scheme
       ) do
    # Strip proxy-internal credentials (proxy-authorization /
    # proxy-connection) and the RFC 9113 §8.2.2 connection-specific headers
    # before the request goes upstream on the direct H2→H2 holder path —
    # parity with the H1 pool's scrub and the bridges' hop-by-hop drop.
    # Runs AFTER rule transforms and the absolute-URI rewrite (we're past
    # both here) so transformed headers are scrubbed too. The recording
    # below keeps the UNscrubbed list — it reflects what the client sent.
    with {:ok, upstream_headers} <-
           wire_request_headers(
             state,
             inbound_sid,
             HeaderTranslator.scrub_h2_request_headers(decoded_headers)
           ),
         {:ok, acquire_opts} <-
           holder_acquire_opts(state, host, port, scheme),
         {:ok, holder} <-
           H2ConnectionHolder.acquire(
             state.tenant_id,
             host,
             port,
             scheme,
             acquire_opts
           ),
         {:ok, handle} <-
           H2ConnectionHolder.open_stream(holder, upstream_headers, end_stream?,
             ack_sends: true,
             batch_events: state.read_batching?
           ) do
      state = monitor_holder(state, holder)

      stream_send_window =
        Map.put(state.flow.stream_send, inbound_sid, state.flow.initial_window_size)

      flow = %{state.flow | stream_send: stream_send_window}

      %{
        metadata: metadata,
        spy_info: spy_info,
        original_decoded: original_decoded,
        arrived_at: arrived_at,
        arrived_mono: arrived_mono
      } = pending_meta_for(state, inbound_sid)

      url = recorded_request_url(original_decoded, scheme, host, port, decoded_headers)
      request_content_type = h2_header_value(decoded_headers, "content-type")

      rec =
        Recording.start_stream(
          [
            request_headers: restore_original_pseudos(decoded_headers, original_decoded),
            record_id: recording_id(pending_meta_for(state, inbound_sid)),
            dropped_request_headers: stream_dropped_forwarding(state, inbound_sid),
            trace_id: stream_trace_id(state, inbound_sid),
            url: url,
            on_overflow: holder_overflow_strategy_for(state.tenant_id, url, metadata),
            directives: recording_directives(metadata),
            threshold: BodyStorage.inline_threshold(),
            record_exchange: recording(state),
            tenant_id: state.tenant_id,
            request_content_type: request_content_type,
            # `decoded_headers` passed `HeaderTranslator.validate_request/1`
            # in `do_open_holder_stream/8`, the only caller: every name is
            # lower case, and the recorder takes them as they are.
            request_names_lower?: true,
            # Same anchor the mock path uses: rule evaluation, spy dispatch and
            # acquiring the upstream stream all happen before this call, and
            # measuring from here would silently exclude them from what the
            # client experienced.
            started_at: arrived_at,
            started_mono: arrived_mono
          ] ++ forwarded_target_opts(metadata, scheme, host, port, decoded_headers)
        )

      # Show the request in the monitor now that the stream is open, instead of
      # only when the response completes. `release_stream/3`'s `Recording.emit`
      # replaces this row under the same `record_id`.
      Recording.emit_pending(rec, pending_recording_ctx(state))

      entry =
        arm_body_floor(
          state,
          inbound_sid,
          %{
            handle: handle,
            ref: handle.ref,
            claimed?: claimed?,
            rec: rec,
            metadata: metadata,
            spy_info: spy_info,
            original_decoded: original_decoded,
            outbound_connection_id: Map.get(handle, :outbound_record_id),
            renewal:
              renewal_for(metadata, decoded_headers, upstream_headers, {host, port, scheme}),
            head_timer:
              head_timer(
                state,
                inbound_sid,
                metadata,
                end_stream? or inbound_done?(state, inbound_sid)
              )
          },
          end_stream?
        )

      streams = Map.put(state.streams, inbound_sid, entry)

      stream_by_ref = Map.put(state.stream_by_ref, handle.ref, inbound_sid)

      :telemetry.execute(
        [:alternera, :streaming, :h2_holder_codec, :stream, :open],
        %{system_time: System.system_time()},
        %{
          tenant_id: state.tenant_id,
          inbound_stream_id: inbound_sid,
          upstream_stream_id: handle.upstream_stream_id,
          host: host,
          port: port,
          scheme: scheme
        }
      )

      %{
        state
        | streams: streams,
          stream_by_ref: stream_by_ref,
          flow: flow,
          streams_total: state.streams_total + 1
      }
    else
      {:error, {:secret_reference, reason}} ->
        refuse_secret_reference(
          state,
          inbound_sid,
          decoded_headers,
          {host, port, scheme},
          "HTTP/2",
          reason,
          claimed?
        )

      {:error, reason} ->
        handle_holder_open_failure(
          state,
          inbound_sid,
          decoded_headers,
          end_stream?,
          claimed?,
          {host, port, scheme},
          reason
        )
    end
  end

  defp handle_holder_open_failure(
         state,
         inbound_sid,
         decoded_headers,
         end_stream?,
         claimed?,
         {host, port, scheme},
         reason
       ) do
    # The ALPN fallback engages the bridge, so the tenant's `:disabled`
    # kill-switch applies here too — a `:disabled` stream can only reach
    # this point via the holder path (the dispatch `:disabled` clause
    # refuses every stream for which the bridge would be selected), and
    # it must not bridge through the back door when ALPN says the
    # upstream only speaks HTTP/1.1.
    if (alpn_fallback_eligible?(reason) or exhausted_fallback?(state.tenant_id, reason)) and
         bridge_h2_to_h1_setting(state.tenant_id) != :disabled do
      log_h1_fallback(reason, host, port, h2_limit_name(state, host, port))

      open_bridged_h2_to_h1_stream(
        state,
        inbound_sid,
        decoded_headers,
        end_stream?,
        claimed?,
        host,
        port,
        scheme
      )
    else
      refuse_holder_open(
        state,
        inbound_sid,
        decoded_headers,
        end_stream?,
        claimed?,
        {host, port, scheme},
        reason
      )
    end
  end

  # A fresh ALPN discovery is worth one info line; a cache-served
  # answer (`H2AlpnCache`) would repeat it per request to an
  # H1-only upstream — keep those at debug.
  defp log_h1_fallback(reason, host, port, limit_name) do
    case reason do
      {:alpn_no_h2_cached, cached_reason} ->
        Logger.debug(
          "[H2HolderCodec] upstream known no-h2 (cached #{inspect(cached_reason)}); " <>
            "bridging to H1 for #{host}:#{port}"
        )

      :h2_connections_exhausted ->
        Logger.info(
          "[H2HolderCodec] every HTTP/2 connection to #{host}:#{port} is at " <>
            "#{limit_name} and full; bridging to H1 (http2_fallback_to_http1)"
        )

      _fresh ->
        Logger.info(
          "[H2HolderCodec] upstream did not negotiate h2 (#{inspect(reason)}); " <>
            "falling back to H2→H1 bridge for #{host}:#{port}"
        )
    end
  end

  defp refuse_holder_open(
         state,
         inbound_sid,
         decoded_headers,
         end_stream?,
         claimed?,
         {host, port, scheme},
         reason
       ) do
    Logger.warning("[H2HolderCodec] open_upstream_stream failed: #{inspect(reason)}")
    # The claim was made but never tied to a stream record — release it now.
    if claimed?, do: StreamBudget.release_stream(state.tenant_id)

    # `:no_capacity` / `:goaway` mean WE are refusing the stream (or
    # upstream is shutting down). RFC 7540 REFUSED_STREAM is the
    # correct H2-layer signal — clients may safely retry on a fresh
    # stream. Anything else is "upstream is unreachable", which is a
    # 502 in HTTP semantics; Mint surfaces RST_STREAM as a stream
    # error (no `:status` response), so without this path the client
    # has to time out instead of getting a clean gateway error.
    case reason do
      r when r in [:no_capacity, :goaway, :h2_connections_exhausted] ->
        # Refused before promotion into `state.streams`: rebind so the RST's
        # byte accounting is kept (returning the pre-RST state dropped it),
        # and drop the dispatch-stashed `pending_meta` entry — parity
        # with the other refuse-before-promote sites, else this leaks one
        # full-header entry per refusal on the long-lived inbound connection.
        state = count_refusal(state, to_string(r))
        state = send_inbound_rst(state, inbound_sid, h2_internal_error_for(r))
        drop_pending_meta(state, inbound_sid)

      _ ->
        # Operator visibility — parity with `H1PoolForwarder`'s early-
        # failure paths: emit an `http_exchanges` row for the 502 (the
        # monitor is otherwise blind to upstream-unreachable failures on
        # H2 inbound), and a `certificate_errors` row when the failure
        # was a TLS handshake error (expired/self-signed/unknown-CA).
        maybe_record_upstream_tls_error(state, host, port, reason)

        failure_body = upstream_failure_body(host, port, reason)
        pending = pending_meta_for(state, inbound_sid)
        failure = {failure_type(reason), 502, failure_body, reason}

        answer = fn state, handled ->
          {state, end_stream?} = leave_answer_wait(state, inbound_sid, end_stream?)

          answer_dial_failure(
            state,
            inbound_sid,
            decoded_headers,
            end_stream?,
            {{host, port, scheme}, reason, failure_body},
            handled
          )
        end

        if on_error_to_run?(pending.metadata) do
          state
          |> enter_answer_wait(inbound_sid, decoded_headers, pending)
          |> start_on_error(inbound_sid, pending.metadata, failure, answer, [])
        else
          answer.(state, :none)
        end
    end
  end

  defp on_error_to_run?(%ExchangeMetadata{pipelines: [_ | _]}), do: true
  defp on_error_to_run?(_metadata), do: false

  # While a phase before the answer runs (On error for a dial that failed,
  # the response steps on a mock's or a pipeline's answer), the stream holds
  # an entry with no upstream, as a stream whose decision is pending does
  # (`start_decision/5`): a reset releases it and records the request
  # (`pending_recording/3`), and the request body the client still sends is
  # credited and goes nowhere (`dispatch_inbound_data/4`). The answer goes
  # out as for a stream never promoted, the entry gone. Every caller comes
  # with no entry for the stream (a failed dial made none; a decision, a
  # held stream or a deferred mock dropped theirs first), and the guard
  # keeps it so: an entry replaced here would lose its pending phase.
  defp enter_answer_wait(state, sid, decoded, pending)
       when not is_map_key(state.streams, sid) do
    entry = %{
      handle: nil,
      ref: nil,
      claimed?: false,
      mock_served?: false,
      deferred?: false,
      answer_wait?: true,
      rec: pending_recording(state, pending.original_decoded || decoded, pending),
      metadata: pending.metadata,
      spy_info: nil
    }

    %{state | streams: Map.put(state.streams, sid, entry)}
  end

  # The entry given up for the answer; a request the client ended while On
  # error ran is answered as one that ended with its head (whose
  # END_STREAM leaves the same mark, `mark_inbound_done/3`).
  defp leave_answer_wait(state, sid, end_stream?) do
    {%{state | streams: Map.delete(state.streams, sid)},
     end_stream? or MapSet.member?(state.inbound_done_sids, sid)}
  end

  defp answer_dial_failure(
         state,
         sid,
         decoded,
         end_stream?,
         _failure,
         {:answered, stop, outcomes}
       ) do
    state
    |> put_pending_response_outcomes(sid, outcomes)
    |> serve_pipeline_answer(sid, decoded, end_stream?, stop)
  end

  defp answer_dial_failure(state, sid, decoded, _end_stream?, failure, not_answered) do
    {target, reason, failure_body} = failure

    state
    |> record_pending_handler(sid, not_answered)
    |> refuse_unreachable(sid, decoded, target, reason, failure_body)
  end

  defp refuse_unreachable(
         state,
         inbound_sid,
         decoded_headers,
         {host, port, scheme},
         reason,
         failure_body
       ) do
    emit_bridge_refusal_recording(state, inbound_sid, %{
      scheme: scheme,
      host: host,
      port: port,
      decoded_headers: decoded_headers,
      error_status: 502,
      error_body: failure_body,
      termination: reason,
      # The failed connect was the holder path — it would have
      # spoken H2 to the upstream.
      upstream_protocol: "HTTP/2"
    })

    state = send_bridge_refused(state, inbound_sid, 502, failure_body <> "\r\n")
    # Same refuse-before-promote leak guard as the sibling paths (drop
    # on the post-send state so the updated HPACK/byte accounting survives).
    drop_pending_meta(state, inbound_sid)
  end

  # A secret reference the head holds could not be resolved
  # (`wire_request_headers/3`, which logged it): nothing was sent. Answered
  # at both H2 sites, the holder and the H2→H1 bridge, as the H1 pool
  # answers it (`H1PoolForwarder.secret_reference_failure/5`): a 502 that
  # names the reference, never a value, recorded as the proxy's failure.
  # The upstream was never contacted, so no On error runs.
  defp refuse_secret_reference(
         state,
         inbound_sid,
         decoded_headers,
         {host, port, scheme},
         upstream_protocol,
         reason,
         claimed?
       ) do
    if claimed?, do: StreamBudget.release_stream(state.tenant_id)

    failure_body =
      "Bad gateway - a secret reference in the request could not be resolved: #{reason}"

    emit_bridge_refusal_recording(state, inbound_sid, %{
      scheme: scheme,
      host: host,
      port: port,
      decoded_headers: decoded_headers,
      error_status: 502,
      error_body: failure_body,
      termination: {:secret_reference, reason},
      upstream_protocol: upstream_protocol
    })

    state = send_bridge_refused(state, inbound_sid, 502, failure_body <> "\r\n")
    drop_pending_meta(state, inbound_sid)
  end

  # An upstream failure reaches On error (`Pipelines.Runner.upstream_failure/5`)
  # in a task the loop does not wait for (`start_phase/7`), on the stream
  # entry `sid` has; `continue` is given what it came back with.
  # `type` is `connection`, `tls`, `timeout` or `unavailable`, `status` the
  # status the proxy would answer with. `{:answered, stop, outcomes}` when
  # an On error answered (the stop marked `upstream_failure`, so no On
  # response runs on the answer; the handler's outcomes keyed by pipeline).
  # `{:ran, stop, outcomes}` when an On error ran and did not answer: the
  # caller answers as it would without pipelines and records the stop and
  # the outcomes (`record_handler/3`). Else `:none`, given at once when no
  # matched pipeline has an On error to run.
  # `termination` is the upstream failure: the stop carries it as
  # `upstream_termination`, and `release_stream/3` records it on the row
  # beside the pipeline's answer, however the stream ends.
  defp start_on_error(state, sid, metadata, failure, continue, opts) do
    {type, status, message, termination} = failure

    case metadata do
      %ExchangeMetadata{pipelines: [_ | _] = applied, exchange: exchange} ->
        start_phase(
          state,
          sid,
          exchange,
          on_error_label(exchange),
          on_error_phase(applied, type, message, status, exchange),
          &continue.(&1, on_error_handled(&2, applied, termination)),
          opts
        )

      _no_on_error ->
        continue.(state, :none)
    end
  end

  # On error in a task of its own (`Streaming.PhaseTask`), not waited for
  # (`start_on_error/6`, `after_promotion_failure/6`).
  defp on_error_phase(applied, type, message, status, exchange),
    do: fn -> PipelineHook.upstream_failure(applied, type, message, status, exchange) end

  defp on_error_label(exchange),
    do: "[H2HolderCodec] On error of exchange #{inspect(exchange && Map.get(exchange, :id))}"

  # What On error came back with, as `start_on_error/6` answers it. A
  # handler stopped at a step's timeout answers nothing: the proxy's own
  # answer to the upstream failure stands, as when no handler answers, and
  # the kill is logged (`Pipelines.StepWatchdog`).
  defp on_error_handled({:stopped, _stopped}, _applied, _termination), do: :none

  defp on_error_handled({:ok, {:respond, _answer, handled}}, applied, termination) do
    stop =
      handled.summary
      |> Map.put(:upstream_failure, true)
      |> Map.put(:upstream_termination, termination)

    {:answered, stop, handler_outcomes(applied, handled)}
  end

  defp on_error_handled({:ok, {:none, %{outcomes_by_handler: [_ | _]} = handled}}, applied, _),
    do: {:ran, handled.summary, handler_outcomes(applied, handled)}

  defp on_error_handled({:ok, _none}, _applied, _termination), do: :none

  # An On error that ran and did not answer: its outcomes and the stop on
  # the executions, so the row says it ran (`Recording`'s `on_error`).
  defp record_pending_handler(state, sid, {:ran, stop, outcomes}),
    do: update_pending_metadata(state, sid, &record_handler(&1, stop, outcomes))

  defp record_pending_handler(state, _sid, :none), do: state

  defp record_handler(nil, _stop, _outcomes), do: nil

  defp record_handler(metadata, stop, outcomes) do
    metadata
    |> record_response_outcomes(outcomes)
    |> LocalAnswer.put_recording(stop)
  end

  # FR-097 after promotion: the upstream failed (reset the stream, closed
  # its connection, failed a send, sent a malformed head, or, through the H1
  # bridge, sent no head in time or closed) before the response head went
  # to the client. When the failure is the upstream's (`Termination`
  # classifies it `upstream_aborted`) and a matched pipeline's On error
  # answers, the answer goes out in place of a reset, and the row keeps
  # `termination` beside the pipeline's answer. Otherwise, and always once
  # the head has gone out, `fallback` ends the stream as before.
  #
  # On error runs in a task the loop does not wait for (`start_phase/6`).
  defp after_promotion_failure(state, sid, termination, message, upstream_open?, fallback) do
    with %{} = entry <- Map.get(state.streams, sid),
         false <- Map.get(entry, :head_sent?, false),
         {:upstream_aborted, kind} <- Termination.classify(termination),
         %ExchangeMetadata{pipelines: [_ | _] = applied, exchange: exchange} <-
           Map.get(entry, :metadata) do
      {type, status} = after_promotion_type(kind)
      phase = on_error_phase(applied, type, message, status, exchange)

      start_phase(
        state,
        sid,
        exchange,
        on_error_label(exchange),
        phase,
        fn state, outcome ->
          handled = on_error_handled(outcome, applied, termination)
          promotion_failure_answer(state, sid, kind, handled, upstream_open?, fallback)
        end,
        ends_upstream?: true
      )
    else
      _no_on_error -> fallback.(state)
    end
  end

  defp promotion_failure_answer(state, sid, kind, {:answered, stop, outcomes}, upstream_open?, _) do
    Logger.info(
      "[H2HolderCodec] sid=#{sid}: upstream #{kind} before the response head; On error answers"
    )

    state
    |> update_stream_entry(sid, fn entry ->
      Map.update(entry, :metadata, nil, &record_response_outcomes(&1, outcomes))
    end)
    |> answer_response_stream(sid, nil, stop, upstream_open?)
  end

  defp promotion_failure_answer(state, sid, _kind, {:ran, stop, outcomes}, _open?, fallback) do
    state
    |> update_stream_entry(sid, fn entry ->
      Map.update(entry, :metadata, nil, &record_handler(&1, stop, outcomes))
    end)
    |> fallback.()
  end

  defp promotion_failure_answer(state, _sid, _kind, :none, _upstream_open?, fallback),
    do: fallback.(state)

  defp with_answered_failure(opts, %{pipeline_stop: %{upstream_termination: termination}})
       when not is_nil(termination),
       do: Keyword.put_new(opts, :termination, termination)

  defp with_answered_failure(opts, _stream), do: opts

  defp after_promotion_type(:upstream_timeout), do: {"timeout", 504}
  defp after_promotion_type(:upstream_tls_error), do: {"tls", 502}
  defp after_promotion_type(_kind), do: {"connection", 502}

  # The response head is the client's: nothing can answer in its place now.
  defp mark_head_sent(state, sid),
    do: update_stream_entry(state, sid, &Map.put(&1, :head_sent?, true))

  # Each On error that ran keeps its outcomes on its own pipeline.
  defp handler_outcomes(applied, handled), do: PipelineHook.by_handler(applied, handled)

  defp record_response_outcomes(metadata, outcomes) when outcomes == %{}, do: metadata

  defp record_response_outcomes(metadata, outcomes),
    do:
      ExchangeMetadata.update_pipelines(
        metadata,
        &PipelineHook.record_outcomes(&1, :response, outcomes)
      )

  defp put_pending_response_outcomes(state, sid, outcomes),
    do: update_pending_metadata(state, sid, &record_response_outcomes(&1, outcomes))

  defp update_pending_metadata(state, sid, fun) do
    case pending_meta_for(state, sid) do
      %{metadata: %ExchangeMetadata{} = meta} = entry ->
        entry = %{entry | metadata: fun.(meta)}
        %{state | pending_meta: Map.put(state.pending_meta, sid, entry)}

      _ ->
        state
    end
  end

  # The error type an upstream failure has in On error. The same mapping as
  # `H1PoolForwarder`'s, so a pipeline's On error matches a refusal the same
  # way whichever codec dialed: the SSRF guard's name that does not resolve
  # is `connection`, an address it refused and a self-loop are `blocked`.
  defp failure_type({:tls_connect_failed, _}), do: "tls"
  defp failure_type({:tls_alert, _}), do: "tls"
  defp failure_type({:ssrf_blocked, :dns_resolution_failed}), do: "connection"
  defp failure_type({:ssrf_blocked, _}), do: "blocked"
  defp failure_type({:self_loop, _host, _port}), do: "blocked"
  defp failure_type(:timeout), do: "timeout"
  defp failure_type({:timeout, _}), do: "timeout"
  defp failure_type(_reason), do: "connection"

  # On an upstream that does not speak `h2`, the streaming substrate can
  # still serve the inbound H2 stream by bridging to an outbound H1 worker.
  # Four surface forms, three from TLS and one from cleartext:
  #
  #   * `:alpn_no_h2` — post-handshake check: peer didn't ALPN at all
  #     (`:protocol_not_negotiated`).
  #   * `{:alpn_negotiated_other, _}` — post-handshake check: peer chose
  #     a non-`h2` protocol (typically `"http/1.1"`).
  #   * `{:tls_alert, {:no_application_protocol, _}}` — TLS 1.3 strict
  #     mode: server has ALPN configured for a protocol set that
  #     doesn't include our advertised `h2`, so the handshake itself
  #     aborts before `verify_alpn_h2/2` runs.
  #   * `:h2c_answered_http1` — cleartext (F14): no ALPN exists, so the
  #     connector sent the h2c preface and the origin answered it with an
  #     HTTP/1.x status line (`H2Connector`). Nothing of the request was
  #     sent: the preface is all the origin saw.
  #
  # Any other failure (TCP connect refused, generic TLS handshake error,
  # SETTINGS exchange timeout, bad certificate) means the upstream is
  # unreachable for reasons H1 won't recover from — those keep the
  # RST_STREAM(INTERNAL_ERROR) behaviour.
  defp alpn_fallback_eligible?(:alpn_no_h2), do: true
  defp alpn_fallback_eligible?({:alpn_negotiated_other, _}), do: true
  defp alpn_fallback_eligible?({:tls_alert, {:no_application_protocol, _}}), do: true
  defp alpn_fallback_eligible?(:h2c_answered_http1), do: true
  # H2AlpnCache-served answer: the wrapped reason was one of the above.
  defp alpn_fallback_eligible?({:alpn_no_h2_cached, _}), do: true
  defp alpn_fallback_eligible?(_), do: false

  # The limit an exhausted acquire hit, named for the log: a site's own
  # upstream is capped by the site when it sets one (`H2ConnectionHolder`).
  defp h2_limit_name(state, host, port) do
    with true <- reverse_trusted?(state, host, port),
         site_id when is_binary(site_id) <- Map.get(state.reverse, :site_id),
         n when is_integer(n) <- SiteCache.upstream_http2_connections(site_id) do
      "the site's HTTP/2 connection limit (#{n})"
    else
      _ -> "the tenant's HTTP/2 connections per host"
    end
  end

  # Every HTTP/2 connection to the host is at its limit (the tenant's
  # `http2_max_connections_per_host`, or a site's `upstream_http2_connections`)
  # with no free stream slot. The tenant's
  # `http2_fallback_to_http1` (default true) decides whether the stream is
  # served over an H1 worker instead of refused.
  defp exhausted_fallback?(tenant_id, :h2_connections_exhausted) do
    Alternera.Settings.get_pool_setting(tenant_id, :http2_fallback_to_http1) == true
  end

  defp exhausted_fallback?(_tenant_id, _reason), do: false

  # RFC 7540 §8.1.4: RST_STREAM(REFUSED_STREAM, 0x7) signals "the stream was
  # closed before ANY processing occurred — the request may be safely retried."
  # Reasons where no upstream request was ever sent map here so RFC-compliant
  # clients (browsers, gRPC, http2 libs) retry on a fresh stream instead of
  # treating a transient backpressure/refusal as a permanent INTERNAL_ERROR:
  #   * `:no_capacity` / `:goaway` — WE refused / upstream is shutting down.
  #   * `:pool_full` — the H1 upstream connection-pool checkout timed out under
  #     load; no connection was acquired, so the request never reached upstream
  #     (this is the dominant Overload-scenario shed on the H2→H1 bridge, and
  #     was previously mis-signaled as INTERNAL_ERROR — a non-retryable fault).
  defp h2_internal_error_for(:no_capacity), do: 0x7
  defp h2_internal_error_for(:goaway), do: 0x7
  defp h2_internal_error_for(:pool_full), do: 0x7
  #   * `:h2_connections_exhausted` — the tenant's HTTP/2 connection limit
  #     with no free stream slot and H1 fallback off; nothing was sent.
  defp h2_internal_error_for(:h2_connections_exhausted), do: 0x7

  # RFC 9113 §8.1.1: "Malformed requests or responses that are detected MUST be
  # treated as a stream error of type PROTOCOL_ERROR." These three reasons are
  # the client's fault, not ours, and INTERNAL_ERROR invites a retry that will
  # fail identically:
  #   * `{:malformed_request, _}` — `HeaderTranslator.validate_request_pseudo/1`
  #     refused the pseudo-header set (missing/duplicated/non-origin-form).
  #   * `{:content_length_overflow, declared, sent}` — the client streamed more
  #     DATA than its `content-length` declared (a smuggling primitive on the
  #     pooled H1 leg, refused mid-stream).
  #   * `{:content_length_underflow, declared, sent}` — END_STREAM arrived short
  #     of the declared length.
  defp h2_internal_error_for({:malformed_request, _}), do: @h2_protocol_error
  defp h2_internal_error_for({:content_length_overflow, _, _}), do: @h2_protocol_error
  defp h2_internal_error_for({:content_length_underflow, _, _}), do: @h2_protocol_error
  defp h2_internal_error_for(_), do: @h2_internal_error

  ## ── T025/T026: H2→H1 bridge dispatch ──────────────────────────────────

  # T110: Returns :auto | :force_on | :disabled.
  # :auto preserves legacy auto-engage behaviour (bridge fires only when ALPN/policy says so).
  # :force_on always routes through the H2→H1 translator when protocols mismatch.
  # :disabled refuses the bridge, triggering the bridge_refusal_action path.
  defp bridge_h2_to_h1_setting(tenant_id) do
    Alternera.Settings.get_bridge_setting(tenant_id, :h2_to_h1)
  end

  defp tenant_setting(nil, _key), do: nil

  defp tenant_setting(tenant_id, key) when is_binary(tenant_id) do
    if function_exported?(Alternera.SettingsCache, :get_settings, 1) do
      try do
        Alternera.SettingsCache.get_settings(tenant_id) |> Map.get(key)
      rescue
        e ->
          # A swallowed cache crash degrades the setting to `nil`, which the
          # bridge logic promotes to `:auto` — i.e. an operator's explicit
          # `:disabled` would be silently overridden. Surface it.
          Logger.error(
            "[H2HolderCodec] SettingsCache lookup failed for tenant=#{tenant_id} " <>
              "key=#{inspect(key)} (falling back to default): #{Exception.message(e)}"
          )

          nil
      end
    end
  end

  defp open_bridged_h2_to_h1_stream(
         state,
         inbound_sid,
         decoded_headers,
         end_stream?,
         claimed?,
         host,
         port,
         scheme
       ) do
    # Map scheme → outbound H1 protocol atom.
    outbound_protocol = if scheme == :https, do: :https1, else: :http1

    # Default the bridge policy from the tenant's settings (mirrors
    # `check_h2_outbound_policy/2`), falling back to explicit `state.bridge_opts`
    # overrides when a caller supplied them (e.g. tests). Previously this
    # defaulted to permissive literals, so inbound entry points that don't
    # thread `bridge_opts` — `http2_handler.run_holder_codec/8` and
    # `h2c_upgrade` both pass `[]` — silently bypassed `protocol_bridging` /
    # `allowed_protocol_bridges` and ran in permissive `:any` mode.
    policy_defaults = tenant_bridge_policy_defaults(state.tenant_id)

    bridge_opts = [
      allowed_outbound_protocols_set:
        Keyword.get(
          state.bridge_opts,
          :allowed_outbound_protocols_set,
          policy_defaults.allowed_outbound_protocols_set
        ),
      inbound_protocol: "HTTP/2",
      protocol_bridging:
        Keyword.get(state.bridge_opts, :protocol_bridging, policy_defaults.protocol_bridging),
      allowed_protocol_bridges:
        Keyword.get(
          state.bridge_opts,
          :allowed_protocol_bridges,
          policy_defaults.allowed_protocol_bridges
        )
    ]

    # Enforce the tenant's allowed_outbound_protocols set BEFORE the bridge
    # policy: `check_outbound_policy/3` checks the allowed-set, then chains to
    # `check_bridge_policy/3`. Calling `check_bridge_policy/3` directly here
    # would skip the allowed-set check, letting an H2-only-restricted tenant
    # still open an H1 upstream via the ALPN-fallback bridge (the set is built
    # into `bridge_opts` above but was previously never consulted).
    case BridgePolicy.check_outbound_policy(outbound_protocol, bridge_opts, state.tenant_id) do
      :ok ->
        :telemetry.execute(
          [:alternera, :streaming, :bridge, :decided],
          %{system_time: System.system_time()},
          %{
            tenant_id: state.tenant_id,
            inbound_stream_id: inbound_sid,
            bridge_key: BridgePolicy.bridge_key("HTTP/2", outbound_protocol),
            decision: :allowed
          }
        )

        start_bridge_translator(
          state,
          inbound_sid,
          decoded_headers,
          end_stream?,
          claimed?,
          host,
          port,
          scheme
        )

      {:error, reason} ->
        :telemetry.execute(
          [:alternera, :streaming, :bridge, :refused],
          %{system_time: System.system_time()},
          %{
            tenant_id: state.tenant_id,
            inbound_stream_id: inbound_sid,
            bridge_key: BridgePolicy.bridge_key("HTTP/2", outbound_protocol),
            reason: reason,
            setting_source: :auto_engage
          }
        )

        # FR-012 / T111: refused bridge → action determined by bridge_refusal_action setting.
        if claimed?, do: StreamBudget.release_stream(state.tenant_id)

        send_bridge_refused_by_action(state, inbound_sid, %{
          decoded_headers: decoded_headers,
          host: host,
          port: port,
          scheme: scheme,
          upstream_protocol: upstream_protocol_for(outbound_protocol),
          # The answer every door gives, naming the reason
          # `check_outbound_policy/3` gave: the allowed set refuses before
          # the bridge policy is asked.
          error_status: BridgePolicy.refusal_status(),
          termination: BridgePolicy.refusal_termination(),
          error_body: refused_body(reason)
        })
    end
  end

  defp start_bridge_translator(
         state,
         inbound_sid,
         decoded_headers,
         end_stream?,
         claimed?,
         host,
         port,
         scheme
       ) do
    # The request leaves the proxy through the translator: the secret
    # references the steps left in the head are resolved for it, after the
    # recording below takes the head as the steps left it.
    with {:ok, wire_headers} <- wire_request_headers(state, inbound_sid, decoded_headers),
         {:ok, translator_handle} <-
           H2ToH1Translator.start(
             self(),
             wire_headers,
             {host, port, scheme},
             [tenant_id: state.tenant_id, request_end_stream?: end_stream?] ++
               reverse_trusted_opts(state, host, port) ++
               reverse_site_pool_opts(state, host, port) ++
               [
                 # Honour the tenant's upstream connect timeout (was silently falling
                 # back to the pool's 10s default).
                 connect_timeout_ms:
                   Alternera.Settings.get_pool_setting(
                     state.tenant_id,
                     :upstream_connect_timeout_ms
                   ),
                 # Honour the tenant's read timeout for the translator's per-event idle
                 # guard (was silently using the translator's 30s default), or a
                 # matched rule's `timeout_ms` override for this stream.
                 recv_timeout_ms:
                   stream_override(state, inbound_sid, :timeout_ms) ||
                     Alternera.Settings.get_pool_setting(state.tenant_id, :read_timeout_ms),
                 # Throughput floor on the inbound request body (bytes/sec, 0 = off);
                 # the translator reads the bridged body itself, so it owns the
                 # floor for this stream (see `arm_body_floor/4` for the rest).
                 min_body_rate_bytes_per_sec: state.body_min_rate,
                 # A 401 to an Authorize step's token is renewed for in the
                 # translator (`Proxy.AuthRenewal`); the fetch joins the trace.
                 auth_renewal:
                   AuthRenewal.entry(
                     stream_directives(state, inbound_sid),
                     decoded_headers
                   ),
                 trace_id: stream_trace_id(state, inbound_sid)
               ]
           ) do
      %{
        metadata: metadata,
        spy_info: spy_info,
        original_decoded: original_decoded,
        arrived_at: arrived_at,
        arrived_mono: arrived_mono
      } = pending_meta_for(state, inbound_sid)

      url = recorded_request_url(original_decoded, scheme, host, port, decoded_headers)
      request_content_type = h2_header_value(decoded_headers, "content-type")

      rec =
        Recording.start_stream(
          [
            request_headers: restore_original_pseudos(decoded_headers, original_decoded),
            record_id: recording_id(pending_meta_for(state, inbound_sid)),
            dropped_request_headers: stream_dropped_forwarding(state, inbound_sid),
            trace_id: stream_trace_id(state, inbound_sid),
            url: url,
            on_overflow: holder_overflow_strategy_for(state.tenant_id, url, metadata),
            directives: recording_directives(metadata),
            threshold: BodyStorage.inline_threshold(),
            record_exchange: recording(state),
            tenant_id: state.tenant_id,
            request_content_type: request_content_type,
            # Bridging to an H1 upstream costs a connection acquire on top of
            # rule evaluation; anchor to arrival so a bridged exchange reports
            # the same client-perceived latency an H1 one would.
            started_at: arrived_at,
            started_mono: arrived_mono
          ] ++ forwarded_target_opts(metadata, scheme, host, port, decoded_headers)
        )

      # Pending monitor row, same as the non-bridged arm above.
      Recording.emit_pending(rec, pending_recording_ctx(state))

      entry = %{
        handle: nil,
        ref: translator_handle.ref,
        claimed?: claimed?,
        mock_served?: false,
        bridge_translator: translator_handle,
        # Where the translator dials, for the 502 body a failed dial gets
        # (`refuse_bridge_failure/3`).
        upstream_target: {host, port},
        rec: rec,
        metadata: metadata,
        spy_info: spy_info,
        original_decoded: original_decoded,
        # True once the client's END_STREAM has been seen (here at HEADERS,
        # or later on the final DATA frame). Read by the early-503 path to
        # decide whether an RST_STREAM(NO_ERROR) must follow the response
        # (RFC 7540 §8.1: stop a client that is still uploading).
        inbound_done?: end_stream?
      }

      :telemetry.execute(
        [:alternera, :streaming, :bridge_translator, :exchange, :start],
        %{system_time: System.system_time()},
        %{
          tenant_id: state.tenant_id,
          inbound_stream_id: inbound_sid,
          host: host,
          port: port,
          scheme: scheme
        }
      )

      # Allocate the inbound stream's flow-control send window so
      # `H2FlowControl.consume_send/3` can gate response DATA frames
      # bridged from H1. Mirrors `do_open_holder_stream/8`'s
      # allocation for the holder path.
      stream_send_window =
        Map.put(state.flow.stream_send, inbound_sid, state.flow.initial_window_size)

      flow = %{state.flow | stream_send: stream_send_window}

      %{
        state
        | streams: Map.put(state.streams, inbound_sid, entry),
          stream_by_ref: Map.put(state.stream_by_ref, translator_handle.ref, inbound_sid),
          streams_total: state.streams_total + 1,
          flow: flow
      }
    else
      {:error, {:secret_reference, reason}} ->
        refuse_secret_reference(
          state,
          inbound_sid,
          decoded_headers,
          {host, port, scheme},
          "HTTP/1.1",
          reason,
          claimed?
        )

      {:error, reason} ->
        Logger.warning("[H2HolderCodec] bridge translator start failed: #{inspect(reason)}")
        if claimed?, do: StreamBudget.release_stream(state.tenant_id)
        # The stream was never promoted into `state.streams`, so release_stream
        # won't run to clear its stashed meta — drop it here (matches the other
        # refusal paths) to avoid leaking a pending_meta entry per failure.
        state = drop_pending_meta(state, inbound_sid)
        # Map capacity/pool-saturation errors to RST_STREAM(REFUSED_STREAM, 0x7)
        # so RFC 7540 §8.1.4-compliant clients retry, rather than treating a
        # transient pool exhaustion as a permanent INTERNAL_ERROR. Mirrors the
        # holder-open path's use of h2_internal_error_for/1.
        state = count_refusal_if_refused(state, reason)
        send_inbound_rst(state, inbound_sid, h2_internal_error_for(reason))
    end
  end

  # T111: Bridge-refusal action dispatch.
  # Reads `bridge_refusal_action` from tenant settings and applies the
  # configured action.
  #
  # :retry_on_h1 — emit RST_STREAM(HTTP_1_1_REQUIRED, 0xD) per RFC 7540 §7/§11.4.
  #   Per RFC 7540 §9.1.1 compliant H2 clients (curl 7.66+) will open a new
  #   HTTP/1.1 connection and retry. Most modern H2 libraries do NOT auto-retry.
  #   Sharp edge: this option is only meaningful for H2 inbound; for H1 inbound
  #   the caller must downgrade to :error before reaching this function.
  # `refusal` carries everything the refused exchange needs:
  #   %{decoded_headers, host, port, scheme, upstream_protocol,
  #     error_status, error_body}
  # `error_status`/`error_body` are what the `:error` (default) action puts
  # on the wire: `BridgePolicy.refusal_status/0` and the body naming the
  # refusal, for a policy refusal and a `:disabled` bridge alike, recorded
  # with the `termination` the refusal carries. `:retry_on_h1` (H2 inbound
  # only, FR-013) ignores them and emits RST_STREAM(HTTP_1_1_REQUIRED)
  # instead.
  defp send_bridge_refused_by_action(state, inbound_sid, refusal) do
    action = tenant_setting(state.tenant_id, :bridge_refusal_action) || :error

    # FR-012: record the refused exchange so operators see a row in the
    # monitor, not just `[:bridge, :refused]` telemetry. No upstream was
    # contacted; the inbound-visible response is synthesized. Recorded BEFORE
    # the meta is dropped — the row is anchored to the stashed arrival time,
    # which the drop would take with it.
    emit_bridge_refusal_recording(state, inbound_sid, refusal)

    # The stream was refused before being promoted into `state.streams`, so
    # `release_stream/2` never runs to clear its stashed meta — drop it here.
    state = drop_pending_meta(state, inbound_sid)

    case action do
      :retry_on_h1 ->
        :telemetry.execute(
          [:alternera, :streaming, :bridge, :refused],
          %{system_time: System.system_time()},
          %{
            tenant_id: state.tenant_id,
            inbound_stream_id: inbound_sid,
            action: :retry_on_h1,
            source: :h2_holder_codec
          }
        )

        send_inbound_rst(state, inbound_sid, @h2_http1_1_required)

      _ ->
        # :error (default) — error_status body on the inbound H2 stream.
        :telemetry.execute(
          [:alternera, :streaming, :bridge, :refused],
          %{system_time: System.system_time()},
          %{
            tenant_id: state.tenant_id,
            inbound_stream_id: inbound_sid,
            action: :error,
            source: :h2_holder_codec
          }
        )

        send_bridge_refused(state, inbound_sid, refusal.error_status, refusal.error_body)
    end
  end

  # FR-012: synthesize and persist an `http_exchanges` row for a refused
  # bridge. Mirrors `H1PoolForwarder.emit_failure_recording/4` on the H2
  # side. `outbound_connection_id` is nil (no upstream opened); the recorded
  # `upstream_protocol` reflects what the bridge *would* have spoken.
  defp emit_bridge_refusal_recording(state, inbound_sid, refusal) do
    url = build_request_url(refusal.scheme, refusal.host, refusal.port, refusal.decoded_headers)
    status = refusal.error_status
    # Prefer the body the client actually received (e.g. the TLS-failure
    # reason) over the generic status text, so the monitor row shows the
    # real cause instead of a bare "Bad Gateway".
    body = Map.get(refusal, :error_body) || refusal_recording_body(status)

    %{arrived_at: arrived_at, arrived_mono: arrived_mono} =
      pending_meta_for(state, inbound_sid)

    rec =
      Recording.start_stream(
        request_headers: refusal.decoded_headers,
        record_id: recording_id(pending_meta_for(state, inbound_sid)),
        dropped_request_headers: stream_dropped_forwarding(state, inbound_sid),
        trace_id: stream_trace_id(state, inbound_sid),
        url: url,
        on_overflow:
          holder_overflow_strategy_for(
            state.tenant_id,
            url,
            Map.get(pending_meta_for(state, inbound_sid), :metadata)
          ),
        directives:
          recording_directives(Map.get(pending_meta_for(state, inbound_sid), :metadata)),
        threshold: BodyStorage.inline_threshold(),
        record_exchange: recording(state),
        tenant_id: state.tenant_id,
        request_content_type: h2_header_value(refusal.decoded_headers, "content-type"),
        # A refusal that follows a failed upstream connect can take seconds;
        # measuring from here would report it as instant.
        started_at: arrived_at,
        started_mono: arrived_mono
      )

    synthesized = [
      {":status", Integer.to_string(status)},
      {"content-type", "text/plain"},
      {"content-length", Integer.to_string(byte_size(body))}
    ]

    acc =
      rec
      |> Recording.capture_response_headers(synthesized)
      |> Recording.capture_response_data(body)

    ctx =
      put_reverse_recording_ctx(
        %{
          tenant_id: state.tenant_id,
          client_ip: state.client_ip,
          inbound_connection_id: state.inbound_connection_id,
          outbound_connection_id: nil,
          alpn_protocol: alpn_for_entry(state.entry_point),
          stream_id: inbound_sid,
          client_protocol: "HTTP/2",
          upstream_protocol: refusal.upstream_protocol,
          record_exchange: recording(state),
          redact_credentials: redact_credentials?(state),
          auth_method: auth_info_field(state, inbound_sid, :method),
          client_id: auth_info_field(state, inbound_sid, :client_id),
          client: RecordedClient.fields(stream_auth_info(state, inbound_sid)),
          environment: RequestEnvironment.fetch(stream_auth_info(state, inbound_sid)),
          draft: DraftCall.recorded(stream_auth_info(state, inbound_sid)),
          simulation: Simulated.of(stream_auth_info(state, inbound_sid)),
          draft_run?: DraftCall.runs_draft?(stream_auth_info(state, inbound_sid)),
          # Feature 038: the refusal's own reason when the caller had one,
          # else what the synthesized status says. The head is synthesized,
          # so the phase must be explicit.
          termination:
            Termination.classify(Map.get(refusal, :termination) || termination_for_status(status)),
          termination_phase: :awaiting_response_head
        },
        state
      )

    # The pipelines that ran on the request, and an On error that ran on
    # the failure, as the H1 door's failure rows carry them.
    ctx =
      case pending_meta_for(state, inbound_sid) do
        %{metadata: %{} = metadata} -> Map.put(ctx, :metadata, metadata)
        _ -> ctx
      end

    Recording.emit(acc, ctx, view: :lazy)
  end

  # Feature 026 (FR-024): stamp `direction: :reverse` + `reverse_site_id`
  # into a recording ctx when this connection is a reverse ingress —
  # `Streaming.Recording.emit/2` reads exactly these keys into the
  # persisted exchange. Forward-path ctxs are returned untouched
  # (Recording defaults `direction` to `:forward`).
  defp put_reverse_recording_ctx(ctx, %{reverse: %{site_id: site_id} = reverse}) do
    ctx
    |> Map.put(:direction, :reverse)
    |> Map.put(:reverse_site_id, site_id)
    # The header this site adds on the wire is not in the recorded head.
    |> Map.put(:sends_correlation_id, Map.get(reverse, :send_correlation_id) == true)
  end

  defp put_reverse_recording_ctx(ctx, _state), do: ctx

  # The proxy's own 404 on an answer-only site (`upstream_target/3` found
  # nothing to dial): HEADERS (+ DATA unless the request is a HEAD) with
  # END_STREAM on the stream, recorded as `proxy_refused` / `no_upstream`
  # with no outbound connection. The connection and its other streams carry
  # on. The stream was never promoted into `state.streams`, so its pending
  # meta is dropped here; the caller released its StreamBudget claim. An
  # early answer to an upload still in flight is followed by
  # RST_STREAM(NO_ERROR) (RFC 9113 §8.1), as for the other refusals.
  defp refuse_no_upstream(state, sid, decoded_headers, end_stream?) do
    %{site_id: site_id} = state.reverse
    method = find_pseudo(decoded_headers, ":method")

    Logger.info(
      "[H2HolderCodec] no pipeline answered #{method} " <>
        "#{LogSafe.url(find_pseudo(decoded_headers, ":path"))} " <>
        "on answer-only reverse site #{site_id}: 404"
    )

    refuse_locally(
      state,
      sid,
      decoded_headers,
      end_stream?,
      {404, @no_upstream_body, :no_upstream}
    )
  end

  # An answer of the proxy's own in the place of a dial: `{status, body,
  # reason}`, recorded as `proxy_refused` with that reason.
  defp refuse_locally(state, sid, decoded_headers, end_stream?, {status, text, reason}) do
    method = find_pseudo(decoded_headers, ":method")
    default_scheme = normalize_scheme(state.upstream_scheme)

    {host, port, scheme} =
      authority_target(decoded_headers, default_scheme) || {"", 0, default_scheme}

    body = if method == "HEAD", do: <<>>, else: text

    emit_bridge_refusal_recording(state, sid, %{
      decoded_headers: decoded_headers,
      host: host,
      port: port,
      scheme: scheme,
      upstream_protocol: nil,
      error_status: status,
      error_body: body,
      termination: {:proxy_refused, reason}
    })

    # A client on a plan hears where it stands on this answer too; the
    # fields ride in the pending meta the drop takes away.
    fields = answer_fields(state, sid)

    state =
      state
      |> drop_pending_meta(sid)
      |> send_local_refusal(sid, {status, text}, body, fields)

    if end_stream?, do: state, else: send_inbound_rst(state, sid, @h2_no_error)
  end

  defp send_local_refusal(state, sid, {status, text}, <<>>, fields) do
    {:ok, header_block, hpack} =
      H2HpackCodecPair.encode(
        state.hpack,
        [
          {":status", Integer.to_string(status)},
          {"content-type", "text/plain"},
          {"content-length", Integer.to_string(byte_size(text))}
        ] ++ fields
      )

    send_inbound(%{state | hpack: hpack}, headers_frames(state, sid, header_block, true))
  end

  defp send_local_refusal(state, sid, {status, _text}, body, fields),
    do: send_bridge_refused(state, sid, status, body, fields)

  defp refusal_recording_body(403), do: "Forbidden"
  defp refusal_recording_body(502), do: "Bad Gateway"
  defp refusal_recording_body(_), do: "Bridge Refused"

  # Upstream TLS handshake failure (expired cert, self-signed, unknown CA,
  # hostname mismatch) on the H2-inbound connect path — record into
  # `certificate_errors` so the Certificate Errors monitor sees it. Mirrors
  # `H1PoolForwarder.handle_tls_failure/4`; uses the shared classifier so the
  # `error_type` vocabulary stays consistent across paths. Non-TLS reasons
  # (connect refused, SETTINGS timeout, …) are a no-op.
  defp maybe_record_upstream_tls_error(state, host, port, {:tls_alert, _} = reason) do
    if state.tenant_id do
      {error_type, error_message} = UpstreamFailure.classify_tls_error(reason)

      # Async: one H2 connection multiplexes many streams, so sleeping the
      # ladder here would stall frame processing for every other stream on it.
      _ =
        CertificateErrorRecorder.create_async(%{
          tenant_id: state.tenant_id,
          host: host,
          port: port,
          error_direction: :upstream,
          error_type: error_type,
          error_message: error_message,
          inbound_connection_id: state.inbound_connection_id,
          occurred_at: DateTime.utc_now()
        })
    end

    :ok
  end

  defp maybe_record_upstream_tls_error(_state, _host, _port, _reason), do: :ok

  # Client-facing 502 body for a failed upstream dial. TLS handshake
  # failures carry the classified reason (hostname mismatch / expired /
  # unknown CA / self-signed) and transport failures the concrete cause
  # (connection refused / DNS / timeout / SSRF block) — a bare
  # "upstream_unreachable" sent users hunting for network problems when
  # the real cause was a rejected certificate or a policy block. Format
  # matches `H1PoolForwarder.handle_tls_failure/4`.
  defp upstream_failure_body(host, port, reason) do
    UpstreamFailure.dial_failure_body(host, port, reason)
  end

  defp upstream_protocol_for(atom) when atom in [:h2, :h2c], do: "HTTP/2"
  defp upstream_protocol_for(_), do: "HTTP/1.1"

  defp send_bridge_refused(state, inbound_sid, status, body, extra_headers \\ []) do
    h2_headers =
      [
        {":status", Integer.to_string(status)},
        {"content-type", "text/plain"},
        {"content-length", Integer.to_string(byte_size(body))}
      ] ++ extra_headers ++ draft_fields(state, inbound_sid, extra_headers)

    case H2HpackCodecPair.encode(state.hpack, h2_headers) do
      {:ok, header_block, hpack} ->
        state = %{state | hpack: hpack}

        state = send_inbound(state, headers_frames(state, inbound_sid, header_block, false))

        state
        |> debit_synthetic_send(byte_size(body))
        |> send_inbound(encode_frame(0x0, end_stream_flag(), inbound_sid, body))
    end
  end

  # A draft call's fields on an answer the proxy writes itself, unless the
  # writer passed them on already.
  defp draft_fields(state, sid, written) do
    if List.keymember?(written, DraftCall.ran_header(), 0),
      do: [],
      else: state |> pending_meta_for(sid) |> Map.get(:auth_info) |> DraftCall.answer_fields()
  end

  # The forward door lets a client name its target in three ways, and the
  # codec settles on one before the rules run (`do_dispatch_new_stream/4`):
  #
  #   * an absolute URI in `:path`, the forward-proxy h2c pattern, with
  #     `:authority` naming the proxy or anything else. `:path` becomes
  #     origin-form and `:authority` and `:scheme` are the URI's. Decided
  #     per stream: every request can name another upstream.
  #   * its own `host` field, where `H2HostOverride.for_stream/3` says the
  #     field names the target: on a cleartext connection when it differs
  #     from `:authority`, which is then the address the client dialed (the
  #     proxy itself, or a relay in front of it). Decided per stream too.
  #   * the connection's `upstream_authority_override`, the `host` that
  #     `Http2Handler` took from the first stream, for a stream that names
  #     nothing of its own: its `:authority` is the address the first
  #     stream dialed, or carries the proxy's own port.
  #   * `:authority` itself, otherwise.
  #
  # Rules, test matching, the recorded URL and the dial all read the
  # `:authority` this leaves. Resolved after the rules, as it used to be, a
  # stream ran the rules of the host in `:authority` and was dialed to the
  # host in `:path` or to the override. A `host` field that names something
  # else is set to the same value, as the H2→H1 bridge does when it builds
  # `Host` from `:authority`, so the upstream is not handed two names either.
  #
  # A reverse connection has no such conventions: its clients speak
  # origin-form to a site and the site's upstream is the target. Only the
  # `host` field is treated the same way, so that an HTTP/2 upstream of a
  # site with the `:preserve` policy is not handed a `host` the stream was
  # never admitted, routed or matched by.
  #
  # A reverse stream that left `:authority` out was admitted under its `host`
  # field (`reverse_stream_authority/1`), and gets that as its `:authority`:
  # the rules, the recording, `x-forwarded-host` and the upstream then read
  # the one name the stream was admitted under. Only its first `host` field
  # was looked at, so any further one is given that name too.
  defp resolve_forward_target(%{reverse: reverse}, decoded) when not is_nil(reverse) do
    case {find_pseudo(decoded, ":authority"), reverse_stream_authority(decoded)} do
      {authority, admitted} when authority in [nil, ""] and is_binary(admitted) ->
        decoded
        |> List.keydelete(":authority", 0)
        |> put_authority(admitted)
        |> align_host_field()

      _ ->
        align_host_field(decoded)
    end
  end

  defp resolve_forward_target(state, decoded) do
    path = find_pseudo(decoded, ":path")

    resolved =
      cond do
        is_binary(path) and absolute_uri_path?(path) ->
          rewrite_headers_from_absolute_path(decoded, path)

        override = stream_authority_override(state, decoded) ->
          put_authority(decoded, override)

        true ->
          decoded
      end

    align_host_field(resolved)
  end

  # The stream's own `host`, then the connection's override. A connection
  # used to have the one override for all of its streams, so a later stream
  # that named another host, in `host` or in `:authority`, was served and
  # recorded as the first stream's.
  defp stream_authority_override(state, decoded) do
    authority = find_pseudo(decoded, ":authority")

    case List.keyfind(decoded, "host", 0) do
      {"host", host} -> H2HostOverride.for_stream(state.entry_point, authority, host)
      nil -> nil
    end || connection_authority_override(state, authority)
  end

  defp connection_authority_override(%{upstream_authority_override: override} = state, authority)
       when is_binary(override) do
    if state.dialed_authority in [nil, authority] or H2HostOverride.points_to_self?(authority),
      do: override,
      else: nil
  end

  defp connection_authority_override(_state, _authority), do: nil

  # A request may leave `:authority` out; pseudo-headers go first.
  defp put_authority(decoded, authority) do
    if List.keymember?(decoded, ":authority", 0),
      do: List.keyreplace(decoded, ":authority", 0, {":authority", authority}),
      else: [{":authority", authority} | decoded]
  end

  defp align_host_field(decoded) do
    with true <- List.keymember?(decoded, "host", 0),
         authority when is_binary(authority) and authority != "" <-
           find_pseudo(decoded, ":authority") do
      Enum.map(decoded, fn
        {"host", _} -> {"host", authority}
        other -> other
      end)
    else
      _ -> decoded
    end
  end

  # Parse the absolute-form `:path` and rewrite `:path`/`:authority`/`:scheme`
  # to its origin-form target. Leaves the headers untouched if the URI has no
  # usable host+scheme.
  defp rewrite_headers_from_absolute_path(decoded_headers, path) do
    case URI.parse(path) do
      %URI{host: host, scheme: uri_scheme} = uri
      when is_binary(host) and is_binary(uri_scheme) ->
        # The scheme's default port is left out, written or not: that is how
        # a client writes the authority, and how rules name a host.
        authority =
          if uri.port in [nil, default_port_for_scheme(uri_scheme)],
            do: host,
            else: "#{host}:#{uri.port}"

        relative_path =
          case {uri.path || "/", uri.query} do
            {p, nil} -> p
            {p, q} -> p <> "?" <> q
          end

        Enum.map(decoded_headers, fn
          {":path", _} -> {":path", relative_path}
          {":authority", _} -> {":authority", authority}
          {":scheme", _} -> {":scheme", uri_scheme}
          other -> other
        end)

      _ ->
        decoded_headers
    end
  end

  defp find_pseudo(headers, name) do
    Enum.find_value(headers, fn
      {^name, v} -> v
      _ -> false
    end)
  end

  defp absolute_uri_path?(path) when is_binary(path) do
    String.starts_with?(path, "http://") or String.starts_with?(path, "https://")
  end

  defp default_port_for_scheme("https"), do: 443
  defp default_port_for_scheme(_), do: 80

  # Reverse mode: a `rewrite_host`/`rewrite_url` rule wins over the site's
  # fixed upstream, as it does on the HTTP/1.1 door
  # (`H1PoolForwarder.apply_reverse_baseline/2`). The rule moved the target
  # when the host and port its `:authority` names differ from those of the
  # client's, captured before the rules ran (`stash_pending_meta/6`);
  # the rule's `:authority` and `:scheme` are then the target, and
  # `reverse_trusted?/3` leaves that dial under the client-SSRF guard. The
  # comparison is of host and port, as on the HTTP/1.1 door
  # (`reverse_pipeline_rewrote_target?/1`), never of the text: any rule that
  # changes the request has its `:authority` rebuilt without a default port
  # (`pipeline_authority/2`), so "site.test:443" comes back as "site.test". A
  # client `:authority` that is absent or does not parse leaves the dial on
  # the fixed upstream. A malformed fixed upstream still fails closed in
  # `extract_upstream_target/2`, rule or no rule.
  defp upstream_target(
         %{reverse: %{fixed_upstream: %{scheme: fixed_scheme, host: h, port: p}}} = state,
         sid,
         headers
       )
       when is_binary(h) and is_integer(p) and fixed_scheme in [:http, :https, "http", "https"] do
    default_scheme = normalize_scheme(fixed_scheme)

    client_target =
      case pending_meta_for(state, sid).original_decoded do
        original when is_list(original) -> authority_target(original, default_scheme)
        _ -> nil
      end

    case {client_target, authority_target(headers, default_scheme)} do
      {nil, _rule_target} ->
        extract_upstream_target(headers, state)

      {_client_target, nil} ->
        {:error, :missing_authority}

      {client_target, rule_target} ->
        reverse_dial_target(state, headers, client_target, rule_target)
    end
  end

  # An answer-only site (`fixed_upstream: nil`): a stream whose `:authority`
  # a pipeline moved to another host or port is dialed there, as above; any
  # other stream has nothing to dial and gets the proxy's 404. A rewrite of
  # the path alone is not a move: dialing it would reach the site's own
  # hostname, which is this proxy.
  defp upstream_target(%{reverse: %{fixed_upstream: nil}} = state, sid, headers) do
    default_scheme = normalize_scheme(state.upstream_scheme)

    client_target =
      case pending_meta_for(state, sid).original_decoded do
        original when is_list(original) -> authority_target(original, default_scheme)
        _ -> nil
      end

    case {client_target, authority_target(headers, default_scheme)} do
      {{client_host, client_port, _}, {host, port, scheme}} ->
        if HeaderUtils.lower_value(host) == HeaderUtils.lower_value(client_host) and
             port == client_port,
           do: {:error, :no_upstream},
           else: {:ok, host, port, scheme}

      _no_move ->
        {:error, :no_upstream}
    end
  end

  defp upstream_target(state, _sid, headers), do: extract_upstream_target(headers, state)

  # A rule target whose host or port differs from the client's is a move,
  # dialed as the rule named it; one whose scheme alone differs is the site's
  # upstream with the rule's scheme (`with_rewritten_scheme/2`); anything
  # else is the site's upstream.
  defp reverse_dial_target(state, headers, {client_host, client_port, client_scheme}, target) do
    {host, port, scheme} = target

    cond do
      HeaderUtils.lower_value(host) != HeaderUtils.lower_value(client_host) or port != client_port ->
        {:ok, host, port, scheme}

      scheme != client_scheme ->
        with_rewritten_scheme(extract_upstream_target(headers, state), scheme)

      true ->
        extract_upstream_target(headers, state)
    end
  end

  # A step that changed the scheme alone did not move the target: the site's
  # upstream is dialed, with the step's scheme, as on the HTTP/1.1 door
  # (`H1PoolForwarder.upstream_scheme_for/2` honours `:rewritten_scheme` over
  # the fixed scheme). The dial keeps the site's trust: host and port are
  # still the ones its configuration names (`reverse_trusted?/3`), and the
  # scheme says only whether TLS runs over that connection. The client's
  # `:scheme` is the listener's by then (`pin_reverse_scheme/2`), so a
  # header-only step, whose rebuilt `:scheme` is the same, is not a change.
  defp with_rewritten_scheme({:ok, host, port, _fixed_scheme}, scheme),
    do: {:ok, host, port, scheme}

  defp with_rewritten_scheme(error, _scheme), do: error

  # The host, port and scheme a header list's `:authority` and `:scheme`
  # name, or nil when the `:authority` is absent or does not parse.
  defp authority_target(headers, default_scheme) do
    scheme = normalize_scheme(find_pseudo(headers, ":scheme"), default_scheme)

    with authority when is_binary(authority) <- find_pseudo(headers, ":authority"),
         {host, port} <- parse_authority(authority, scheme) do
      {host, port, scheme}
    else
      _ -> nil
    end
  end

  # Reverse mode (feature 026), no rule moved the target: the upstream is the
  # pinned site's `fixed_upstream` — the request's `:authority`/`:scheme`
  # pseudo-headers were already validated against the pinned site in
  # `reverse_authority_admission/2` (they route, but do not pick the
  # upstream). The forward-path clause below (incl. its
  # `:upstream_authority_override` h2c behavior) is untouched.
  defp extract_upstream_target(_headers, %{
         reverse: %{fixed_upstream: %{scheme: scheme, host: host, port: port}}
       })
       when is_binary(host) and is_integer(port) and scheme in [:http, :https, "http", "https"] do
    {:ok, host, port, normalize_scheme(scheme)}
  end

  # Feature 026 fail-closed (defense in depth): reverse mode present but the
  # site's fixed_upstream is malformed. An answer-only site's nil upstream
  # never gets here: `upstream_target/3` decides its streams. Refuse the stream rather than fall
  # through to the forward clause below (which would dial the client's
  # `:authority` — an open proxy). Mirrors the WS `reverse_dial_override/1` and
  # the H1 `handle_connection/2` guard.
  defp extract_upstream_target(_headers, %{reverse: reverse} = state) when not is_nil(reverse) do
    Logger.error(
      "[H2HolderCodec] reverse fixed_upstream malformed " <>
        "(tenant=#{inspect(state.tenant_id)} reverse=#{inspect(reverse)}) " <>
        "— refusing stream (fail closed), NOT falling back to client :authority"
    )

    {:error, :invalid_reverse_upstream}
  end

  defp extract_upstream_target(headers, state) do
    # A target named in `host`, or the connection's
    # `upstream_authority_override`, is already in `:authority`
    # (`resolve_forward_target/2`), so a rule that rewrites the host moves
    # the dial on such a connection as on any other.
    authority =
      Enum.find_value(headers, fn
        {":authority", v} -> v
        _ -> false
      end)

    scheme =
      headers
      |> Enum.find_value(fn
        {":scheme", v} -> v
        _ -> false
      end)
      |> normalize_scheme(state.upstream_scheme)

    case authority && parse_authority(authority, scheme) do
      {host, port} -> {:ok, host, port, scheme}
      _ -> {:error, :missing_authority}
    end
  end

  # Feature 026: reverse holders/bridges that dial the site's operator-
  # configured fixed upstream skip the client-SSRF guard. Emitted as acquire
  # opts so the H2 holder / H1 bridge-pool key isolates them (see
  # H2ConnectionHolder / H1ConnectionPool) — a forward request can never reuse
  # the trusted connection. Empty on the forward path, for a rule-rewritten
  # target, and for a malformed reverse upstream (which never reaches dispatch
  # — the stream is refused in extract_upstream_target/2).
  defp reverse_trusted_opts(state, host, port) do
    if reverse_trusted?(state, host, port), do: [reverse_trusted?: true], else: []
  end

  # The bridge's H1 pool for the site's own upstream is the site's (the same
  # pool `H1PoolForwarder` uses for the site's HTTP/1.1 clients). Only the
  # site is named here: the translator resolves the pool's options, size
  # included, per acquire (`SiteCache.upstream_pool_opts/1`). Only for the
  # translator: the H2 holder multiplexes and has a size of its own.
  defp reverse_site_pool_opts(%{reverse: %{site_id: site_id}} = state, host, port)
       when is_binary(site_id) do
    if reverse_trusted?(state, host, port), do: [reverse_site_id: site_id], else: []
  end

  defp reverse_site_pool_opts(_state, _host, _port), do: []

  # Feature 028: resolve the tenant's upstream client identity for this
  # dial and fold its fingerprint into the holder-acquire opts (part of
  # the holder key — FR-010). Pure ETS read; :https only. Poisoned
  # (stored key unrecoverable) fails CLOSED (FR-011).
  defp holder_acquire_opts(state, host, port, scheme) do
    ClientIdentityStore.acquire_opts(
      state.tenant_id,
      host,
      scheme,
      reverse_holder_opts(state, host, port),
      "H2HolderCodec"
    )
  end

  @doc false
  # The holder-acquire trust options: `reverse_trusted?` for a dial to the
  # site's fixed upstream, with the site, so the holders are the site's own
  # and capped at its `upstream_http2_connections` (`H2ConnectionHolder`
  # resolves the cap from the site). Empty on the forward path and for a
  # target a rule moved the request to. Public for its tests.
  @spec reverse_holder_opts(map(), String.t(), pos_integer()) :: keyword()
  def reverse_holder_opts(state, host, port) do
    if reverse_trusted?(state, host, port),
      do: SiteDial.opts(true, Map.get(state.reverse, :site_id)),
      else: []
  end

  # The trust belongs to the TARGET, not to the connection: only a dial to the
  # site's fixed upstream is operator configuration. A rule's target is dialed
  # under the guard, as `H1PoolForwarder.reverse_trusted?/2` does. An
  # answer-only site has no fixed upstream, so nothing it dials is trusted.
  defp reverse_trusted?(
         %{reverse: %{fixed_upstream: %{host: h, port: p, scheme: s}}},
         host,
         port
       )
       when is_binary(h) and is_integer(p) and s in [:http, :https, "http", "https"],
       do: host == h and port == p

  defp reverse_trusted?(_state, _host, _port), do: false

  ## ── Feature 026: reverse-ingress upstream header policies ──────────────

  # Applied once per stream in `do_open_upstream_stream/5`, after target
  # extraction and before the bridge/holder dispatch, so both paths see
  # the same list. Order matters: the original `:authority` is captured
  # FIRST (it feeds `x-forwarded-host`), then forwarded headers are
  # injected, then the `:rewrite` Host policy replaces `:authority`/`host`.
  # No-op on the forward path.
  defp apply_reverse_request_headers(decoded_headers, %{reverse: reverse} = state)
       when is_map(reverse) do
    original_authority = find_pseudo(decoded_headers, ":authority")

    decoded_headers
    |> drop_shadowing_twins()
    |> inject_reverse_forwarded_headers(reverse, state, original_authority)
    |> apply_reverse_host_policy(reverse)
  end

  defp apply_reverse_request_headers(decoded_headers, _state), do: decoded_headers

  # A header's `_` or `.` twin does not reach a site's upstream beside the
  # header (`ReverseHeaders.shadowing_twins/1`): a step's
  # `x-authenticated-client` and a client's `x_authenticated_client` are one
  # variable to an upstream that maps headers CGI-style.
  defp drop_shadowing_twins(headers) do
    case ReverseHeaders.shadowing_twins(headers) do
      [] -> headers
      twins -> Enum.reject(headers, fn {name, _value} -> name in twins end)
    end
  end

  # `forward_headers: true` — the proxy states the standard reverse-proxy
  # trio itself. What the client sent under those names is unauthenticated
  # and never reaches the upstream:
  #
  #   * `x-forwarded-for` — the address the proxy saw, alone. The client's
  #     chain is not kept: appended to, its leftmost entries, the ones an
  #     origin reads as the client, were the client's own words.
  #   * `x-forwarded-proto` — what the CLIENT spoke to us: "https" on the
  #     TLS reverse listener, "http" for a plaintext (h2c) inbound.
  #   * `x-forwarded-host` — the original `:authority` (pre-rewrite).
  #
  # `forwarded` and `x-real-ip` say the same things in other words and are
  # dropped: the proxy writes neither, so a copy that arrived could only be
  # the client's.
  #
  # H2 field names are lowercase per RFC 9113 §8.2.1, so name matching
  # and synthesis are lowercase — no casing concerns on this path.
  @client_forwarded_fields ~w(x-forwarded-for x-forwarded-proto x-forwarded-host forwarded x-real-ip)

  defp inject_reverse_forwarded_headers(
         headers,
         %{forward_headers: true} = reverse,
         state,
         original_authority
       ) do
    client_ip = Map.get(reverse, :client_ip) || state.client_ip
    proto = if state.inbound_transport == :tls, do: "https", else: "http"

    # With their `_` and `.` twins (`ReverseHeaders.forwarded_twin?/1`).
    headers =
      Enum.reject(headers, fn {k, _v} ->
        HeaderUtils.lower_in?(k, @client_forwarded_fields) or ReverseHeaders.forwarded_twin?(k)
      end)

    forwarded =
      [{"x-forwarded-proto", proto}] ++
        if(client_ip in [nil, ""], do: [], else: [{"x-forwarded-for", client_ip}]) ++
        case original_authority do
          a when is_binary(a) and a != "" -> [{"x-forwarded-host", a}]
          _ -> []
        end

    # Appended at the end: pseudo-headers stay first (RFC 9113 §8.3).
    headers ++ forwarded
  end

  defp inject_reverse_forwarded_headers(headers, _reverse, _state, _original_authority),
    do: headers

  # The site's trace headers toward the upstream (`Proxy.ReverseHeaders`),
  # after the pipelines like the trio above: `traceparent` only when the
  # stream carries none, `x-request-start` in place of the client's.
  defp apply_reverse_trace_headers(headers, %{reverse: %{} = reverse}, meta) do
    headers =
      with true <- Map.get(reverse, :send_traceparent) == true,
           id when is_binary(id) <- meta.record_id,
           false <- Enum.any?(headers, fn {k, _v} -> HeaderUtils.lower?(k, "traceparent") end),
           {:ok, value} <- ReverseHeaders.traceparent(meta.trace_id, id) do
        headers ++ [{"traceparent", value}]
      else
        _ -> headers
      end

    case {Map.get(reverse, :send_request_start), meta.arrived_at} do
      {true, %DateTime{} = at} ->
        Enum.reject(headers, fn {k, _v} -> HeaderUtils.lower?(k, "x-request-start") end) ++
          [{"x-request-start", ReverseHeaders.request_start(at)}]

      _ ->
        headers
    end
  end

  defp apply_reverse_trace_headers(headers, _state, _meta), do: headers

  # The tenant's correlation header holding the exchange's id
  # (`Proxy.CorrelationHeader`), for a site that adds it, only when the
  # stream carries none. A client's `_` or `.` twin of it goes, as in
  # `drop_shadowing_twins/1`.
  defp put_reverse_correlation_id(headers, state, meta) do
    with {name, _value} = header <-
           CorrelationHeader.added(Map.get(state, :reverse), state.tenant_id, meta.record_id),
         false <- Enum.any?(headers, fn {k, _v} -> HeaderUtils.lower?(k, name) end) do
      twins = ReverseHeaders.twins_of(headers, name)
      Enum.reject(headers, fn {k, _v} -> k in twins end) ++ [header]
    else
      _ -> headers
    end
  end

  # The round count toward a site's upstream (`Proxy.Hops`), from the count
  # the stream arrived with, whatever a step wrote under the name since.
  defp apply_reverse_hops(headers, %{reverse: %{}}, meta),
    do: Hops.put(headers, Map.get(meta, :alternera_hops, 0))

  defp apply_reverse_hops(headers, _state, _meta), do: headers

  defp note_upstream_sent(state, sid) do
    case state.pending_meta do
      %{^sid => meta} ->
        if ReverseHeaders.server_timing?(state.reverse, stream_directives(state, sid)) do
          meta = Map.put(meta, :upstream_sent_mono, System.monotonic_time(:microsecond))
          %{state | pending_meta: Map.put(state.pending_meta, sid, meta)}
        else
          state
        end

      _ ->
        state
    end
  end

  # `host_header_policy: :rewrite` — the upstream sees its own name:
  # `:authority` (and any regular `host` header) is replaced with the
  # fixed upstream's host[:port when non-default]. On the H2→H1 bridge the
  # H1 `Host` is synthesized from `:authority`
  # (`HeaderTranslator.h2_to_h1/2` drops inbound host and prepends
  # `{"host", authority}`), so rewriting `:authority` here carries the
  # policy across the bridge too. `:preserve` keeps the client's original
  # `:authority` — and thus the bridge-derived `Host` — untouched.
  defp apply_reverse_host_policy(headers, %{
         host_header_policy: :rewrite,
         fixed_upstream: %{} = fixed
       }) do
    target = reverse_upstream_authority(fixed)

    Enum.map(headers, fn
      {":authority", _v} ->
        {":authority", target}

      {k, v} ->
        if HeaderUtils.lower?(k, "host"), do: {k, target}, else: {k, v}
    end)
  end

  # `:preserve`, and an answer-only site (no upstream name to write: a
  # pipeline-moved target keeps the `:authority` the rules left).
  defp apply_reverse_host_policy(headers, _reverse), do: headers

  defp reverse_upstream_authority(%{scheme: scheme, host: host, port: port}) do
    default_port = if normalize_scheme(scheme) == :https, do: 443, else: 80
    if port == default_port, do: host, else: "#{host}:#{port}"
  end

  # Normalize scheme to one of `:http | :https`. Accepts atoms or
  # binaries (the `:scheme` pseudo-header arrives as a string from the
  # HPACK decoder; the `upstream_scheme` opt may also be a string when
  # threaded through from older callers like `Http2Handler`).
  defp normalize_scheme(value, default \\ :https)
  defp normalize_scheme(:http, _default), do: :http
  defp normalize_scheme(:https, _default), do: :https
  defp normalize_scheme("http", _default), do: :http
  defp normalize_scheme("https", _default), do: :https
  defp normalize_scheme(_value, :http), do: :http
  defp normalize_scheme(_value, :https), do: :https
  defp normalize_scheme(_value, "http"), do: :http
  defp normalize_scheme(_value, "https"), do: :https
  defp normalize_scheme(_value, _default), do: :https

  defp build_request_url(scheme, host, port, headers) do
    path =
      Enum.find_value(headers, "/", fn
        {":path", v} -> v
        _ -> false
      end)

    "#{scheme}://#{host}:#{port}#{path}"
  end

  # Where a stream is sent and the `:authority` it is sent with (the H2→H1
  # bridge turns it into the Host), for a request whose target or Host a
  # pipeline changed (`ForwardedTarget.moved?/2`); `host`/`port`/`scheme`
  # are the dial target after the reverse baseline (`upstream_target/3`),
  # `decoded_headers` the list sent, after the reverse Host policy. The
  # recording keeps each value only when it is not the client's
  # (`Proxy.ForwardedTarget`). A mocked stream is never sent, so its
  # recording gets neither.
  defp forwarded_target_opts(
         %ExchangeMetadata{target_rewritten: true},
         scheme,
         host,
         port,
         decoded_headers
       ) do
    [
      forwarded_url: build_request_url(scheme, bracket_host(host), port, decoded_headers),
      forwarded_host:
        find_pseudo(decoded_headers, ":authority") || h2_header_value(decoded_headers, "host")
    ]
  end

  defp forwarded_target_opts(_metadata, _scheme, _host, _port, _decoded_headers), do: []

  defp bracket_host(host) when is_binary(host) do
    if String.contains?(host, ":") and not String.starts_with?(host, "["),
      do: "[" <> host <> "]",
      else: host
  end

  defp bracket_host(host), do: host

  # Recorded request URL: built from the ORIGINAL client pseudo-headers
  # (`:scheme`/`:authority`/`:path`) when available, so a rewrite_host/
  # rewrite_url rule doesn't make the recording show the rewritten upstream
  # target. Falls back to the live (rewritten) target when no original was
  # captured.
  defp recorded_request_url(nil, scheme, host, port, decoded_headers),
    do: build_request_url(scheme, host, port, decoded_headers)

  defp recorded_request_url(original_decoded, default_scheme, _host, _port, _decoded),
    do: build_request_url_from_headers(original_decoded, default_scheme)

  # Restore the client's original `:authority`/`:scheme`/`:path` pseudo-headers
  # in the recorded header list (the rewritten ones still go upstream).
  defp restore_original_pseudos(decoded_headers, nil), do: decoded_headers

  defp restore_original_pseudos(decoded_headers, original_decoded) do
    Enum.map(decoded_headers, fn
      {k, v} when k in [":authority", ":scheme", ":path"] ->
        {k, h2_header_value(original_decoded, k) || v}

      pair ->
        pair
    end)
  end

  defp h2_header_value(headers, name) do
    Enum.find_value(headers, fn {k, v} ->
      if HeaderUtils.lower?(k, name), do: v
    end)
  end

  # A Configuration step's `large_body_recording` decides ahead of the
  # tenant's domain list (`BodyStorage.overflow_strategy_for/3`).
  # The matched Configuration steps' directives the recording reads
  # (`Streaming.Recording.start_stream/1`), `%{}` before the pipelines ran.
  defp recording_directives(%ExchangeMetadata{directives: directives}), do: directives
  defp recording_directives(_metadata), do: %{}

  defp holder_overflow_strategy_for(nil, _url, _metadata), do: :truncate

  defp holder_overflow_strategy_for(tenant_id, url, metadata) when is_binary(tenant_id) do
    BodyStorage.overflow_strategy_for(url, tenant_id, metadata)
  end

  # A port outside 1..65535 is no port: `Integer.parse/1` takes "-1", "0" and
  # "70000" alike, and the stream is refused rather than handed to a dial.
  defp parse_authority(authority, scheme) do
    case :binary.split(authority, HeaderUtils.colon()) do
      [host, port_str] ->
        case Integer.parse(port_str) do
          {port, ""} when port in 1..65_535 -> {host, port}
          _ -> nil
        end

      [host] ->
        port = if scheme == :https, do: 443, else: 80
        {host, port}

      _ ->
        nil
    end
  end

  ## ── holder events (upstream → inbound) ──────────────────────────────────

  # ── renewing an Authorize step's token on a 401 ──────────────────────
  #
  # A stream whose request carries the token an Authorize step wrote
  # (`Proxy.AuthRenewal`) and was opened for live forwarding
  # (`open_upstream_stream/4`) keeps what it needs to go out again: the head
  # as sent and the body, as the hot path forwards it, up to
  # `AuthRenewal.body_bytes/0`. A stream opened from a hold
  # (`open_held_upstream_stream/3`) or whose body streams through steps
  # (`start_streamed_request/8`), a body past that size, and trailers make
  # it `:unreplayable`; a final head that is not held drops what was kept.
  # A 401 head is held with what follows it, up to
  # `AuthRenewal.hold_bytes/0`; the token is renewed
  # in a task, off this loop (one connection carries many streams); the
  # request goes out once more on a new upstream stream, whose response is
  # the client's. When the renewal fails, or the 401 is too large to hold,
  # its events go on as they came. Once per stream.

  defp renewal_for(%ExchangeMetadata{} = metadata, decoded_headers, upstream_headers, target) do
    case AuthRenewal.entry(metadata.directives, decoded_headers) do
      nil ->
        nil

      entry ->
        %{
          entry: entry,
          headers: upstream_headers,
          target: target,
          body: {0, []},
          hold: nil,
          outcome: nil
        }
    end
  end

  defp renewal_for(_metadata, _decoded_headers, _upstream_headers, _target), do: nil

  defp stream_directives(state, sid) do
    case Map.get(pending_meta_for(state, sid), :metadata) do
      %ExchangeMetadata{directives: directives} -> directives
      _none -> %{}
    end
  end

  defp put_renewal_fact(%ExchangeMetadata{} = metadata, outcome),
    do: ExchangeMetadata.put(metadata, :auth_renewal, outcome)

  defp put_renewal_fact(metadata, _outcome), do: metadata

  defp keep_for_renewal(%{renewal: %{body: {size, parts}} = renewal} = entry, bytes) do
    size = size + byte_size(bytes)

    body = if size > AuthRenewal.body_bytes(), do: :unreplayable, else: {size, [parts | bytes]}
    %{entry | renewal: %{renewal | body: body}}
  end

  defp keep_for_renewal(entry, _bytes), do: entry

  defp unreplayable(%{renewal: %{} = renewal} = entry),
    do: %{entry | renewal: %{renewal | body: :unreplayable}}

  defp unreplayable(entry), do: entry

  defp route_upstream_event(state, sid, event) do
    case Map.get(state.streams, sid) do
      %{renewal: %{hold: %{}}} ->
        hold_upstream_event(state, sid, event)

      %{renewal: %{} = renewal} when elem(event, 0) == :headers ->
        {:headers, decoded, end_stream?} = event

        cond do
          renewal_candidate?(state, sid, renewal, decoded) ->
            state
            |> update_renewal(sid, &%{&1 | hold: %{events: [event], size: 0, token: nil}})
            |> then(&if(end_stream?, do: start_renewal(&1, sid), else: &1))

          # A final head that is not held: there is nothing left to renew
          # for, and the kept body goes. A 401 to the token is passed on and
          # said to be `:unrenewable`.
          not interim_response_head?(decoded) ->
            state
            |> note_unrenewable(sid, renewal, decoded)
            |> update_stream_entry(sid, &Map.put(&1, :renewal, nil))
            |> dispatch_to_inbound(sid, event)

          true ->
            dispatch_to_inbound(state, sid, event)
        end

      _ ->
        dispatch_to_inbound(state, sid, event)
    end
  end

  # The final head, a 401, to a request that ended and was kept whole.
  defp renewal_candidate?(state, sid, renewal, decoded) do
    is_nil(renewal.outcome) and is_tuple(renewal.body) and inbound_done?(state, sid) and
      h2_header_value(decoded, ":status") == "401"
  end

  # A 401 that `renewal_candidate?/4` turned down because the request is
  # not whole in hand (`AuthRenewal.unrenewable/3`).
  defp note_unrenewable(state, sid, renewal, decoded) do
    if is_nil(renewal.outcome) and h2_header_value(decoded, ":status") == "401" do
      reason =
        if is_tuple(renewal.body),
          do: "its body was still arriving (stream #{sid})",
          else:
            "its body was not kept: a step held or streamed it, it was over " <>
              "#{AuthRenewal.body_bytes()} bytes, or it ended with trailers (stream #{sid})"

      AuthRenewal.unrenewable(state.tenant_id, renewal.entry, reason)

      update_stream_entry(
        state,
        sid,
        &%{&1 | metadata: put_renewal_fact(&1.metadata, :unrenewable)}
      )
    else
      state
    end
  end

  defp update_renewal(state, sid, fun),
    do: update_stream_entry(state, sid, fn entry -> %{entry | renewal: fun.(entry.renewal)} end)

  defp hold_upstream_event(state, sid, {:data, bytes, end_stream?} = event) do
    renewal = get_in(state.streams, [sid, :renewal])
    size = renewal.hold.size + byte_size(bytes)

    cond do
      size > AuthRenewal.hold_bytes() ->
        AuthRenewal.not_resent(
          state.tenant_id,
          renewal.entry,
          "its body is over #{AuthRenewal.hold_bytes()} bytes (stream #{sid}); " <>
            "the client gets the 401 unrenewed"
        )

        state |> release_held(sid, :failed) |> dispatch_to_inbound(sid, event)

      end_stream? ->
        state
        |> update_renewal(sid, &%{&1 | hold: hold_with(&1.hold, event, size)})
        |> start_renewal(sid)

      true ->
        update_renewal(state, sid, &%{&1 | hold: hold_with(&1.hold, event, size)})
    end
  end

  defp hold_upstream_event(state, sid, {:trailers, _decoded} = event) do
    state
    |> update_renewal(sid, &%{&1 | hold: hold_with(&1.hold, event, &1.hold.size)})
    |> start_renewal(sid)
  end

  # Upload acknowledgements and flow signals are the request side's.
  defp hold_upstream_event(state, sid, {:data_sent, _nbytes} = event),
    do: dispatch_to_inbound(state, sid, event)

  defp hold_upstream_event(state, sid, event) when event in [:flow_paused, :flow_resumed],
    do: dispatch_to_inbound(state, sid, event)

  # The stream ended otherwise (a reset, a send error): the 401 goes on as
  # it came, then this event.
  defp hold_upstream_event(state, sid, event) do
    state |> release_held(sid, :failed) |> dispatch_to_inbound(sid, event)
  end

  defp hold_with(hold, event, size), do: %{hold | events: [event | hold.events], size: size}

  # The whole 401 is held: the token is renewed in a task, which reports
  # back to this loop (`renewal_result/4`).
  defp start_renewal(state, sid) do
    renewal = get_in(state.streams, [sid, :renewal])
    token = make_ref()
    codec = self()
    tenant_id = state.tenant_id
    trace_id = stream_trace_id(state, sid)

    renew = fn ->
      result =
        try do
          AuthRenewal.renew(tenant_id, renewal.entry, renewal.headers, trace_id: trace_id)
        rescue
          e ->
            Logger.error("[H2HolderCodec] token renewal crashed: #{Exception.message(e)}")
            {:error, "the renewal crashed"}
        end

      send(codec, {:auth_renewal, sid, token, result})
    end

    # The loop serves every stream of the connection: a renewal that cannot
    # start passes this stream's 401 on rather than take the loop down.
    case Task.Supervisor.start_child(Alternera.TaskSupervisor, renew) do
      {:ok, _pid} ->
        update_renewal(state, sid, &%{&1 | hold: %{&1.hold | token: token}})

      {:error, reason} ->
        Logger.error("[H2HolderCodec] could not start the token renewal: #{inspect(reason)}")

        AuthRenewal.not_resent(
          tenant_id,
          renewal.entry,
          "the renewal could not start; the client gets the 401"
        )

        release_held(state, sid, :failed)
    end
  end

  defp renewal_result(state, sid, token, result) do
    case get_in(state.streams, [sid, :renewal]) do
      %{hold: %{token: ^token}} = renewal ->
        case result do
          {:ok, headers, directive} -> resend_renewed(state, sid, renewal, headers, directive)
          {:error, _detail} -> release_held(state, sid, :failed)
        end

      # The stream went, or timed out, while the token was renewed.
      _gone ->
        state
    end
  end

  # The request once more, with the renewed token, on a new upstream
  # stream that takes the old one's place.
  defp resend_renewed(state, sid, renewal, headers, directive) do
    {host, port, scheme} = renewal.target
    {_size, parts} = renewal.body
    body = IO.iodata_to_binary(parts)

    with {:ok, acquire_opts} <- holder_acquire_opts(state, host, port, scheme),
         {:ok, holder} <-
           H2ConnectionHolder.acquire(state.tenant_id, host, port, scheme, acquire_opts),
         {:ok, handle} <-
           H2ConnectionHolder.open_stream(holder, headers, body == <<>>, ack_sends: true) do
      if body != <<>>, do: :ok = H2ConnectionHolder.send_data_async(handle, body, true)

      AuthRenewal.resent(state.tenant_id, renewal.entry)
      state = monitor_holder(state, holder)
      entry = Map.fetch!(state.streams, sid)

      # The old stream's acknowledgements stop here: the credit it still
      # holds goes to the client now, and the resent body takes none.
      {entry, credit} = release_stream_credit(entry, Map.get(entry, :held_bytes, 0))

      entry =
        entry
        |> Map.merge(%{
          handle: handle,
          ref: handle.ref,
          outbound_connection_id: Map.get(handle, :outbound_record_id),
          response_length: nil,
          precredited_bytes: Map.get(entry, :precredited_bytes, 0) + byte_size(body),
          metadata: put_renewal_fact(entry.metadata, :renewed)
        })
        |> Map.put(:renewal, %{
          renewal
          | entry: Map.get(directive, AuthRenewal.key()),
            headers: headers,
            hold: nil,
            outcome: :renewed
        })

      stream_by_ref =
        state.stream_by_ref |> Map.delete(renewal_old_ref(state, sid)) |> Map.put(handle.ref, sid)

      state = %{state | streams: Map.put(state.streams, sid, entry), stream_by_ref: stream_by_ref}

      if credit > 0 do
        state = %{state | flow: H2FlowControl.credit_held(state.flow, sid, credit)}
        maybe_send_window_update(state, sid)
      else
        state
      end
    else
      other ->
        AuthRenewal.not_resent(
          state.tenant_id,
          renewal.entry,
          "the request could not be sent again with the renewed token (#{inspect(other)}); " <>
            "the client gets the 401"
        )

        release_held(state, sid, :failed)
    end
  end

  defp renewal_old_ref(state, sid), do: get_in(state.streams, [sid, :ref])

  # The held events go through as if they had just arrived.
  defp release_held(state, sid, outcome) do
    renewal = get_in(state.streams, [sid, :renewal])

    state =
      update_stream_entry(state, sid, fn entry ->
        %{
          entry
          | renewal: %{renewal | hold: nil, outcome: outcome},
            metadata: put_renewal_fact(entry.metadata, outcome)
        }
      end)

    renewal.hold.events
    |> Enum.reverse()
    |> Enum.reduce(state, &dispatch_to_inbound(&2, sid, &1))
  end

  # An event of a stream whose phase is pending queues whole, before its
  # length is counted, and is replayed through here (`replay_phase_queue/3`).
  # What one upstream read carried for several of our streams
  # (`H2ConnectionHolder`'s `:batch_events`): handled stream by stream as
  # ever, with the frames this produces for the client kept (`cork/1`).
  defp handle_holder_streams(state, events) do
    Enum.reduce(events, state, fn {ref, event}, state ->
      handle_holder_stream_event(state, ref, event)
    end)
  end

  defp handle_holder_stream_event(state, ref, event) do
    case Map.fetch(state.stream_by_ref, ref) do
      {:ok, sid} ->
        with true <- response_event?(event),
             {:queued, state} <-
               queue_behind_phase(state, sid, {:holder, ref, event}, event_bytes(event)) do
          state
        else
          _go -> route_counted_event(state, sid, event)
        end

      :error ->
        state
    end
  end

  defp route_counted_event(state, sid, event) do
    case track_response_length(state, sid, event) do
      {:ok, state} ->
        route_upstream_event(state, sid, event)

      {:malformed, state, reason, upstream_open?} ->
        state
        |> forward_within_length(sid, event)
        |> refuse_malformed_response(sid, reason, upstream_open?)
    end
  end

  # DATA that runs past the declared length: the bytes of it that are still
  # within the length go on before the stream is reset. One event is what a
  # read carried for the stream, several frames joined, so without this the
  # frames that came before the one that breaks the count would be withheld
  # with it, and how much of a malformed response a client got would depend
  # on how the frames fell into reads. No byte past the length is forwarded.
  defp forward_within_length(state, sid, {:data, bytes, _end_stream?}) do
    with {:ok, %{response_length: {declared, received}} = entry} <-
           Map.fetch(state.streams, sid),
         within when within > 0 and within < byte_size(bytes) <- declared - received do
      entry = %{entry | response_length: {declared, declared}}
      state = %{state | streams: Map.put(state.streams, sid, entry)}
      route_upstream_event(state, sid, {:data, binary_part(bytes, 0, within), false})
    else
      _ -> state
    end
  end

  defp forward_within_length(state, _sid, _event), do: state

  # RFC 9113 §8.1.1: a response whose DATA does not add up to its
  # `content-length` is malformed, and an intermediary MUST NOT forward it
  # but treat it as a stream error of type PROTOCOL_ERROR. The request
  # direction is `count_request_length/4`. The count is of the upstream's
  # own DATA against the upstream's own declaration, taken before any spy or
  # transformation touches either.
  #
  # The frame that breaks the count is never forwarded: bytes past the
  # declared length, or the END_STREAM that comes too early. What went
  # before is already with the client, which the RFC allows ("intermediaries
  # might forward incomplete messages before detecting errors"); the reset
  # tells it the response is not whole.
  #
  # A response defined to have no content — to a HEAD request, a 204 or a
  # 304 — may declare a length it does not carry, so it is not counted. A
  # declaration that is not a plain number is left alone.
  defp track_response_length(state, sid, event) do
    case Map.fetch(state.streams, sid) do
      {:ok, entry} ->
        case count_response_length(entry, Map.get(entry, :response_length), event) do
          {:ok, ^entry} -> {:ok, state}
          {:ok, entry} -> {:ok, %{state | streams: Map.put(state.streams, sid, entry)}}
          {:malformed, reason, upstream_open?} -> {:malformed, state, reason, upstream_open?}
        end

      :error ->
        {:ok, state}
    end
  end

  # The final head: start counting against what it declares.
  defp count_response_length(entry, nil, {:headers, decoded, end_stream?}) do
    status = h2_header_value(decoded, ":status")

    declared =
      with false <- is_nil(status) or interim_response_head?(decoded),
           false <- response_without_content?(entry, status),
           {:ok, n} when n >= 0 <- content_length_for(decoded) do
        n
      else
        _ -> nil
      end

    cond do
      is_nil(declared) -> {:ok, entry}
      end_stream? and declared > 0 -> {:malformed, length_mismatch(declared, 0), false}
      true -> {:ok, Map.put(entry, :response_length, {declared, 0})}
    end
  end

  defp count_response_length(entry, {declared, received}, {:data, bytes, end_stream?}) do
    received = received + byte_size(bytes)

    cond do
      received > declared ->
        {:malformed, length_mismatch(declared, received), not end_stream?}

      end_stream? and received < declared ->
        {:malformed, length_mismatch(declared, received), false}

      true ->
        {:ok, Map.put(entry, :response_length, {declared, received})}
    end
  end

  # Trailers end the stream, as `{:trailers, _}` or an end-of-stream HEADERS:
  # the count must be complete by then.
  defp count_response_length(_entry, {declared, received}, {:trailers, _decoded})
       when received < declared,
       do: {:malformed, length_mismatch(declared, received), false}

  defp count_response_length(_entry, {declared, received}, {:headers, _decoded, true})
       when received < declared,
       do: {:malformed, length_mismatch(declared, received), false}

  defp count_response_length(entry, _count, _event), do: {:ok, entry}

  defp length_mismatch(declared, received),
    do: {:response_content_length_mismatch, declared, received}

  defp response_without_content?(entry, status) do
    status in ["204", "304"] or
      h2_header_value(Map.get(entry, :original_decoded) || [], ":method") == "HEAD"
  end

  # The request direction of the same rule (RFC 9113 §8.1.1): the client's
  # DATA must add up to the `content-length` it declared. The HTTP/2 to
  # HTTP/1.1 bridge counts in its translator (`{:content_length_overflow, _,
  # _}` from `H2ToH1Translator`), so a bridged stream is left to it; every
  # other stream the codec keeps — forwarded to a holder, held for body
  # inspection, answered by a mock — is counted here, before its DATA goes
  # anywhere. A head that ends the stream while declaring a body is refused
  # before the stream is dispatched at all.
  defp request_content_length(decoded) do
    case content_length_for(decoded) do
      {:ok, n} when n >= 0 -> n
      _ -> nil
    end
  end

  defp start_request_count(state, sid, declared, false = _end_stream?)
       when is_integer(declared) do
    if Map.has_key?(state.streams, sid) and not bridge_stream?(state, sid) do
      %{state | request_lengths: Map.put(state.request_lengths, sid, {declared, 0})}
    else
      state
    end
  end

  defp start_request_count(state, _sid, _declared, _end_stream?), do: state

  defp count_request_length(state, sid, bytes, end_stream?) do
    case Map.fetch(state.request_lengths, sid) do
      {:ok, {declared, received}} ->
        received = received + bytes

        cond do
          received > declared ->
            {:malformed, {:content_length_overflow, declared, received}}

          end_stream? and received < declared ->
            {:malformed, {:content_length_underflow, declared, received}}

          end_stream? ->
            {:ok, %{state | request_lengths: Map.delete(state.request_lengths, sid)}}

          true ->
            {:ok,
             %{state | request_lengths: Map.put(state.request_lengths, sid, {declared, received})}}
        end

      :error ->
        {:ok, state}
    end
  end

  defp refuse_bodiless_request(state, sid, declared) do
    Logger.warning(
      "[H2HolderCodec] request HEADERS on sid=#{sid} end the stream but declare " <>
        "content-length #{declared}; refusing with PROTOCOL_ERROR (RFC 9113 §8.1.1)"
    )

    state = send_inbound_rst(state, sid, @h2_protocol_error)
    count_refusal(state, "request_content_length")
  end

  # The upstream half is abandoned with CANCEL: the upstream did nothing wrong,
  # it just never gets the rest of a request the proxy will not forward.
  defp refuse_malformed_request(state, sid, reason) do
    warn_length_mismatch("request", sid, reason)

    state = abort_upstream_side(state, sid, h2_cancel())
    state = send_inbound_rst(state, sid, @h2_protocol_error)
    release_stream(state, sid, termination: reason, termination_phase: :request_body)
  end

  defp warn_length_mismatch(message, sid, {_kind, declared, received}) do
    Logger.warning(
      "[H2HolderCodec] #{message} on sid=#{sid} declared content-length #{declared} " <>
        "but its DATA #{if received > declared, do: "exceeds", else: "ends at"} #{received} B; " <>
        "resetting the stream with PROTOCOL_ERROR (RFC 9113 §8.1.1)"
    )
  end

  # A malformed head (an END_STREAM head declaring a body) has not reached
  # the client, so On error can answer it; a length mismatch in the DATA
  # comes after the head and always resets.
  defp refuse_malformed_response(state, sid, reason, upstream_open?) do
    warn_length_mismatch("upstream response", sid, reason)

    after_promotion_failure(
      state,
      sid,
      reason,
      "the upstream sent a malformed response",
      upstream_open?,
      fn state ->
        state =
          if upstream_open?, do: abort_upstream_side(state, sid, @h2_protocol_error), else: state

        state = send_inbound_rst(state, sid, @h2_protocol_error)
        release_stream(state, sid, termination: reason)
      end
    )
  end

  # An upstream event for the client, or behind the stream's pending phase
  # (`queue_behind_phase/4`): the held events a token renewal lets go
  # (`release_held/3`) come this way, and a head among them may start one.
  defp dispatch_to_inbound(state, sid, event) do
    with true <- response_event?(event),
         {:queued, state} <- queue_behind_phase(state, sid, {:inbound, event}, event_bytes(event)) do
      state
    else
      _go -> deliver_to_inbound(state, sid, event)
    end
  end

  defp deliver_to_inbound(state, sid, {:headers, decoded, end_stream?}) do
    # W7.9: an interim (1xx) head is NOT the response — route it around
    # transformations / recording / spy handling straight to the client,
    # exactly like the bridge translator's `:interim_response` event.
    # Pre-fix a 1xx reaching `handle_response_headers` was treated as the
    # final head: a spy-buffered stream stored it as `buffered_headers`
    # (then the real head overwrote it — the 1xx never reached the
    # client), and non-spy streams recorded/spy-injected into the 1xx
    # (pinning `response_status` to 103 via the first-wins capture).
    # A 1xx with END_STREAM is malformed per RFC 9113 §8.1 — let the
    # normal path close the stream out.
    if not end_stream? and interim_response_head?(decoded) do
      emit_interim_response_headers(state, sid, decoded)
    else
      state
      |> cancel_head_timer(sid)
      |> response_head_through_steps(sid, decoded, end_stream?)
    end
  end

  defp deliver_to_inbound(state, sid, {:data, bytes, end_stream?}) do
    handle_response_data(state, sid, bytes, end_stream?)
  end

  defp deliver_to_inbound(state, sid, {:trailers, decoded}) do
    state = finish_cache_fill(state, sid, trailer_pairs(decoded))

    # End-of-stream contract (see send_data_with_flow_control): must not
    # bypass window-queued response DATA — defer until the queue drains.
    send_trailers_respecting_drain(state, sid, decoded)
  end

  defp deliver_to_inbound(state, sid, {:rst_stream, code}) do
    termination = {:upstream_aborted, :upstream_reset}

    after_promotion_failure(
      state,
      sid,
      termination,
      "the upstream reset the stream (code #{code}) before a response head",
      false,
      fn state ->
        state = send_inbound_rst(state, sid, code)
        release_stream(state, sid, termination: termination)
      end
    )
  end

  # Async upstream send failed (holder pending-send overflow — the holder has
  # already RST'd the upstream stream and released its slot). Mirror what the
  # old synchronous `send_data` error handling did: RST the inbound stream and
  # release so the StreamBudget claim + stream entry + recording don't leak.
  defp deliver_to_inbound(state, sid, {:send_error, reason}) do
    Logger.warning(
      "[H2HolderCodec] upstream send_data failed sid=#{sid}: #{inspect(reason)}; releasing stream"
    )

    after_promotion_failure(
      state,
      sid,
      {:send_error, reason},
      "the request could not be sent to the upstream",
      false,
      fn state ->
        state = send_inbound_rst(state, sid, h2_cancel())
        release_stream(state, sid, termination: {:send_error, reason})
      end
    )
  end

  # Same-protocol (H2→H2) request-upload backpressure: the holder has WRITTEN
  # `nbytes` of this stream's request DATA to the upstream socket — at once, or
  # from its `pending` after a WINDOW_UPDATE. Only now does the client get the
  # stream credit for them (see `credit_tracked_data_flow/5`), which chains its
  # upload rate to what the upstream takes, whether the upstream throttles
  # with H2 windows or by not reading its socket.
  defp deliver_to_inbound(state, sid, {:data_sent, nbytes}) do
    case Map.fetch(state.streams, sid) do
      {:ok, entry} ->
        {entry, credit} = release_stream_credit(entry, nbytes)
        state = %{state | streams: Map.put(state.streams, sid, entry)}

        state =
          if credit > 0 do
            state = %{state | flow: H2FlowControl.credit_held(state.flow, sid, credit)}
            maybe_send_window_update(state, sid)
          else
            state
          end

        # A held body uploading (`start_upload/5`) sends its next chunks.
        upload_sent(state, sid, nbytes)

      :error ->
        state
    end
  end

  # The holder's window-exhaustion signals. The credit held until
  # `{:data_sent, _}` already covers the bytes in its `pending`, so there is
  # nothing to withhold or flush here.
  defp deliver_to_inbound(state, _sid, :flow_paused), do: state
  defp deliver_to_inbound(state, _sid, :flow_resumed), do: state

  # W8.6: one monitor per distinct holder pid for this connection's
  # lifetime. A holder that already closed orderly leaves its (now-stale)
  # monitor armed; the eventual `:DOWN` routes through the same scoped
  # abort and finds no affected streams — a no-op.
  defp monitor_holder(state, holder_pid) when is_pid(holder_pid) do
    if Map.has_key?(state.holder_monitors, holder_pid) do
      state
    else
      ref = Process.monitor(holder_pid)
      %{state | holder_monitors: Map.put(state.holder_monitors, holder_pid, ref)}
    end
  end

  defp monitor_holder(state, _), do: state

  # An upstream's GOAWAY stays on the upstream connection. The holder sends
  # this event once per stream it carries, and it has already settled each of
  # them: a stream above the upstream's last id is reset with REFUSED_STREAM
  # (it arrives here as that stream's `{:rst_stream, _}`), the others finish,
  # and the holder takes no new stream. Relaying the frame would tell the
  # client that its connection to the proxy is going away, which it is not: a
  # client connection can carry streams for other upstreams (a relay's carries
  # other clients' streams), and the next stream for this upstream gets a
  # fresh holder.
  defp handle_holder_event(state, _holder_pid, {:goaway, _last_upstream_id, _code}), do: state

  defp handle_holder_event(state, holder_pid, {:closed, reason}) do
    # ONE upstream holder closed (idle reap, upstream GOAWAY, TLS error). An
    # inbound H2 connection can multiplex streams across several holders (per-
    # request authorities via absolute-URI rewrite / h2c forward-proxy) plus
    # bridge and mock streams that use no holder at all. Tearing down the whole
    # inbound connection here would kill all of those healthy streams. Scope the
    # abort to only the streams routed through the dead holder; leave the rest
    # (and the inbound connection) alive.
    affected =
      for {sid, %{handle: %{holder: ^holder_pid}}} <- state.streams, do: sid

    if affected == [] do
      state
    else
      Logger.debug(
        "[H2HolderCodec] holder #{inspect(holder_pid)} closed (#{inspect(reason)}); " <>
          "RST #{length(affected)} affected stream(s)"
      )

      # A stream whose phase is pending takes the close after what the
      # upstream sent before it (`after_phase/3`).
      Enum.reduce(affected, state, fn sid, acc ->
        after_phase(acc, sid, &holder_closed_stream(&1, sid, reason))
      end)
    end
  end

  defp handle_holder_event(state, _holder_pid, {:settings_changed, _diff}), do: state

  defp holder_closed_stream(state, sid, reason) do
    after_promotion_failure(
      state,
      sid,
      {:upstream_closed, reason},
      "the upstream connection closed before a response head",
      false,
      fn state ->
        state = send_inbound_rst(state, sid, @h2_internal_error)
        release_stream(state, sid, termination: {:upstream_closed, reason})
      end
    )
  end

  # RFC 9113 §6.8: GOAWAY's last_stream_id must be the highest-numbered inbound
  # stream the receiver might have taken action on — so a compliant client
  # doesn't retry already-processed (possibly non-idempotent) requests.
  # `Map.keys(state.streams)` only sees streams still OPEN; completed ones are
  # removed by `release_stream/3`, so after N clean exchanges the map may be
  # empty and report 0 — telling the client none of its N requests were handled.
  # `highest_inbound_sid` persists the true high-water mark; the max with the
  # open set is belt-and-suspenders (open sids are always ≤ highest_inbound_sid).
  defp last_processed_inbound_sid(state) do
    open_max =
      case Map.keys(state.streams) do
        [] -> 0
        ids -> Enum.max(ids)
      end

    max(state.highest_inbound_sid, open_max)
  end

  ## ── T026: bridge translator response events ──────────────────────────

  # Credit for the bridge translator's response body: it reads the upstream
  # no further than `@response_credit_bytes` ahead of these. Sent here, where
  # the message leaves the mailbox, and not where the bytes are written or
  # queued: what has to stay bounded is the mailbox, which nothing else
  # counts, while this process is blocked writing to a client that keeps its
  # windows open and does not read. What is queued for a closed window, or
  # behind a pending phase, is bounded by `maybe_signal_bridge_flow/3`.
  defp ack_response_data(state, ref, {:response_data, bytes, _end_stream?})
       when byte_size(bytes) > 0 do
    with {:ok, sid} <- Map.fetch(state.stream_by_ref, ref),
         %{pid: pid} <- bridge_translator_for(state, sid) do
      send(pid, {:response_ack, byte_size(bytes)})
    end

    :ok
  end

  defp ack_response_data(_state, _ref, _event), do: :ok

  # An event of a stream whose phase is pending queues behind it, and is
  # replayed through here (`replay_phase_queue/3`).
  defp handle_translator_event(state, ref, event) do
    case Map.fetch(state.stream_by_ref, ref) do
      {:ok, sid} ->
        with true <- response_event?(event),
             {:queued, state} <-
               queue_behind_phase(state, sid, {:translator, ref, event}, event_bytes(event)) do
          state
        else
          _go -> dispatch_translator_event_to_inbound(state, sid, event)
        end

      :error ->
        state
    end
  end

  defp dispatch_translator_event_to_inbound(state, sid, {:interim_response, decoded}) do
    emit_interim_response_headers(state, sid, decoded)
  end

  # The bridge's H1 upstream connection, for a `key_exchange` condition on
  # the upstream in the response phases: sent before the response head.
  defp dispatch_translator_event_to_inbound(state, sid, {:upstream_key_exchange, value}) do
    case Map.get(state.streams, sid) do
      %{} = entry ->
        %{
          state
          | streams: Map.put(state.streams, sid, Map.put(entry, :upstream_key_exchange, value))
        }

      nil ->
        state
    end
  end

  defp dispatch_translator_event_to_inbound(state, sid, {:response_headers, decoded, end_stream?}) do
    response_head_through_steps(state, sid, decoded, end_stream?)
  end

  defp dispatch_translator_event_to_inbound(state, sid, {:ack_recv, nbytes}) do
    # W2 request-side backpressure: the translator confirmed `nbytes` of inbound
    # request DATA were written to the H1 upstream socket. Move them from unacked
    # to drained and credit the client's WINDOW_UPDATE now — chaining the
    # client's send rate to the upstream's drain rate.
    state = %{state | flow: H2FlowControl.ack_recv(state.flow, sid, nbytes)}

    state
    |> maybe_send_window_update(0)
    |> maybe_send_window_update(sid)
    # A held body uploading to the bridge (`start_upload/5`) feeds its next
    # chunks.
    |> upload_sent(sid, nbytes)
  end

  defp dispatch_translator_event_to_inbound(state, sid, {:response_data, bytes, end_stream?}) do
    handle_response_data(state, sid, bytes, end_stream?)
  end

  defp dispatch_translator_event_to_inbound(state, sid, {:response_trailers, decoded}) do
    # Capture trailers in the stream's recording accumulator before the
    # release-and-emit cycle so they land in `response_trailing_headers`
    # on the http_exchanges row. Skips silently if the stream is gone
    # (race with RST) or has no rec attached (mock-served stream).
    state =
      state
      |> capture_response_trailers_in_rec(sid, decoded)
      |> finish_cache_fill(sid)

    # End-of-stream contract (see send_data_with_flow_control): must not
    # bypass window-queued response DATA — defer until the queue drains.
    send_trailers_respecting_drain(state, sid, decoded)
  end

  # The translator renewed the token of an Authorize step on a 401, or
  # could not; it says so before the response it sends.
  defp dispatch_translator_event_to_inbound(state, sid, {:auth_renewal, outcome}),
    do: update_stream_entry(state, sid, &%{&1 | metadata: put_renewal_fact(&1.metadata, outcome)})

  defp dispatch_translator_event_to_inbound(state, sid, {:exchange_done, _status, _summary}) do
    :telemetry.execute(
      [:alternera, :streaming, :bridge_translator, :exchange, :stop],
      %{system_time: System.system_time()},
      %{tenant_id: state.tenant_id}
    )

    # Only release here when the stream is NOT mid-flow-control-drain. A clean
    # exchange whose response body is still queued in `pending_send` (peer
    # window exhausted) must NOT be torn down now — the WINDOW_UPDATE drain
    # path releases it once the queue empties (same `stream_fully_drained?`
    # guard the response-data handlers use). Releasing prematurely would drop
    # the queued bytes. When the stream IS drained (no body, or an aborted
    # exchange that finalized without a clean end_stream), release here so the
    # entry + StreamBudget claim don't leak; release_stream is idempotent
    # (Map.pop no-ops if the final-DATA handler already released it).
    release_when_end_stream(state, sid, true)
  end

  # `:pool_full` — the H1 upstream pool checkout timed out. The request was
  # ACCEPTED (headers decoded, body possibly consumed) and no response byte
  # has been written (`:pool_full` can only originate from the checkout,
  # before anything reaches the upstream), so answer it like the H1 inbound
  # path answers the same event: a synthesized 503 + Retry-After. A real
  # status is visible to every client uniformly (an RST surfaces as an opaque
  # transport error in non-retrying clients), carries a back-off hint, and
  # lands as a recorded exchange in the monitor. RST(REFUSED_STREAM) remains
  # reserved for admission-time refusals — streams we never accepted.
  # `{:tls_connect_failed, :connect_gate_timeout}` is the same event as
  # `:pool_full` one layer deeper: the node hit its outbound-handshake
  # concurrency bound (TLS connect gate) and the request never reached the
  # upstream — so it gets the same retryable 503 + Retry-After, NOT an
  # INTERNAL_ERROR RST (which tells the client the request failed
  # permanently).
  defp dispatch_translator_event_to_inbound(state, sid, {:exchange_failed, reason})
       when reason == :pool_full or reason == {:tls_connect_failed, :connect_gate_timeout} do
    Logger.warning("[H2HolderCodec] bridge exchange failed sid=#{sid}: #{inspect(reason)}")

    body = "upstream pool exhausted\r\n"
    meta = get_in(state.streams, [sid, :metadata])
    failure = {"unavailable", 503, String.trim(body), reason}

    start_on_error(
      state,
      sid,
      meta,
      failure,
      &answer_bridge_capacity(&1, sid, body, &2),
      ends_upstream?: true
    )
  end

  # The inbound request body never completed — the client went silent
  # (`:inbound_body_timeout`) or dripped under the tenant's rate floor
  # (`:inbound_body_too_slow`, see `BodyRateFloor`). Its fault, on this hop, so
  # it gets the same 408 the H1 door sends: RFC 9113 §8.1 lets a server answer
  # before the request is complete when the response does not depend on the
  # unsent part, then ask the client to stop with RST_STREAM(NO_ERROR) — which
  # the client MUST NOT treat as discarding the response. A bare RST with an
  # error code (the generic clause below) would reach the client as a nameless
  # stream error and land in the recording as a status-less failure; this way
  # both see a 408, and the reason in the log says which kind.
  defp dispatch_translator_event_to_inbound(state, sid, {:exchange_failed, reason})
       when reason in [:inbound_body_timeout, :inbound_body_too_slow] do
    refuse_slow_request_body(state, sid, reason)
  end

  defp dispatch_translator_event_to_inbound(state, sid, {:exchange_failed, reason}) do
    Logger.warning("[H2HolderCodec] bridge exchange failed sid=#{sid}: #{inspect(reason)}")

    # Refusal reasons WE cause (`:no_capacity`) or upstream drain (`:goaway`)
    # stay retryable refusals, RST_STREAM(REFUSED_STREAM). Any other failure
    # of the upstream before the head (a refused dial, no head in time, a
    # closed connection, a head the translator could not read) reaches On
    # error, and without an answer there is answered as the H1 door and the
    # direct H2 path answer it (`refuse_bridge_failure/3`).
    if reason in [:no_capacity, :goaway],
      do: reset_bridge_stream(state, sid, reason),
      else:
        after_promotion_failure(
          state,
          sid,
          reason,
          bridge_failure_message(reason),
          false,
          &refuse_bridge_failure(&1, sid, reason)
        )
  end

  # What On error left for a bridge stream refused for capacity.
  defp answer_bridge_capacity(state, sid, _body, {:answered, stop, outcomes}) do
    state
    |> update_stream_entry(sid, fn entry ->
      Map.update(entry, :metadata, nil, &record_response_outcomes(&1, outcomes))
    end)
    |> answer_response_stream(sid, nil, stop, false)
  end

  defp answer_bridge_capacity(state, sid, body, {:ran, stop, outcomes}) do
    state
    |> update_stream_entry(sid, fn entry ->
      Map.update(entry, :metadata, nil, &record_handler(&1, stop, outcomes))
    end)
    |> refuse_bridge_capacity(sid, body)
  end

  defp answer_bridge_capacity(state, sid, body, :none),
    do: refuse_bridge_capacity(state, sid, body)

  # Map refusal reasons WE cause (`:no_capacity`) or upstream drain
  # (`:goaway`) to RST_STREAM(REFUSED_STREAM) so the request is retryable,
  # rather than blanket INTERNAL_ERROR which tells the client it failed
  # permanently. See `h2_internal_error_for/1`.
  defp reset_bridge_stream(state, sid, reason) do
    state = count_refusal_if_refused(state, reason)
    state = send_inbound_rst(state, sid, h2_internal_error_for(reason))
    release_stream(state, sid, termination: reason)
  end

  # An upstream failure before the response head, with no On error answer:
  # a 502 (504 for no head in time, `after_promotion_type/1`), recorded on
  # the exchange, as the H1 door and the direct H2 path answer the same
  # failure. A reset (INTERNAL_ERROR) reached the client as a nameless stream
  # error. Once the head is the client's, or for a reason that is not the
  # upstream's, nothing can answer in its place: the stream is reset.
  defp refuse_bridge_failure(state, sid, reason) do
    with %{} = entry <- Map.get(state.streams, sid),
         false <- Map.get(entry, :head_sent?, false),
         {:upstream_aborted, kind} <- Termination.classify(reason) do
      {_type, status} = after_promotion_type(kind)
      body = bridge_failure_body(status, kind, Map.get(entry, :upstream_target), reason)
      answer_before_head(state, sid, status, body <> "\r\n", reason)
    else
      _no_answer -> reset_bridge_stream(state, sid, reason)
    end
  end

  defp bridge_failure_body(504, _kind, _target, _reason),
    do: "Gateway timeout - the upstream sent no response head within the read timeout"

  # A dial that failed reads as the other doors write it
  # (`UpstreamFailure.dial_failure_body/3`).
  defp bridge_failure_body(_status, kind, {host, port}, reason)
       when kind in [:upstream_unreachable, :upstream_tls_error],
       do: UpstreamFailure.dial_failure_body(host, port, reason)

  defp bridge_failure_body(_status, _kind, _target, reason),
    do: "Bad Gateway - " <> bridge_failure_message(reason)

  defp bridge_failure_message(reason) when reason in [:recv_timeout, :timeout],
    do: "the upstream sent no response head within the read timeout"

  defp bridge_failure_message(reason),
    do: "the upstream failed: #{UpstreamFailure.describe(reason)}"

  defp refuse_bridge_capacity(state, sid, body) do
    synthesized = [
      {":status", "503"},
      {"retry-after", Integer.to_string(@bridge_retry_after_seconds)},
      {"content-type", "text/plain"},
      {"content-length", Integer.to_string(byte_size(body))}
    ]

    # Fold the synthesized response into the stream's recording accumulator so
    # the emitted exchange row shows the 503 (release_stream below emits it).
    state = capture_response_headers_in_rec(state, sid, synthesized)
    state = capture_response_data_in_rec(state, sid, body)

    # Was the client's request fully received? Needed BEFORE release_stream
    # drops the entry: an early response to an in-progress upload must be
    # followed by RST_STREAM(NO_ERROR) (RFC 7540 §8.1) or the client keeps
    # uploading into a dropped sid — the orphan-DATA branch only credits the
    # connection window, so the client wastes up to a full stream window and
    # then stalls forever with nothing to release it.
    inbound_done? =
      case Map.fetch(state.streams, sid) do
        {:ok, entry} -> Map.get(entry, :inbound_done?, false)
        :error -> true
      end

    state =
      send_bridge_refused(state, sid, 503, body, [
        {"retry-after", Integer.to_string(@bridge_retry_after_seconds)}
      ])

    state = if inbound_done?, do: state, else: send_inbound_rst(state, sid, @h2_no_error)

    # Synthesized head: no upstream head ever existed, so say so explicitly
    # (the captured 503 would otherwise read as a real head).
    release_stream(state, sid,
      termination: {:proxy_refused, :refused_capacity},
      termination_phase: :awaiting_response_head
    )
  end

  ## ── response-head timer (H2→H2, D5) ─────────────────────────────────────

  # A stream promoted to an HTTP/2 upstream waits for the response head at
  # most the tenant's `read_timeout_ms` (or a matched pipeline's
  # `timeout_ms` override), as the H1 pool and the H2→H1 bridge do. Without
  # it a stream the upstream never answers would wait for the inbound
  # connection's idle timeout, which a busy connection never reaches.
  #
  # The wait starts when the client's request is complete, as the H1 pool's
  # read timeout starts once the request is sent: an upstream owes no head
  # for a request it does not have yet, and a client still uploading is the
  # body-idle check's business (408). Until then the timer is `pending`, and
  # `mark_inbound_done/3` starts it.
  defp head_timer(state, sid, metadata, request_done?) do
    ms =
      entry_override(%{metadata: metadata}, :timeout_ms) ||
        Alternera.Settings.get_pool_setting(state.tenant_id, :read_timeout_ms)

    if request_done?, do: start_head_timer(sid, ms), else: %{pending: ms}
  end

  defp start_head_timer(sid, ms) do
    token = make_ref()

    %{
      token: token,
      ms: ms,
      ref: Process.send_after(self(), {:response_head_timeout, sid, token}, ms)
    }
  end

  # A stream that goes before its head stops its head timer, so the mailbox
  # gets no stale timeout.
  defp stop_head_timer(%{head_timer: %{ref: ref}}), do: Process.cancel_timer(ref)
  defp stop_head_timer(_stream), do: :ok

  # The client's request half completed: a pending timer starts.
  defp start_pending_head_timer(state, sid) do
    case get_in(state.streams, [sid, :head_timer]) do
      %{pending: ms} ->
        update_stream_entry(state, sid, &Map.put(&1, :head_timer, start_head_timer(sid, ms)))

      _ ->
        state
    end
  end

  # The final response head arrived (or the stream is going): the timer
  # stops. A 1xx head does not stop it; the final head is still owed.
  defp cancel_head_timer(state, sid) do
    case get_in(state.streams, [sid, :head_timer]) do
      %{ref: ref} ->
        Process.cancel_timer(ref)
        update_stream_entry(state, sid, &Map.delete(&1, :head_timer))

      %{pending: _} ->
        update_stream_entry(state, sid, &Map.delete(&1, :head_timer))

      _ ->
        state
    end
  end

  # The timer fired while the stream still waits for its head: the upstream
  # stream is reset, and On error answers (`timeout`, 504), else the proxy
  # answers 504 as the H1 door does. A timer of a stream that is gone or
  # got its head (another token) is stale and ignored.
  defp response_head_timeout(state, sid, token) do
    case Map.get(state.streams, sid) do
      %{head_timer: %{token: ^token, ms: ms}} = entry ->
        if Map.get(entry, :head_sent?, false) do
          state
        else
          Logger.warning(
            "[H2HolderCodec] sid=#{sid}: no response head from the upstream within #{ms} ms"
          )

          message = "the upstream sent no response head within the read timeout (#{ms} ms)"

          state
          |> abort_upstream_side(sid, @h2_cancel)
          |> update_stream_entry(sid, &Map.delete(&1, :head_timer))
          |> after_promotion_failure(sid, :timeout, message, false, &refuse_head_timeout(&1, sid))
        end

      _stale ->
        state
    end
  end

  defp refuse_head_timeout(state, sid) do
    body = "Gateway timeout - the upstream sent no response head within the read timeout\r\n"
    answer_before_head(state, sid, 504, body, :timeout)
  end

  # The proxy's own answer to a promoted stream whose upstream failed before
  # its head: recorded on the exchange, sent, and the stream released with
  # the failure as its termination.
  defp answer_before_head(state, sid, status, body, termination) do
    synthesized = [
      {":status", Integer.to_string(status)},
      {"content-type", "text/plain"},
      {"content-length", Integer.to_string(byte_size(body))}
    ]

    state = capture_response_headers_in_rec(state, sid, synthesized)
    state = capture_response_data_in_rec(state, sid, body)

    # As `refuse_bridge_capacity/3`: an early answer to an upload still in
    # progress is followed by RST_STREAM(NO_ERROR) (RFC 9113 §8.1).
    inbound_done? =
      case Map.fetch(state.streams, sid) do
        {:ok, entry} -> Map.get(entry, :inbound_done?, false)
        :error -> true
      end

    state = send_bridge_refused(state, sid, status, body)
    state = if inbound_done?, do: state, else: send_inbound_rst(state, sid, @h2_no_error)

    release_stream(state, sid,
      termination: termination,
      termination_phase: :awaiting_response_head
    )
  end

  ## ── inbound request-body floor (streams the codec reads itself) ────────
  #
  # The H2→H1 bridge hands its request body to the translator, which reads it
  # under a `BodyRateFloor` of its own. The streams THIS codec reads — the
  # same-protocol H2→H2 stream, the deferred (body-inspection) stream and the
  # mock-served stream — had no per-stream bound at all: the only clock was
  # the connection idle timeout, which any frame on any stream (or a PING)
  # resets, so one DATA byte per idle window held an upstream stream and a
  # StreamBudget slot for ever, and the tenant's floor did not apply. Frames
  # arrive here as messages rather than blocking reads, so the floor is
  # checked by a timer: armed at the deadline, re-armed for whatever the
  # progress since bought, and answered with the same 408 the other doors
  # send when it finds the deadline passed. The token ties a timer to the
  # arming that scheduled it, so a stream re-armed (promoted out of deferral)
  # or released in between is left alone.
  defp arm_body_floor(_state, _sid, entry, true = _inbound_done?), do: entry

  defp arm_body_floor(state, sid, entry, false = _inbound_done?) do
    # A matched rule's `timeout_ms` override bounds this stream's idle
    # window instead of the tenant's read timeout.
    idle_ms = entry_override(entry, :timeout_ms) || state.body_floor_idle_ms
    floor = BodyRateFloor.new(idle_ms, state.body_min_rate)
    token = make_ref()
    schedule_body_floor_check(sid, token, BodyRateFloor.remaining(floor))
    Map.merge(entry, %{body_floor: floor, body_floor_token: token})
  end

  defp schedule_body_floor_check(sid, token, delay_ms) do
    Process.send_after(self(), {:body_floor_check, sid, token}, delay_ms)
  end

  # Client DATA is progress; END_STREAM retires the floor.
  defp progress_body_floor(entry, _bytes, true = _end_stream?),
    do: Map.drop(entry, [:body_floor, :body_floor_token, :body_floor_paused_at])

  defp progress_body_floor(%{body_floor: %BodyRateFloor{} = floor} = entry, bytes, false),
    do: %{entry | body_floor: BodyRateFloor.progress(floor, bytes)}

  defp progress_body_floor(entry, _bytes, false), do: entry

  # While the holder still has bytes of this stream to write, the client's
  # stream credit is held back (`hold_stream_credit/2`): it may be throttled by
  # US, so its silence is not charged; the paused span is handed back with
  # `exclude/2` once the holder has written everything it was given.
  defp pause_body_floor(%{body_floor: %BodyRateFloor{}} = entry),
    do: Map.put_new(entry, :body_floor_paused_at, BodyRateFloor.now())

  defp pause_body_floor(entry), do: entry

  defp resume_body_floor(
         %{body_floor: %BodyRateFloor{} = floor, body_floor_paused_at: paused_at} = entry
       ) do
    paused_ms = max(BodyRateFloor.now() - paused_at, 0)

    entry
    |> Map.put(:body_floor, BodyRateFloor.exclude(floor, paused_ms))
    |> Map.delete(:body_floor_paused_at)
  end

  defp resume_body_floor(entry), do: entry

  # `held_bytes` — payload handed to the holder whose stream credit waits for
  # `{:data_sent, _}`. `precredited_bytes` — the over-cap inspection prefix,
  # credited on receipt while it was buffered and then sent to the holder
  # ahead of the live DATA: the holder reports it written like any other byte,
  # and that report must not release credit a second time.
  defp hold_stream_credit(entry, 0), do: entry

  defp hold_stream_credit(entry, bytes) do
    entry
    |> Map.update(:held_bytes, bytes, &(&1 + bytes))
    |> pause_body_floor()
  end

  defp release_stream_credit(entry, nbytes) do
    skipped = min(Map.get(entry, :precredited_bytes, 0), nbytes)
    held = Map.get(entry, :held_bytes, 0)
    credit = min(held, nbytes - skipped)

    entry =
      entry
      |> Map.put(:precredited_bytes, Map.get(entry, :precredited_bytes, 0) - skipped)
      |> Map.put(:held_bytes, held - credit)

    entry = if held - credit == 0, do: resume_body_floor(entry), else: entry
    {entry, credit}
  end

  defp check_body_floor(state, sid, token) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{body_floor: %BodyRateFloor{} = floor, body_floor_token: ^token} = entry} ->
        if Map.has_key?(entry, :body_floor_paused_at) do
          # Throttled by us; look again once a full idle window has passed.
          schedule_body_floor_check(sid, token, floor.idle_ms)
          state
        else
          case BodyRateFloor.remaining(floor) do
            0 ->
              refuse_slow_request_body(state, sid, BodyRateFloor.expired_reason(floor))

            remaining ->
              schedule_body_floor_check(sid, token, remaining)
              state
          end
        end

      _ ->
        # Released, retired by END_STREAM, or re-armed since this was scheduled.
        state
    end
  end

  # The inbound request body never completed — the client went silent
  # (`:inbound_body_timeout`) or dripped under the tenant's rate floor
  # (`:inbound_body_too_slow`, see `BodyRateFloor`). Its fault, on this hop, so
  # it gets the same 408 the H1 door sends: RFC 9113 §8.1 lets a server answer
  # before the request is complete when the response does not depend on the
  # unsent part, then ask the client to stop with RST_STREAM(NO_ERROR) — which
  # the client MUST NOT treat as discarding the response. A bare RST with an
  # error code would reach the client as a nameless stream error and land in
  # the recording as a status-less failure; this way both see a 408, and the
  # reason in the log says which kind. Shared by the bridge (whose translator
  # reports the expiry) and the timer check above.
  defp refuse_slow_request_body(state, sid, reason) do
    entry = Map.get(state.streams, sid, %{})
    Logger.warning("[H2HolderCodec] request body refused sid=#{sid}: #{inspect(reason)}")

    # Cancel the upstream half of a same-protocol stream. A bridge translator
    # has already given up by the time its `:exchange_failed` lands here.
    case entry do
      %{handle: handle} when not is_nil(handle) ->
        H2ConnectionHolder.reset_stream(handle, h2_cancel())

      _ ->
        :ok
    end

    # Mid-upload by definition, but read the state rather than assume: the
    # RST(NO_ERROR) is owed only while the client is still sending (§8.1).
    inbound_done? = inbound_done?(state, sid) or Map.get(entry, :inbound_done?, false)

    state =
      if Map.get(entry, :mock_served?, false) do
        # The response already went out; only the upload is left to stop.
        state
      else
        status = BodyRateFloor.refusal_status()
        body = BodyRateFloor.refusal_body(reason)

        synthesized = [
          {":status", Integer.to_string(status)},
          {"content-type", "text/plain"},
          {"content-length", Integer.to_string(byte_size(body))}
        ]

        state
        |> capture_response_headers_in_rec(sid, synthesized)
        |> capture_response_data_in_rec(sid, body)
        |> send_bridge_refused(sid, status, body)
      end

    state = if inbound_done?, do: state, else: send_inbound_rst(state, sid, @h2_no_error)
    release_stream(state, sid, termination: reason, termination_phase: :request_body)
  end

  ## ── send-side flow control + DATA framing ────────────────────────────
  #
  # `send_data_with_flow_control/4` is the single entry point for
  # sending response DATA frames inbound. It splits bytes into chunks
  # capped at the peer's advertised SETTINGS_MAX_FRAME_SIZE (RFC 7540
  # §6.5.2 default 16384) and gates each chunk on
  # `H2FlowControl.consume_send/3`. On `:insufficient_window`, the
  # remaining bytes are queued in `state.pending_send[sid]` and
  # drained on a subsequent WINDOW_UPDATE.
  #
  # The bridge path produces response bytes from H1, which has no
  # flow control. Without this gate, multiple parallel bridge streams
  # could overflow the peer's connection window and trigger a
  # connection abort. The holder path is naturally throttled by its
  # upstream H2 stream window — gating it here is belt-and-braces.
  #
  # End-of-stream handling: callers pass `end_stream?` for the
  # logical end of the response. If all bytes flush synchronously,
  # we send the END_STREAM bit on the final DATA frame. If bytes
  # are queued, END_STREAM rides on the last queued chunk; the
  # caller MUST NOT call `release_stream` until the queue drains
  # (use `stream_fully_drained?/2`).

  # A held body still being read for the stream (`send_body_source/4`)
  # goes first: what comes after it (the live DATA of a response that went
  # over its hold) waits behind it, in the source's `tail`, and is sent
  # once the source is read to its end. The tail is bounded by the
  # upstream's window: its bytes are credited when they are written.
  defp send_data_with_flow_control(state, sid, bytes, end_stream?) do
    case Map.get(Map.get(state, :send_sources, %{}), sid) do
      # A fresh source has no `tail` yet: `Map.merge/2`, not `%{source | …}`,
      # which raised when upstream DATA came before the file was read out.
      %{} = source ->
        put_source(
          state,
          sid,
          Map.merge(source, %{
            tail: [Map.get(source, :tail, []) | bytes],
            end_stream?: source.end_stream? or end_stream?
          })
        )

      nil ->
        send_data_now(state, sid, bytes, end_stream?)
    end
  end

  defp send_data_now(state, sid, bytes, end_stream?) do
    # If a queue already exists for this stream, we must preserve
    # ordering — even an empty end-of-stream marker has to wait
    # behind buffered bytes. Otherwise the END_STREAM frame would
    # fly past queued DATA and the peer would see a truncated
    # response.
    if pending_empty?(state, sid) do
      case try_send_data_chunks(state, sid, bytes, end_stream?) do
        {:sent, state} ->
          state

        {:partial, state, leftover, leftover_es?} ->
          enqueue_pending(state, sid, leftover, leftover_es?)
      end
    else
      enqueue_pending(state, sid, bytes, end_stream?)
    end
  end

  defp pending_empty?(state, sid) do
    case Map.get(state.pending_send, sid) do
      nil -> true
      q -> :queue.is_empty(q)
    end
  end

  # Attempt to send all bytes as DATA frames (max-frame-size capped).
  # Returns `{:sent, state}` if the entire payload flushed, or
  # `{:partial, state, leftover_bytes, end_stream?}` when a chunk
  # couldn't be sent because the peer's send window was exhausted.
  defp try_send_data_chunks(state, sid, <<>>, end_stream?) do
    if end_stream? do
      # Zero-length DATA with END_STREAM consumes no flow-control bytes.
      {:sent, send_inbound(state, encode_frame(0x0, end_stream_flag(), sid, <<>>))}
    else
      {:sent, state}
    end
  end

  # The frames the windows allow go out @max_write_bytes to a write, and the
  # upstream is credited once per write: a 64 KiB piece (a batch of upstream
  # DATA, or a read of the HTTP/1.1 bridge) is four frames at the default
  # frame size, and a write and an `ack_recv` cast per frame cost more than
  # the frames themselves. A larger piece (a held body, a mock, a cached
  # response) is several writes, because the inbound send timeout bounds ONE
  # write: a client has 30 seconds to take each 64 KiB, about 2 KiB/s,
  # where a single write of 4 MiB would ask it for 140 KiB/s and close the
  # connection, with every stream on it, on a client slower than that.
  defp try_send_data_chunks(state, sid, bytes, end_stream?) do
    cap = max_data_frame_size(state)
    {state, frames, sent, rest} = cut_data_frames(state, sid, bytes, end_stream?, cap, [], 0)

    state =
      if sent > 0 do
        state = send_inbound(state, frames)
        # Receive-side backpressure ack: the chunks are on the inbound wire —
        # confirm consumption to the upstream holder so its WINDOW_UPDATE
        # crediting advances. Covers both the immediate-send path and the
        # pending_send drain (drain_pending_for_stream funnels through here),
        # chaining the upstream's crediting to the inbound peer's own window.
        # No-op for bridge / mock streams (no holder handle).
        credit_upstream_sent(state, sid, sent)
      else
        state
      end

    cond do
      rest == <<>> -> {:sent, state}
      # The write limit stopped it, not a window: the next write.
      sent >= @max_write_bytes -> try_send_data_chunks(state, sid, rest, end_stream?)
      true -> {:partial, state, rest, end_stream?}
    end
  end

  # Cuts `bytes` into DATA frames of at most `cap`, consuming send window per
  # frame, until the bytes or the window run out. Returns the frames as
  # iodata, how many payload bytes they carry, and what did not fit.
  #
  # RFC 9113 §6.9.1: a sender MUST NOT send a flow-controlled frame longer
  # than the space available — it does not say to wait until the whole chunk
  # fits. Sizing by `cap` alone and asking `consume_send/3` for exactly that
  # meant a partial window sent NOTHING: the peer got HEADERS and then
  # silence until it credited a full chunk's worth (F19). `available_send/2`
  # is the lesser of the stream and connection windows, floored at 0.
  defp cut_data_frames(state, _sid, <<>>, _end_stream?, _cap, frames, sent),
    do: {state, frames, sent, <<>>}

  defp cut_data_frames(state, _sid, bytes, _end_stream?, _cap, frames, sent)
       when sent >= @max_write_bytes,
       do: {state, frames, sent, bytes}

  defp cut_data_frames(state, sid, bytes, end_stream?, cap, frames, sent) do
    available = H2FlowControl.available_send(state.flow, sid)
    chunk_size = min(byte_size(bytes), min(cap, available))

    # Zero: genuinely blocked (or the stream is no longer tracked). The rest
    # is parked in `pending_send` until a WINDOW_UPDATE credits it.
    with true <- chunk_size > 0,
         {:ok, new_flow} <- H2FlowControl.consume_send(state.flow, sid, chunk_size) do
      <<chunk::binary-size(^chunk_size), rest::binary>> = bytes
      flags = if end_stream? and rest == <<>>, do: end_stream_flag(), else: 0
      frame = encode_frame(0x0, flags, sid, chunk)

      cut_data_frames(
        %{state | flow: new_flow},
        sid,
        rest,
        end_stream?,
        cap,
        [frames | frame],
        sent + chunk_size
      )
    else
      _blocked -> {state, frames, sent, bytes}
    end
  end

  # Receive-side backpressure ack (see H2ConnectionHolder.ack_recv/2): tell
  # the upstream holder that `nbytes` of its dispatched response DATA were
  # actually written to the inbound socket. Holder-path entries carry the
  # stream handle; bridge and mock entries (`handle: nil`) consume from
  # sources with their own backpressure and need no ack. Bytes parked in
  # `pending_send` stay unacked until the WINDOW_UPDATE drain writes them —
  # that is the whole point: upstream crediting chains to the inbound H2
  # client's own flow-control window.
  defp ack_upstream_recv(state, sid, nbytes) when is_integer(nbytes) and nbytes > 0 do
    case Map.get(state.streams, sid) do
      %{handle: handle} when not is_nil(handle) ->
        H2ConnectionHolder.ack_recv(handle, nbytes)

      _ ->
        :ok
    end
  end

  defp ack_upstream_recv(_state, _sid, _nbytes), do: :ok

  # `ack_upstream_recv/3` for `nbytes` written to the client. A streamed
  # response (`uncredited_input`, 046 3a) credits the upstream for the input
  # bytes it took, never more: the bytes a step adds came from no upstream
  # DATA, and crediting them would let the upstream send past its window.
  # Every output byte still to send covers at least one uncredited input byte
  # (dropped input is credited when the step drops it), so the input is
  # credited in full once the body is out.
  defp credit_upstream_sent(state, sid, nbytes) when is_integer(nbytes) and nbytes > 0 do
    case Map.get(state.streams, sid) do
      %{uncredited_input: uncredited} = entry ->
        credit = min(nbytes, uncredited)
        state = ack_sent(state, sid, credit)
        entry = %{entry | uncredited_input: uncredited - credit}
        %{state | streams: Map.put(state.streams, sid, entry)}

      _ ->
        ack_sent(state, sid, nbytes)
    end
  end

  defp credit_upstream_sent(state, _sid, _nbytes), do: state

  # `ack_upstream_recv/3`, or under a cork the same ack kept for `uncork/1`,
  # which sends a holder all its streams' acks in one cast once the frames
  # they stand for are written.
  defp ack_sent(%{cork: cork} = state, sid, nbytes)
       when is_list(cork) and is_integer(nbytes) and nbytes > 0 do
    case Map.get(state.streams, sid) do
      %{handle: %{holder: holder, upstream_stream_id: upstream_sid}} ->
        acks =
          Map.update(
            state.cork_acks,
            holder,
            [{upstream_sid, nbytes}],
            &[{upstream_sid, nbytes} | &1]
          )

        %{state | cork_acks: acks}

      _ ->
        state
    end
  end

  defp ack_sent(state, sid, nbytes) do
    ack_upstream_recv(state, sid, nbytes)
    state
  end

  # True when `sid` is an H2->H1 bridge stream (served by an H2ToH1Translator).
  defp bridge_stream?(state, sid) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{bridge_translator: %{pid: pid}}} when is_pid(pid) -> true
      _ -> false
    end
  end

  # The H2ToH1Translator handle for `sid`, or nil if the stream isn't a bridge
  # stream (or is gone). Used to signal request-side ack crediting and
  # response-side flow pause/resume.
  defp bridge_translator_for(state, sid) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{bridge_translator: %{pid: pid} = t}} when is_pid(pid) -> t
      _ -> nil
    end
  end

  # W2 response-side backpressure: edge-trigger a pause/resume to the bridge
  # translator based on how many response bytes are window-queued for `sid`. The
  # `bridge_flow_paused` set makes pause/resume strictly alternate — the
  # translator (which reads the upstream H1 socket) blocks on `:flow_paused` and
  # resumes on `:flow_resumed`, so a slow inbound H2 client throttles the fast
  # upstream instead of the codec buffering the whole response (or RSTing at the
  # 16 MiB cap). No-op for non-bridge (holder/mock) streams.
  defp maybe_signal_bridge_flow(state, sid, queued_bytes) do
    case bridge_translator_for(state, sid) do
      nil ->
        state

      %{pid: pid} ->
        paused? = MapSet.member?(state.bridge_flow_paused, sid)

        cond do
          not paused? and queued_bytes > @bridge_pause_high_water ->
            send(pid, :flow_paused)
            emit_bridge_flow(state, sid, :flow_paused, queued_bytes)
            %{state | bridge_flow_paused: MapSet.put(state.bridge_flow_paused, sid)}

          paused? and queued_bytes <= @bridge_pause_low_water ->
            send(pid, :flow_resumed)
            emit_bridge_flow(state, sid, :flow_resumed, queued_bytes)
            %{state | bridge_flow_paused: MapSet.delete(state.bridge_flow_paused, sid)}

          true ->
            state
        end
    end
  end

  defp emit_bridge_flow(state, sid, event, queued_bytes) do
    :telemetry.execute(
      [:alternera, :streaming, :bridge, event],
      %{system_time: System.system_time(), queued_bytes: queued_bytes},
      %{tenant_id: state.tenant_id, inbound_stream_id: sid}
    )
  end

  # A header block for the client: one HEADERS frame, or HEADERS followed by
  # CONTINUATION frames when the block is larger than the client's
  # SETTINGS_MAX_FRAME_SIZE (RFC 9113 §4.2, §6.10). One oversized frame is a
  # connection error on the client's side, which ends every other stream of
  # the connection, and how large a response head is is the upstream's
  # choice. The frames are handed to `send_inbound/2` as one write, so no
  # other frame can land between them.
  defp headers_frames(state, sid, header_block, end_stream?) do
    H2FrameRouter.encode_headers_with_continuation(
      sid,
      header_block,
      end_stream?,
      max_data_frame_size(state)
    )
  end

  defp max_data_frame_size(%{peer_max_frame_size: n}) when is_integer(n),
    do: clamp_max_frame_size(n)

  defp max_data_frame_size(_), do: @rfc_min_max_frame_size

  defp clamp_max_frame_size(n)
       when is_integer(n) and n >= @rfc_min_max_frame_size and n <= @rfc_max_max_frame_size,
       do: n

  defp clamp_max_frame_size(_), do: @rfc_min_max_frame_size

  # RFC 9113 §6.5.2 value ranges — shared with H2ConnectionHolder so both
  # directions enforce the same ranges.
  defp validate_settings(settings), do: H2FrameRouter.validate_settings(settings)

  defp enqueue_pending(state, sid, bytes, end_stream?) do
    already_queued = Map.get(state.pending_send_bytes, sid, 0)
    bytes_queued = already_queued + byte_size(bytes)
    connection_queued = state.pending_send_total + byte_size(bytes)

    weighed = queued_input(state, sid, bytes_queued)

    # What a queue weighs is at most its bytes, so the walk over every queue
    # that weighs them is needed only once the bytes alone pass the cap. It
    # used to run at every enqueue, which made filling N queues cost N².
    connection_weighed =
      if connection_queued > state.max_pending_send_per_connection,
        do: queued_input_total(state, sid, bytes_queued),
        else: connection_queued

    if weighed > state.max_pending_send_per_stream or
         connection_weighed > state.max_pending_send_per_connection do
      # `weighed` is what the caps compare: below the queued bytes for a
      # streamed response, whose added bytes do not count.
      Logger.warning(
        "[H2HolderCodec] pending_send overflow sid=#{sid} queued=#{bytes_queued} " <>
          "connection=#{connection_queued} weighed=#{weighed} " <>
          "connection_weighed=#{connection_weighed}; aborting stream"
      )

      :telemetry.execute(
        [:alternera, :streaming, :send_queue, :overflow],
        %{
          system_time: System.system_time(),
          bytes_queued: bytes_queued,
          connection_bytes_queued: connection_queued
        },
        %{tenant_id: state.tenant_id, inbound_stream_id: sid}
      )

      state = send_inbound_rst(state, sid, h2_cancel())
      # The upstream half is still open (the queued bytes came FROM it) —
      # reset it so the holder slot / unacked recv bytes don't leak, or
      # kill the bridge translator so its H1 worker is returned.
      state = abort_upstream_side(state, sid, h2_cancel())
      release_stream(state, sid, termination: {:proxy_refused, :refused_capacity})
    else
      queue = Map.get(state.pending_send, sid, :queue.new())
      queue = :queue.in({bytes, end_stream?}, queue)

      %{
        state
        | pending_send: Map.put(state.pending_send, sid, queue),
          pending_send_bytes: Map.put(state.pending_send_bytes, sid, bytes_queued),
          pending_send_total: connection_queued
      }
      |> watch_send_stall(sid, already_queued)
      |> maybe_signal_bridge_flow(sid, bytes_queued)
    end
  end

  # What the caps weigh: the queued bytes, except that a streamed response
  # counts only the upstream input behind them (`credit_upstream_sent/3`).
  # The upstream's window bounds that input as it bounds a plain response's
  # queue; the bytes a step adds on top are the step's, and would otherwise
  # reset a stream whose peers both kept to their windows.
  defp queued_input(state, sid, queued) do
    case Map.get(state.streams, sid) do
      %{uncredited_input: uncredited} -> min(queued, uncredited)
      _ -> queued
    end
  end

  defp queued_input_total(state, sid, queued) do
    state.pending_send_bytes
    |> Map.put(sid, queued)
    |> Enum.reduce(0, fn {s, n}, acc -> acc + queued_input(state, s, n) end)
  end

  ## ── stalled response queues ────────────────────────────────────────────
  #
  # Bytes sit in `pending_send` because the CLIENT's flow-control window is
  # closed, and only the client can open it. One that never does used to keep
  # the bytes, the stream's upstream side (an H1 pool worker blocked in the
  # bridge translator, or a slot and unacknowledged window on a shared
  # upstream H2 connection) and the stream entry for as long as it kept the
  # connection alive, which a PING inside the idle timeout does. The bound is
  # the one a blocked WRITE to the same client already has: a queue that has
  # sent nothing for `send_stall_ms` (`inbound_send_timeout_ms`, 30 s) gets
  # its stream reset and its upstream side aborted. The connection stays.
  #
  # One timer per stream with a queue, not one per send: `drain_pending_for_stream/2`
  # only stamps the time, and the timer re-arms itself for what is left.
  #
  # Progress is a frame's worth of bytes (`@min_send_progress_bytes`) or the
  # queue emptying, not any byte. Any byte used to do: a client that opened
  # its window by one byte inside each `send_stall_ms` kept the stream, and
  # the H1 pool worker or upstream slot behind it, for as long as it went on.
  # The entry is `{stamp_ms, bytes_sent_since_stamp}`.

  # A queue that just went from empty to holding bytes starts its clock.
  defp watch_send_stall(state, sid, 0 = _already_queued) do
    if not Map.has_key?(state.pending_send_progress, sid),
      do: Process.send_after(self(), {:send_stall_check, sid}, state.send_stall_ms)

    stamp_send_progress(state, sid)
  end

  defp watch_send_stall(state, _sid, _already_queued), do: state

  defp note_send_progress(state, sid, sent) when sent > 0 do
    case Map.fetch(state.pending_send_progress, sid) do
      {:ok, {stamp, drained}} ->
        drained = drained + sent

        if drained >= @min_send_progress_bytes or pending_empty?(state, sid) do
          stamp_send_progress(state, sid)
        else
          %{
            state
            | pending_send_progress: Map.put(state.pending_send_progress, sid, {stamp, drained})
          }
        end

      :error ->
        state
    end
  end

  defp note_send_progress(state, _sid, _sent), do: state

  defp stamp_send_progress(state, sid) do
    now = System.monotonic_time(:millisecond)
    %{state | pending_send_progress: Map.put(state.pending_send_progress, sid, {now, 0})}
  end

  defp check_send_stall(state, sid) do
    {stamp, _drained} = Map.get(state.pending_send_progress, sid, {0, 0})
    idle_ms = System.monotonic_time(:millisecond) - stamp

    cond do
      not Map.has_key?(state.pending_send_progress, sid) ->
        state

      pending_empty?(state, sid) ->
        %{state | pending_send_progress: Map.delete(state.pending_send_progress, sid)}

      idle_ms < state.send_stall_ms ->
        Process.send_after(self(), {:send_stall_check, sid}, state.send_stall_ms - idle_ms)
        state

      true ->
        bytes_queued = Map.get(state.pending_send_bytes, sid, 0)

        Logger.warning(
          "[H2HolderCodec] sid=#{sid}: #{bytes_queued} response bytes queued behind the " <>
            "client's flow-control window sent nothing for #{state.send_stall_ms}ms; " <>
            "resetting the stream"
        )

        :telemetry.execute(
          [:alternera, :streaming, :send_queue, :stalled],
          %{system_time: System.system_time(), bytes_queued: bytes_queued},
          %{tenant_id: state.tenant_id, inbound_stream_id: sid}
        )

        state
        |> send_inbound_rst(sid, h2_cancel())
        |> abort_upstream_side(sid, h2_cancel())
        |> release_stream(sid, termination: {:client_aborted, :inbound_send_failed})
    end
  end

  # Every queue that can send now drains; a queue whose next chunk has no
  # window to go into (its stream's, or the connection's once that is spent)
  # is passed over without being touched, and the walk stops once the
  # connection window is spent. It used to pop and re-queue every queue, so
  # one WINDOW_UPDATE(0, 1) cost work in proportion to every response
  # waiting behind a closed stream window. Returns how many queues it passed
  # over, which the caller charges (`charge_futile_window_update/2`).
  defp drain_all_pending(state) do
    walk_pending(state, :maps.iterator(state.pending_send), 0)
  end

  defp walk_pending(state, iterator, skipped) do
    case :maps.next(iterator) do
      :none ->
        {state, skipped}

      {sid, _snapshot, next} ->
        case :queue.peek(Map.get(state.pending_send, sid, :queue.new())) do
          {:value, {bytes, _end_stream?}} when byte_size(bytes) > 0 ->
            cond do
              state.flow.connection_send <= 0 ->
                {state, skipped}

              H2FlowControl.available_send(state.flow, sid) == 0 ->
                walk_pending(state, next, skipped + 1)

              true ->
                state |> drain_pending_for_stream(sid) |> walk_pending(next, skipped)
            end

          _empty_or_end_only ->
            state |> drain_pending_for_stream(sid) |> walk_pending(next, skipped)
        end
    end
  end

  # A connection WINDOW_UPDATE costs the queues it passed over, one frame of
  # the control-frame allowance per `@futile_window_walk` of them. A client
  # with a page's worth of streams waiting on their own windows is never
  # charged, while one that keeps thousands of responses behind closed
  # stream windows and sends WINDOW_UPDATE(0, 1) without end (with a
  # one-byte credit on some stream or not) spends the allowance in a few
  # frames.
  defp charge_futile_window_update(state, skipped) when skipped >= @futile_window_walk,
    do: charge_control_frames(state, div(skipped, @futile_window_walk))

  defp charge_futile_window_update(state, _skipped), do: state

  # Emit a trailers / final-HEADERS block carrying END_STREAM, honoring the
  # `pending_send` drain contract: when response DATA is still window-queued
  # for this stream, the block is deferred into `pending_trailers` and emitted
  # by `drain_pending_for_stream/2` once the queue empties; only then is the
  # stream released. Emitting immediately would reorder the END_STREAM
  # HEADERS ahead of queued DATA, and `release_stream` would drop the queue.
  defp send_trailers_respecting_drain(state, sid, decoded) do
    if stream_fully_drained?(state, sid) do
      emit_end_stream_headers_now(state, sid, decoded)
    else
      defer_end_stream_headers(state, sid, decoded)
    end
  end

  defp defer_end_stream_headers(state, sid, decoded) do
    # Deferring the END_STREAM head means the exchange is COMPLETE and only
    # the flow-control drain remains — release the budget claim here, at the
    # choke point, so EVERY deferral path frees it (a hand-placed call at
    # one client missed the spy-buffered holder-trailers route and leaked
    # phantom claims through the whole drain — 2026-07-10 review finding).
    state = release_budget_claim_early(state, sid)
    %{state | pending_trailers: Map.put(state.pending_trailers, sid, decoded)}
  end

  # Encode + send the deferred block and release the stream. HPACK encoding
  # happens HERE (emission time, wire order) — encoding at deferral time would
  # desync the peer's decoder if another stream's HEADERS went out in between.
  defp emit_end_stream_headers_now(state, sid, decoded) do
    case H2HpackCodecPair.encode(state.hpack, decoded) do
      {:ok, header_block, hpack} ->
        frame = headers_frames(state, sid, header_block, true)
        state = %{state | hpack: hpack}
        state = send_inbound(state, frame)
        release_stream(state, sid)
    end
  end

  defp maybe_emit_pending_trailers(state, sid) do
    case Map.fetch(state.pending_trailers, sid) do
      {:ok, decoded} ->
        state = %{state | pending_trailers: Map.delete(state.pending_trailers, sid)}
        emit_end_stream_headers_now(state, sid, decoded)

      :error ->
        state
    end
  end

  defp drain_pending_for_stream(state, sid) do
    queue = Map.get(state.pending_send, sid, :queue.new())

    case :queue.out(queue) do
      {:empty, _} ->
        # Queue drained — a held body still being read (`send_body_source/4`)
        # refills it; otherwise, if an end-of-stream HEADERS block (trailers)
        # was deferred behind it, emit it now and release the stream.
        if Map.has_key?(Map.get(state, :send_sources, %{}), sid),
          do: pump_source(state, sid),
          else: maybe_emit_pending_trailers(state, sid)

      {{:value, {bytes, es?}}, rest} ->
        # Pop the head, attempt to send. If it partially sends, the leftover
        # gets re-queued at the FRONT (`:queue.in_r`) — tail-enqueue would
        # reorder it behind later chunks and truncate the response.
        state = put_pending_queue(state, sid, rest, -byte_size(bytes))

        case try_send_data_chunks(state, sid, bytes, es?) do
          {:sent, state} ->
            state = note_send_progress(state, sid, byte_size(bytes))

            # Made progress; keep draining. If this entry was the logical
            # end-of-stream and the queue is now empty, also release the stream.
            state =
              if es? and pending_empty?(state, sid),
                do: release_stream(state, sid),
                else: state

            drain_pending_for_stream(state, sid)

          {:partial, state, leftover, leftover_es?} ->
            # Window exhausted mid-chunk; re-prepend the leftover (and restore
            # its bytes to the running counter — we only sent `bytes - leftover`).
            front = Map.get(state.pending_send, sid, :queue.new())
            front = :queue.in_r({leftover, leftover_es?}, front)

            state
            |> put_pending_queue(sid, front, byte_size(leftover))
            |> note_send_progress(sid, byte_size(bytes) - byte_size(leftover))
        end
    end
  end

  # Store a stream's pending-send queue and adjust its running byte counter by
  # `delta`. Keeps `pending_send` and `pending_send_bytes` in lockstep so the
  # cap check stays O(1) and accurate.
  defp put_pending_queue(state, sid, queue, delta) do
    old_count = Map.get(state.pending_send_bytes, sid, 0)
    new_count = max(old_count + delta, 0)

    %{
      state
      | pending_send: Map.put(state.pending_send, sid, queue),
        pending_send_bytes: Map.put(state.pending_send_bytes, sid, new_count),
        pending_send_total: state.pending_send_total + new_count - old_count
    }
    |> maybe_signal_bridge_flow(sid, new_count)
  end

  # A stream is fully drained when no response DATA is window-queued AND no
  # end-of-stream HEADERS block is deferred behind that queue.
  defp stream_fully_drained?(state, sid) do
    pending_empty?(state, sid) and not Map.has_key?(state.pending_trailers, sid) and
      not Map.has_key?(Map.get(state, :send_sources, %{}), sid)
  end

  # Single decision point for "the response's END_STREAM has been produced":
  # a fully-drained stream is torn down now; one still window-queued keeps
  # its entry for the drain but frees its budget claim immediately (see
  # release_budget_claim_early). Every end-stream-producing path MUST route
  # through this (or through defer_end_stream_headers, which handles the
  # deferred-HEADERS variant) — hand-encoding the decision at call sites is
  # how the spy-trailers path leaked phantom claims (2026-07-10 review).
  defp release_when_end_stream(state, _sid, false), do: state

  defp release_when_end_stream(state, sid, true) do
    if stream_fully_drained?(state, sid) do
      release_stream(state, sid)
    else
      release_budget_claim_early(state, sid)
    end
  end

  # Release ONLY the StreamBudget claim, keeping the stream entry alive.
  #
  # The claim counts client-driven concurrency the proxy is actively
  # WORKING on (FR-016a). Once the exchange has produced its END_STREAM,
  # the translator and pool worker are free — but the entry may outlive
  # that moment by seconds while `pending_send` drains through the peer's
  # flow-control window and a saturated codec's mailbox. Charging the
  # budget through that tail inflates the active count with "phantom"
  # streams (measured ~3k at 200-conn plaintext Overload, 2026-07-10:
  # small responses + the client's default 64KiB connection window queue
  # most final frames, and drain releases lag behind the wire), refusing
  # replacement streams from compliant clients at exactly budget/budget.
  #
  # Idempotent with the final teardown: this flips the entry's `claimed?`
  # to false, which `release_stream/3` checks before releasing — each
  # claim is released exactly once whichever path runs first.
  defp release_budget_claim_early(state, sid) do
    case Map.get(state.streams, sid) do
      %{claimed?: true} = stream ->
        :ok = StreamBudget.release_stream(state.tenant_id)
        %{state | streams: Map.put(state.streams, sid, Map.put(stream, :claimed?, false))}

      _ ->
        state
    end
  end

  ## ── release ────────────────────────────────────────────────────────────

  # Abort a stream's UPSTREAM side before releasing it mid-flight.
  # `release_stream/3` itself never touches upstream, so any caller that
  # tears a stream down while the upstream half is still open must do this
  # first (mirrors the inbound-RST_STREAM handler):
  #
  #   * holder-backed entry — `H2ConnectionHolder.reset_stream/2` (cast,
  #     error-tolerant) so the holder frees its slot and credits
  #     dispatched-but-unacked recv bytes back to the shared connection
  #     window (`credit_unacked_on_release`). Without it the slot leaks and
  #     the connection window starves.
  #   * bridge-backed entry — kill the translator so its H1 pool checkout
  #     is returned immediately, and track the pid in `dying_translators`
  #     so the trapped EXIT drains quietly.
  #   * mock / deferred entries — nothing upstream to abort.
  #
  # NOT needed on paths where the upstream side already ended (upstream
  # END_STREAM/RST/send_error, holder closed, translator exchange_done/
  # exchange_failed).
  defp abort_upstream_side(state, sid, code) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{handle: handle}} when not is_nil(handle) ->
        H2ConnectionHolder.reset_stream(handle, code)
        state

      {:ok, entry} ->
        case Map.get(entry, :bridge_translator) do
          %{pid: pid} = translator when is_pid(pid) ->
            kill_bridge_translator(translator)
            %{state | dying_translators: MapSet.put(state.dying_translators, pid)}

          _ ->
            state
        end

      :error ->
        state
    end
  end

  # `opts` (feature 038):
  #   * `termination: term` — how the exchange ended, when not delivered: a
  #     client `{:rst_stream, code}`, an upstream/holder failure term, a
  #     `{termination, reason}` pair. Absent ⇒ delivered. Threaded into the
  #     recording ctx, which both labels the row and makes `Recording.emit/2`
  #     bypass the rate-limit gate (non-delivered rows must always land).
  #   * `termination_phase:` — optional hint; otherwise derived from whether a head
  #     was captured and whether the client had finished its request half.
  # A stream an On error answered after an upstream failure ends with that
  # failure as its termination unless `opts` names another
  # (`on_error_handled/3`'s `upstream_termination`).
  defp release_stream(state, sid, opts \\ []) do
    case Map.pop(state.streams, sid) do
      {nil, _} ->
        state

      {stream, streams} ->
        # A cache container this stream was filling (spec 062 R6): this
        # process serves other streams and lives on, so the flight's
        # waiters are sent on here rather than when it dies. A response
        # cache's fill not stored by now is given up (S3).
        release_cache_flights(stream_record_id(state, sid))
        PipelineHook.abandon_response_fills(stream_exchange(state, sid))
        abort_stream_filters(stream, "the stream ended before its body did")
        opts = with_answered_failure(opts, stream)
        stop_head_timer(stream)
        state = stop_pending_decision(state, stream)
        state = stop_pending_phase(state, stream)
        release_held_claims(stream)
        state = drop_source(state, sid)

        # Stream completion is request activity for the idle-at-close metric.
        state = %{state | last_activity_mono: System.monotonic_time(:microsecond)}

        # Remember that this identifier is spent. `:we_reset` / `:peer_reset`
        # already recorded for this sid win — see `remember_closed_sid/3`.
        #
        # `:completed` is claimed ONLY when the client had finished its request
        # half. If we release while it is still uploading (an early mock or
        # rule response), the client is not at fault for the bytes still in
        # flight, so those are ignored rather than answered.
        # A caller that already consumed the `inbound_done_sids` mark (the
        # client-RST handler, via `remember_closed_sid/3`) passes what it saw.
        request_done? =
          Keyword.get_lazy(opts, :request_done?, fn ->
            MapSet.member?(state.inbound_done_sids, sid) or
              Map.get(stream, :inbound_done?, false)
          end)

        how = if request_done?, do: :completed, else: :we_reset
        state = remember_closed_sid(state, sid, how)
        state = %{state | inbound_done_sids: MapSet.delete(state.inbound_done_sids, sid)}

        # FR-016a: release the StreamBudget claim exactly once per
        # claimed stream. `claimed?` is set true by open_upstream_stream;
        # streams that never got a claim (e.g. cleanup paths for streams
        # we RST'd before claiming) carry false.
        if Map.get(stream, :claimed?, false) do
          :ok = StreamBudget.release_stream(state.tenant_id)
        end

        # Emit recorded exchange before dropping the stream entry.
        # No-op when no rec was attached (e.g. a release path that
        # never reached do_open_upstream_stream).
        # Feature 038, step 2: response bytes captured into the recording but
        # still queued behind the client's window were never delivered. Read
        # BEFORE the queue is dropped below.
        undelivered = Map.get(state.pending_send_bytes, sid, 0)

        emit_recording(
          state,
          sid,
          stream,
          opts
          |> Keyword.put(:request_done?, request_done?)
          |> Keyword.put(:undelivered_bytes, undelivered)
        )

        # Free the InspectionBuffer's decompressor (a zlib port resource) if
        # this stream was still deferred — a completed buffer has already been
        # released and its entry rebuilt without the buffer, so only the
        # never-completed (RST/teardown mid-upload) case needs this.
        release_inspection_buffer(stream)
        release_held_bodies(stream)

        # W2: fold any dispatched-but-unacked inbound request bytes (a bridge
        # stream torn down mid-upload) into the connection-level accounting
        # BEFORE dropping the stream's flow bookkeeping — otherwise the shared
        # inbound connection recv window leaks. No-op for streams that never
        # recorded unacked bytes (holder / mock / same-protocol).
        credited_flow = H2FlowControl.credit_unacked_on_release(state.flow, sid)

        flow = %{
          credited_flow
          | stream_send: Map.delete(credited_flow.stream_send, sid),
            stream_recv: Map.delete(credited_flow.stream_recv, sid),
            stream_drained: Map.delete(credited_flow.stream_drained, sid)
        }

        # Deferred / mock stream entries carry `ref: nil`; guard the
        # `stream_by_ref` delete so a nil key can never collide with a real
        # entry (defensive — nil is not inserted as a key today).
        stream_by_ref =
          if is_nil(stream.ref),
            do: state.stream_by_ref,
            else: Map.delete(state.stream_by_ref, stream.ref)

        new_state = %{
          state
          | streams: streams,
            stream_by_ref: stream_by_ref,
            flow: flow,
            pending_send: Map.delete(state.pending_send, sid),
            pending_send_bytes: Map.delete(state.pending_send_bytes, sid),
            pending_send_total:
              state.pending_send_total - Map.get(state.pending_send_bytes, sid, 0),
            pending_send_progress: Map.delete(state.pending_send_progress, sid),
            pending_meta: Map.delete(state.pending_meta, sid),
            pending_trailers: Map.delete(state.pending_trailers, sid),
            request_lengths: Map.delete(state.request_lengths, sid),
            bridge_flow_paused: MapSet.delete(state.bridge_flow_paused, sid)
        }

        # The release credit may have pushed the connection drained count past
        # the WINDOW_UPDATE threshold — flush it so the client isn't left short
        # a window it will never otherwise be credited (best-effort; no-op below
        # threshold or on an already-closing connection).
        new_state = maybe_send_window_update(new_state, 0)

        # W8.10: a client-GOAWAY'd connection closes once its last in-flight
        # stream drains.
        if new_state.inbound_goaway? and new_state.open? and
             map_size(new_state.streams) == 0 do
          close(new_state, :inbound_goaway)
        else
          new_state
        end
    end
  end

  # Release the decompressor backing a still-deferred stream's InspectionBuffer.
  # Only deferred entries that never reached `InspectionBuffer.complete/1` hold
  # a live decompressor here; everything else is a no-op.
  defp release_inspection_buffer(%{deferred?: true, inspection_buffer: buf})
       when not is_nil(buf) do
    InspectionBuffer.release(buf)
    :ok
  end

  defp release_inspection_buffer(_), do: :ok

  ## ── recording helpers ─────────────────────────────────────────────────

  # A deferred stream carries no accumulator yet (`rec: nil`), so the guards
  # match the trailers variant below.
  defp capture_response_headers_in_rec(state, sid, decoded) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{rec: rec} = entry} when not is_nil(rec) ->
        new_rec = Recording.capture_response_headers(rec, decoded)
        %{state | streams: Map.put(state.streams, sid, %{entry | rec: new_rec})}

      _ ->
        state
    end
  end

  defp capture_response_trailers_in_rec(state, sid, decoded) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{rec: rec} = entry} when not is_nil(rec) ->
        new_rec = Recording.capture_response_trailers(rec, decoded)
        %{state | streams: Map.put(state.streams, sid, %{entry | rec: new_rec})}

      _ ->
        state
    end
  end

  defp capture_response_data_in_rec(state, _sid, <<>>), do: state

  defp capture_response_data_in_rec(state, sid, bytes) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{rec: rec} = entry} when not is_nil(rec) ->
        new_rec = Recording.capture_response_data(rec, bytes)
        %{state | streams: Map.put(state.streams, sid, %{entry | rec: new_rec})}

      _ ->
        state
    end
  end

  # Build the auto-mock dedup/match request_data from the ORIGINAL client
  # headers (pre-rewrite). `nil` when no original was captured — dispatch then
  # skips dedup, preserving prior behaviour rather than keying on the rewritten
  # target.
  defp auto_mock_request_data(state, stream) do
    case Map.get(stream, :original_decoded) do
      nil -> nil
      original_decoded -> build_pipeline_request(state, original_decoded)
    end
  end

  defp emit_recording(state, sid, stream, opts)

  defp emit_recording(_state, _sid, %{rec: nil}, _opts), do: :ok
  defp emit_recording(_state, _sid, stream, _opts) when not is_map_key(stream, :rec), do: :ok

  defp emit_recording(state, sid, %{rec: rec} = stream, opts) do
    ctx = build_h2_recording_ctx(state, sid, stream, opts)

    case Recording.emit(rec, ctx, view: :lazy) do
      # A pipeline's answer is not the upstream's: no mock or spy capture,
      # but a pipeline test may be captured from it (spec 067 FR-050).
      {:ok, view} = result when is_map_key(stream, :pipeline_stop) ->
        # Not an On error answer to an upstream failure: a stub cannot hold it.
        if match?(%{status: :respond}, stream.pipeline_stop) and
             not match?(%{upstream_failure: true}, stream.pipeline_stop) do
          TestHook.dispatch(
            view,
            rec.request_headers,
            state.tenant_id,
            auto_mock_request_data(state, stream),
            state.reverse,
            stream_auth_info(state, sid),
            only: [:pipeline]
          )
        end

        result

      {:ok, view} = result ->
        # H2 inbound parity with H1PoolForwarder: when the request
        # carried ALTERNERA-TEST-{CREATE,UPDATE,DELETE} headers,
        # fire the auto-mock side effect against the recorded view.
        # The H2-decoded headers include pseudo-headers (`:method`,
        # `:path`, etc.) — TestMatcher.check_test_header uppercases
        # keys and only matches the ALTERNERA-TEST-* names, so
        # the pseudos are harmless.
        TestHook.dispatch(
          view,
          rec.request_headers,
          state.tenant_id,
          auto_mock_request_data(state, stream),
          state.reverse,
          stream_auth_info(state, sid)
        )

        result

      other ->
        other
    end
  end

  defp put_termination(base, _stream, nil, _phase, _request_done?), do: base

  defp put_termination(base, stream, termination, phase, request_done?) do
    base
    |> Map.put(:termination, Termination.classify(termination))
    |> Map.put(:termination_phase, phase || h2_phase_hint(stream, request_done?))
  end

  # No upstream head captured AND the client had not finished its request
  # half ⇒ the exchange died while the client was still uploading. Anything
  # else is left for Recording to derive from the captured head.
  defp h2_phase_hint(%{rec: %{first_byte_mono: nil}}, false), do: :request_body
  defp h2_phase_hint(_stream, _request_done?), do: nil

  # Who ended every stream still open when the CONNECTION closed.
  defp cleanup_termination(:inbound_closed), do: {:client_aborted, :inbound_closed}
  defp cleanup_termination(:inbound_goaway), do: {:client_aborted, :inbound_closed}
  defp cleanup_termination({:inbound_error, _}), do: {:client_aborted, :inbound_closed}

  defp cleanup_termination({kind, _})
       when kind in [
              :protocol_error,
              :inbound_parse_error,
              :hpack_error,
              :settings_error,
              :flow_control_error
            ],
       do: {:proxy_refused, :protocol_error}

  defp cleanup_termination(reason), do: Termination.classify(reason)

  # What a synthesized refusal status says about who ended the exchange, for
  # refusal sites that hold no more specific reason term.
  defp termination_for_status(403), do: {:proxy_refused, :refused_policy}
  defp termination_for_status(503), do: {:proxy_refused, :refused_capacity}
  defp termination_for_status(502), do: {:upstream_aborted, :upstream_unreachable}
  defp termination_for_status(_), do: {:proxy_error, :internal_error}

  defp build_h2_recording_ctx(state, sid, stream, opts) do
    base = %{
      tenant_id: state.tenant_id,
      client_ip: state.client_ip,
      inbound_connection_id: state.inbound_connection_id,
      # `outbound_connection_id` links the http_exchange row to the pooled
      # H2ConnectionHolder's `outbound_connections` row. The codec records
      # the holder's id when the stream is opened (via the handle returned
      # by `H2ConnectionHolder.open_stream/3`); without this every H2
      # streaming exchange would land with `outbound_connection_id: nil`,
      # breaking FR-033a/b's "ONE outbound row, multiple exchanges linked"
      # assertion.
      outbound_connection_id: Map.get(stream, :outbound_connection_id),
      alpn_protocol: alpn_for_entry(state.entry_point),
      stream_id: sid,
      multiplexed?: state.streams_total > 1,
      client_protocol: "HTTP/2",
      record_exchange: recording(state),
      redact_credentials: redact_credentials?(state),
      # Who the stream is from, as `H1PoolForwarder` records it: the
      # client and method on the forward door; on a reverse ingress
      # `:reverse_site` and no user, or `:api_key` and the user the stream
      # signed in as (`stream_auth_info/2`).
      auth_method: auth_info_field(state, sid, :method),
      client_id: auth_info_field(state, sid, :client_id),
      client: RecordedClient.fields(stream_auth_info(state, sid)),
      environment: RequestEnvironment.fetch(stream_auth_info(state, sid)),
      draft: DraftCall.recorded(stream_auth_info(state, sid)),
      simulation: Simulated.of(stream_auth_info(state, sid)),
      draft_run?: DraftCall.runs_draft?(stream_auth_info(state, sid))
    }

    # Feature 026: reverse-ingress exchanges carry the traffic-direction
    # marker + routing-site attribution (FR-024). No-op on the forward path.
    base = put_reverse_recording_ctx(base, state)

    # Feature 038: a non-delivered release carries its termination (which is
    # also what makes Recording bypass the rate-limit gate). A delivered
    # release stamps nothing — absent means delivered.
    base =
      put_termination(
        base,
        stream,
        Keyword.get(opts, :termination),
        Keyword.get(opts, :termination_phase),
        Keyword.get(opts, :request_done?, true)
      )

    base = Map.put(base, :undelivered_bytes, Keyword.get(opts, :undelivered_bytes, 0))

    # When the H2 stream was bridged to an H1 upstream (H2ToH1Translator,
    # auto-engaged in `dispatch_to_bridge_or_holder/9` when the tenant has
    # no H2 outbound), stamp the upstream protocol as HTTP/1.1 so the
    # recorded `upstream_protocol` — and the Observatory "Protocol Flow"
    # H2 → H1 / bridge tag — reflect it. A non-bridged H2 stream leaves
    # upstream defaulting to HTTP/2 (see `Recording`), i.e. H2 → H2.
    ctx =
      cond do
        # A mock/synthetic response never contacted an upstream — blank the
        # upstream/transport fields so the recorder and Observatory don't
        # misrepresent it as a genuine HTTP/2 fetch (which is what leaving
        # `upstream_protocol` unset would do: Recording defaults it to HTTP/2).
        # Parity with H1PoolForwarder.emit_mock_recording/3.
        Map.get(stream, :mock_served?, false) ->
          # T103 parity with H1PoolForwarder.emit_mock_recording/3: thread the
          # matched mock test's id so the exchange records `test_executed:
          # true` + `executed_test_id` (mocks have no `spy_test_info`).
          mock_meta = Map.get(stream, :mock_test_meta) || %{}

          base
          |> Map.put(:upstream_protocol, nil)
          |> Map.put(:alpn_protocol, nil)
          |> Map.put(:outbound_connection_id, nil)
          # A mock or a pipeline's answer on the request: no dial
          # (`Recording`'s `upstream`).
          |> Map.put(:upstream_called, false)
          |> Map.put(:executed_test_id, Map.get(mock_meta, :test_id))
          |> Map.put(:test_execution_id, Map.get(mock_meta, :test_execution_id))
          |> Map.put(:test_assertion_failed, Map.get(mock_meta, :assertion_failed, false))

        Map.get(stream, :bridge_translator) ->
          Map.put(base, :upstream_protocol, "HTTP/1.1")

        true ->
          base
      end

    # A body held for the pipelines that went to a file (`held_bodies`,
    # released after the emit) says so on the metadata.
    ctx =
      case {Map.get(stream, :metadata), Map.get(stream, :held_bodies, [])} do
        {nil, _held} ->
          ctx

        {metadata, []} ->
          Map.put(ctx, :metadata, metadata)

        {metadata, _files} ->
          Map.put(ctx, :metadata, ExchangeMetadata.add(metadata, :body, :spooled))
      end

    case build_spy_test_info(stream) do
      nil -> ctx
      info -> Map.put(ctx, :spy_test_info, info)
    end
  end

  # Minimal ctx for the pending-row broadcast, emitted the moment a stream's
  # accumulator exists — long before the response and thus before the full emit
  # ctx above could be built. Carries only what identifies and routes the row,
  # plus the recording opt-out and reverse-direction marker.
  defp pending_recording_ctx(state) do
    put_reverse_recording_ctx(
      %{
        tenant_id: state.tenant_id,
        client_ip: state.client_ip,
        client_protocol: "HTTP/2",
        record_exchange: recording(state),
        redact_credentials: redact_credentials?(state)
      },
      state
    )
  end

  defp auth_info_field(state, sid, key), do: get_in(stream_auth_info(state, sid) || %{}, [key])

  # An internal-token replay can opt out of being recorded as a new exchange.
  # The flag rides in `auth_info`; absent ⇒ record (normal traffic). Read by
  # the recording ctx builders so `Recording.emit/2` can skip the row.
  # The recording's `record_exchange` (`Recording.record_exchange_of/1`):
  # `true`, `false`, or a message source's `{:unless_empty_receive, source}`.
  defp recording(state), do: Recording.record_exchange_of(Map.get(state, :auth_info))

  # An auth-profile token fetch carries credentials both ways; the flag rides
  # in `auth_info` like `record_exchange` and tells `Recording` to redact them.
  defp redact_credentials?(state) do
    get_in(Map.get(state, :auth_info) || %{}, [:redact_credentials]) == true
  end

  defp build_spy_test_info(%{spy_info: spy_info, spy_result: spy_result})
       when is_map(spy_info) and is_map(spy_result) do
    %{
      test_id: Map.get(spy_info, :test_id),
      assertion_status: Map.get(spy_result, :status),
      assertion_results: Map.get(spy_result, :assertion_results),
      evaluation_duration: Map.get(spy_result, :evaluation_duration_us, 0),
      request_snapshot: Map.get(spy_info, :request_snapshot),
      response_snapshot: %{},
      # Match context stamped by TestExecutor — the recorder writes these onto
      # the execution row; dropping them here would silently lose the mode.
      evaluation_mode: Map.get(spy_info, :evaluation_mode),
      compiled_tests_version: Map.get(spy_info, :compiled_tests_version),
      matching_duration_us: Map.get(spy_info, :matching_duration_us)
    }
  end

  defp build_spy_test_info(_), do: nil

  # Extract the matched test's id + execution id from a TestExecutor mock
  # response so the mock-serve recording can stamp `executed_test_id`.
  # Mirrors `H1PoolForwarder.stash_mock_test_meta/2`; tolerant of a missing
  # `:metadata` map (e.g. rule-defined mocks, which have no test).
  defp mock_test_meta_from(mock_response) do
    meta = Map.get(mock_response, :metadata) || %{}

    %{
      test_id: Map.get(meta, :test_id),
      test_execution_id: Map.get(meta, :test_execution_id),
      # A failed request assertion never withholds the mock (see
      # `TestExecutor.evaluate_mock_request_assertions/3`); it only colours
      # the recorded exchange.
      assertion_failed: Map.get(meta, :assertion_failed, false),
      # The id the match ran under — the stream's own on the dispatch paths,
      # a fresh one from `run_test_executor/4` — must become the recording
      # record_id so the execution row's `http_exchange_id` points at a real
      # exchange.
      exchange_record_id: Map.get(mock_response, :exchange_record_id),
      # The request the mock matched on, with its body when one was read:
      # the spy watching the mock's answer reads it (`watch_answer/4`).
      watch_request: Map.get(mock_response, :watch_request)
    }
  end

  defp alpn_for_entry(:h2_alpn), do: "h2"
  defp alpn_for_entry(:h2c), do: nil
  defp alpn_for_entry(_), do: nil

  # Register this codec process under its tenant in the StreamBudget broadcast
  # registry (`:duplicate` keys — many connections per tenant). No-op for
  # pre-auth / IP-auth-miss connections (nil tenant): they don't participate in
  # per-tenant budgeting. The Registry drops the entry automatically on exit.
  #
  # The registered VALUE is this connection's currently-advertised
  # SETTINGS_MAX_CONCURRENT_STREAMS. StreamBudget sums these values as the
  # tenant's "promise sum" — the aggregate concurrency we have told clients
  # they may use — and admits claims up to it even beyond the raw budget
  # (promise-sum admission: a compliant client must never be refused for
  # using what we advertised). Keeping the value IN the registry entry makes
  # the sum crash-consistent for free: a dead codec's promise disappears
  # with its registration.
  defp register_for_budget_updates(nil, _advertised), do: :ok

  defp register_for_budget_updates(tenant_id, advertised) when is_binary(tenant_id) do
    case Registry.register(Alternera.Http2HandlerRegistry, tenant_id, advertised) do
      {:ok, _} -> :ok
      {:error, {:already_registered, _}} -> :ok
    end
  end

  # Refresh this codec's registered promise after a SETTINGS re-advertisement.
  # `Registry.update_value/3` only supports unique registries, so on this
  # :duplicate registry the entry is re-registered. The gap between the two
  # calls errs in the SAFE direction (the promise sum momentarily shrinks —
  # admission gets stricter, never looser); a concurrent budget broadcast can
  # at worst skip this connection once, and the periodic rebroadcast repairs
  # that within a few ticks.
  defp update_registered_advertisement(nil, _new_advertised), do: :ok

  defp update_registered_advertisement(tenant_id, new_advertised)
       when is_binary(tenant_id) do
    Registry.unregister(Alternera.Http2HandlerRegistry, tenant_id)
    register_for_budget_updates(tenant_id, new_advertised)
  end

  # StreamBudget governor pushed a new per-connection stream ceiling for this
  # tenant. Re-advertise SETTINGS_MAX_CONCURRENT_STREAMS so H2 clients throttle
  # NEW-stream creation cooperatively (RFC 7540 §6.5.2 — in-flight streams are
  # untouched, so it never aborts anything). Capped at the tenant's configured
  # inbound ceiling (never advertise MORE than the operator allows), and a
  # redundant re-send is skipped when the effective value is unchanged.
  defp apply_stream_budget_update(state, per_connection) do
    new_max = min(per_connection, state.inbound_max_streams)

    if new_max == state.advertised_max_streams do
      state
    else
      state = send_inbound(state, encode_frame(0x4, 0, 0, <<0x3::16, new_max::32>>))
      :ok = update_registered_advertisement(state.tenant_id, new_max)

      :telemetry.execute(
        [:alternera, :streaming, :h2_holder_codec, :max_streams_updated],
        %{max_concurrent_streams: new_max},
        %{tenant_id: state.tenant_id, previous: state.advertised_max_streams}
      )

      %{state | advertised_max_streams: new_max}
    end
  end

  defp maybe_send_window_update(state, sid) do
    case H2FlowControl.window_update_to_send(state.flow, sid) do
      {:ok, increment} ->
        state = send_inbound(state, encode_frame(0x8, 0, sid, <<0::1, increment::31>>))

        %{state | flow: H2FlowControl.window_update_sent(state.flow, sid, increment)}

      :no_update_needed ->
        state
    end
  end

  ## ── inbound send helpers ───────────────────────────────────────────────

  # While upstream events are handled (`{:h2_stream, _, _}` and
  # `{:h2_streams, _}` in `step/1`), frames are kept in `cork` and written by
  # `uncork/1` in one write: a TLS write is a call to the connection's sender
  # process that this process waits for, and a response is at least two
  # frames in two events.
  #
  # The cork stays in from one upstream event to the next. It is written when
  # no message waits (`receive_timeout/1`), at @max_cork_frames frames or
  # @max_cork_events events, before any other message is handled, and before
  # a phase the loop waits for (`start_phase/7`): a request may dial, or run
  # a pipeline, and a response that is ready must not wait for that. Outside
  # of it a frame is written at once.
  #
  # Nothing passes @max_cork_bytes in one write unless it came as one: the
  # send timeout bounds one write (see `H2FlowControl.max_write_bytes/0`).
  #
  # The order on the wire is the order of the calls. A caller that drops the
  # state this returns would drop its frame while the cork is in: every
  # sender on the response path threads it.
  defp send_inbound(%{cork: cork} = state, frame) when is_list(cork) do
    bytes = IO.iodata_length(frame)

    state =
      if state.cork_bytes > 0 and state.cork_bytes + bytes > @max_cork_bytes,
        do: state |> write_inbound(cork) |> empty_cork(),
        else: state

    %{
      state
      | cork: [state.cork, frame],
        cork_frames: state.cork_frames + 1,
        cork_bytes: state.cork_bytes + bytes
    }
  end

  defp send_inbound(state, frame), do: write_inbound(state, frame)

  defp cork(%{cork: nil} = state), do: empty_cork(state)
  defp cork(state), do: state

  defp empty_cork(state),
    do: %{state | cork: [], cork_frames: 0, cork_bytes: 0, cork_events: 0}

  # After each upstream event: the frames and bytes kept, and the events
  # handled since the first of them.
  defp uncork_if_full(%{cork_frames: 0} = state), do: state

  defp uncork_if_full(%{cork_frames: frames, cork_bytes: bytes, cork_events: events} = state)
       when frames >= @max_cork_frames or bytes >= @max_cork_bytes or
              events + 1 >= @max_cork_events,
       do: uncork(state)

  defp uncork_if_full(state), do: %{state | cork_events: state.cork_events + 1}

  # What is kept is written, and the cork stays in if it was.
  defp write_corked(%{cork: nil} = state), do: state
  defp write_corked(state), do: state |> uncork() |> cork()

  defp uncork(%{cork: nil} = state), do: state

  defp uncork(%{cork: cork, cork_acks: acks} = state) do
    state = if cork == [], do: state, else: write_inbound(state, cork)

    Enum.each(acks, fn {holder, stream_acks} ->
      H2ConnectionHolder.ack_recv_many(holder, stream_acks)
    end)

    %{state | cork: nil, cork_frames: 0, cork_bytes: 0, cork_events: 0, cork_acks: %{}}
  end

  # The client is gone: there is nobody to write to. The acks go with the
  # frames, since closing gives up every stream they are for.
  defp drop_cork(state), do: %{empty_cork(state) | cork: nil, cork_acks: %{}}

  defp write_inbound(state, frame) do
    # Outbound frames are liveness too (a long streaming response with a
    # quiet client must not be reaped mid-transfer). Per-second deduplicated.
    touch_tracker_activity()
    :counters.add(state.inbound_writes, 1, 1)

    case do_send(state.inbound_socket, state.inbound_transport, frame) do
      :ok ->
        %{state | bytes_out: state.bytes_out + IO.iodata_length(frame)}

      {:error, :timeout} ->
        # `send_timeout_close` has closed the socket; the loop's
        # `:tcp_closed` / `:ssl_closed` arm finishes the connection.
        Logger.warning(
          "[H2HolderCodec] inbound send timed out (the client stopped reading) — socket closed"
        )

        state

      err ->
        Logger.warning("[H2HolderCodec] inbound send failed: #{inspect(err)}")
        state
    end
  end

  # Refresh this connection's ConnectionTracker last_activity (per-second
  # deduplicated in `touch/1`). The con_id lives in Logger metadata, set by
  # the AcceptWorker handler spawn — absent in unit tests, where this no-ops.
  defp touch_tracker_activity do
    case Logger.metadata()[:con_id] do
      nil -> :ok
      conn_id -> ConnectionTracker.touch(conn_id)
    end
  end

  # The codes that say the CLIENT broke the protocol on this stream. A reset
  # we send with one of them on a stream we were working on is charged to the
  # reset allowance (`charge_owed_resets/1`); a refusal, a cancel or an
  # upstream failure is ours or the origin's doing and is not.
  @client_fault_reset_codes [
    @h2_protocol_error,
    @h2_flow_control_error,
    @h2_stream_closed,
    @h2_frame_size_error
  ]

  defp send_inbound_rst(state, sid, code) do
    state =
      if code in @client_fault_reset_codes and is_map_key(state.streams, sid),
        do: %{state | resets_owed: state.resets_owed + 1},
        else: state

    state = remember_closed_sid(state, sid, :we_reset)

    send_inbound(state, encode_frame(0x3, 0, sid, <<code::32>>))
  end

  defp send_inbound_goaway(state, code) do
    last_id = last_processed_inbound_sid(state)

    # We are telling the client to go away — record who initiated and with
    # which code (set-once: a client GOAWAY seen earlier wins). Callers that
    # don't rebind the return still get the initiator via the close-reason
    # fallback in close_diagnostics/2.
    state = %{
      state
      | close_initiator: state.close_initiator || "proxy",
        goaway_error_code: state.goaway_error_code || h2_error_name(code)
    }

    send_inbound(state, encode_frame(0x7, 0, 0, <<0::1, last_id::31, code::32>>))
  end

  ## ── frame encoding ─────────────────────────────────────────────────────

  defp encode_frame(type, flags, stream_id, payload) do
    length = IO.iodata_length(payload)
    [<<length::24, type::8, flags::8, 0::1, stream_id::31>>, payload]
  end

  defp end_stream_flag, do: 0x1

  defp h2_cancel, do: 0x8

  ## ── socket helpers ─────────────────────────────────────────────────────

  defp socket_transport(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket, do: :tls
  defp socket_transport(_), do: :tcp

  defp set_active(socket, :tls, mode), do: :ssl.setopts(socket, active: mode)
  defp set_active(socket, :tcp, mode), do: :inet.setopts(socket, active: mode)

  defp do_send(socket, :tls, data), do: :ssl.send(socket, data)
  defp do_send(socket, :tcp, data), do: :gen_tcp.send(socket, data)

  # See `@inbound_send_timeout`. The TLS-in-TLS transport ignores every option
  # but `:active` (its callback module bounds a send at 15 s on its own), and a
  # socket the client already closed answers `{:error, :einval}` — the
  # activation right after reports that one.
  defp bound_inbound_sends(socket, transport, timeout_ms) do
    result =
      set_inbound_opts(socket, transport, send_timeout: timeout_ms, send_timeout_close: true)

    if result != :ok do
      Logger.warning("[H2HolderCodec] could not bound inbound sends: #{inspect(result)}")
    end

    # A call of its own: a socket that refuses the read buffer keeps its
    # write bound.
    with [_ | _] = opts <- read_buffer_option(),
         result when result != :ok <- set_inbound_opts(socket, transport, opts) do
      Logger.warning("[H2HolderCodec] could not set the inbound read buffer: #{inspect(result)}")
    end

    :ok
  end

  defp set_inbound_opts(socket, :tls, opts), do: :ssl.setopts(socket, opts)
  defp set_inbound_opts(socket, :tcp, opts), do: :inet.setopts(socket, opts)

  # The size of one read off the client's socket, for the reason
  # `H2Connector.tcp_connect_options/0` gives for the upstream's: in active
  # mode a delivery is at most the driver's `buffer`, 1,460 bytes by default
  # on Linux, and `merge_data_frames/2` has nothing to merge in a read that
  # holds less than two frames.
  defp read_buffer_option do
    if Application.get_env(:alternera, :h2_read_batching, true),
      do: [buffer: @merged_data_bytes],
      else: []
  end

  defp summary(state) do
    %{
      bytes_in: state.bytes_in,
      bytes_out: state.bytes_out,
      streams_total: state.streams_total,
      streams_refused: state.streams_refused,
      streams_refused_reasons: state.streams_refused_reasons,
      duration_us: System.monotonic_time(:microsecond) - state.start_mono,
      close_reason: state.close_reason,
      # Threaded so callers that own the close-recording (h2c ingress in
      # http_proxy_server; connect.ex knows its own id) can update the
      # inbound_connections row without re-deriving the id.
      inbound_connection_id: state.inbound_connection_id,
      tenant_id: state.tenant_id,
      # The client's last-advertised SETTINGS, as applied (replayed prefix
      # frames included) — diagnostic, and what the F13 regression test
      # reads to prove a pre-ACKed prefix SETTINGS was still applied.
      client_settings: state.client_settings
    }
  end

  ## ── stream-refusal accounting ──────────────────────────────────────────

  # Debounce for mid-life flushes of the refusal counters to the
  # inbound_connections row: at most one write per connection per interval,
  # and only ever triggered BY a refusal — a quiet connection writes nothing
  # (final values always land via `summary/1` at close).
  @refusal_flush_interval_ms 5_000

  defp count_refusal(state, reason) when is_binary(reason) do
    reasons = Map.update(state.streams_refused_reasons, reason, 1, &(&1 + 1))

    maybe_flush_refusals(%{
      state
      | streams_refused: state.streams_refused + 1,
        streams_refused_reasons: reasons
    })
  end

  # For sites that map a failure reason through `h2_internal_error_for/1`:
  # only refusals (0x7) are counted; INTERNAL_ERROR resets are failures, not
  # shedding.
  defp count_refusal_if_refused(state, reason) do
    if h2_internal_error_for(reason) == @h2_refused_stream do
      count_refusal(state, to_string(reason))
    else
      state
    end
  end

  defp maybe_flush_refusals(%{inbound_connection_id: nil} = state), do: state

  defp maybe_flush_refusals(state) do
    now = System.monotonic_time(:millisecond)

    if now - state.refusals_flushed_at >= @refusal_flush_interval_ms do
      flush_refusals_now(state)
      %{state | refusals_flushed_at: now}
    else
      state
    end
  end

  defp flush_refusals_now(%{inbound_connection_id: id, streams_refused: refused} = state)
       when is_binary(id) and refused > 0 do
    ConnectionRecorder.update_inbound_stream_refusals(
      id,
      state.streams_refused,
      state.streams_refused_reasons
    )
  end

  defp flush_refusals_now(_state), do: :ok

  # SINGLE close-recording site for the inbound_connections row. The codec
  # owns everything the row needs — id, tenant, real close reason, stream /
  # byte / refusal totals — and runs on every terminal path (normal exit,
  # linked-process exit, activate failure, catch), so error terminations are
  # recorded too. Ingress callers must NOT record the close themselves: the
  # previous per-ingress mappers had already diverged (TLS hardcoded :normal
  # while h2c recorded the real reason), double-wrote the counters, and
  # missed every error shape.
  defp record_connection_close(state, reason_override) do
    case state.inbound_connection_id do
      id when is_binary(id) ->
        reason = reason_override || state.close_reason || :normal

        stats =
          Map.merge(
            %{
              request_count: state.streams_total,
              bytes_sent: state.bytes_out,
              bytes_received: state.bytes_in,
              streams_refused: state.streams_refused,
              streams_refused_reasons: state.streams_refused_reasons,
              tenant_id: state.tenant_id
            },
            close_diagnostics(state, reason)
          )

        ConnectionRecorder.record_inbound_close(id, reason, stats)

      _ ->
        :ok
    end
  end

  # Timing/SETTINGS/GOAWAY diagnostics for the inbound_connections row.
  defp close_diagnostics(state, reason) do
    now = System.monotonic_time(:microsecond)

    time_to_first_request_ms =
      if state.first_stream_mono, do: div(state.first_stream_mono - state.start_mono, 1000)

    idle_anchor = state.last_activity_mono || state.start_mono

    %{
      time_to_first_request_ms: time_to_first_request_ms,
      idle_ms_at_close: div(now - idle_anchor, 1000),
      client_max_concurrent_streams: state.client_settings[:max_concurrent_streams],
      client_initial_window_size: state.client_settings[:initial_window_size],
      close_initiator: state.close_initiator || initiator_from_reason(reason),
      goaway_error_code: state.goaway_error_code
    }
  end

  # Fallback initiator derivation for close paths that never stamped one
  # explicitly (e.g. GOAWAY-send call sites that don't rebind state).
  defp initiator_from_reason(:inbound_goaway), do: "client"
  defp initiator_from_reason(:inbound_closed), do: "client"
  defp initiator_from_reason(:idle_timeout), do: "proxy"
  defp initiator_from_reason({:protocol_error, _}), do: "proxy"
  defp initiator_from_reason({:hpack_error, _}), do: "proxy"
  defp initiator_from_reason({:settings_error, _}), do: "proxy"

  defp initiator_from_reason(reason) when is_atom(reason) do
    case Atom.to_string(reason) do
      "inbound_" <> _ -> "client"
      "upstream_" <> _ -> "upstream"
      _ -> nil
    end
  end

  defp initiator_from_reason(_), do: nil

  # Stamp request activity for the timing diagnostics.
  defp note_request_activity(state) do
    now = System.monotonic_time(:microsecond)
    %{state | first_stream_mono: state.first_stream_mono || now, last_activity_mono: now}
  end

  defp h2_error_name(code), do: ConnectionRecorder.h2_error_name(code)
end

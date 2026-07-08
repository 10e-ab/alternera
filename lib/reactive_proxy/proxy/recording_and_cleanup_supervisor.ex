defmodule ReactiveProxy.Proxy.RecordingAndCleanupSupervisor do
  @moduledoc """
  Supervisor for pure observability and cleanup children of the proxy tree.

  These children record, measure, or clean up — nothing on the data plane
  depends on them being alive. They used to sit directly in
  `ReactiveProxy.Proxy.Supervisor`'s `:rest_for_one` child list, which meant
  a crash in any of them restarted every later child, including
  `HttpProxyServer` — closing the listen socket on port 8888 and refusing
  client connections for the duration of the restart (observed as ~24k
  `connect_failed` errors in a websocket_tls load test after a
  WebSocketRecorder crash).

  This supervisor isolates them: `:one_for_one`, so a crash restarts only
  the crashed child. The supervisor itself is still a `:rest_for_one` child
  of `Proxy.Supervisor`, placed BEFORE the listener, so cold-boot ordering
  is preserved:

  - `ConnectionCleanupWorker`'s boot sweep (closes `disconnected_at IS NULL`
    rows inserted before the current boot — anchored so a solo restart of
    the worker can never close live connections' rows) completes before the
    listener accepts new connections.
  - `WebSocketRecorder` is registered before the first WebSocket session can
    arrive, so no recording casts are dropped at startup (recording policy:
    never drop).

  Degradation contract while a child is briefly down (verified call-sites):

  - `WebSocketRecorder` — data-plane call-sites are casts
    (`record_session_buffered/1`, `record_close/3`, `record_recording_*`)
    or direct writes to the public counters ETS table owned by
    `RecordingBufferTables` (`update_stats/3`), which lives OUTSIDE this
    supervisor and survives. Casts during a restart window are dropped.
    `WebSocketSessionCleanup` guards its sync `cleanup_stale_memory/1`
    call with a catch-all exit handler (a mid-restart or DB-blocked
    recorder exits the caller with `{:shutdown,_}`/`{:timeout,_}`, not
    just `:noproc`).
  - `PassthroughStatsCollector` — data plane records via cast; UI reads via
    call (a LiveView read during the window crashes that LiveView render,
    which remounts).
  - `TempFileCleanup` — only sync caller is the admin storage tab's manual
    "trigger cleanup" button.
  - Telemetry children (`StreamBufferMetrics`, `PerformanceMetrics`,
    `RecordingBufferDepth`, `SocketMonitor`) — observers only; `:telemetry`
    detaches a handler that fails rather than crashing the emitter.

  Escalation path (intentional): if this supervisor's restart intensity is
  exhausted, it dies and `Proxy.Supervisor`'s `:rest_for_one` restarts it
  and everything after it, including the listener. That is the standard OTP
  ladder for persistent failure. The intensity below is therefore sized for
  the realistic CORRELATED failure mode — DB saturation crashing several
  DB-touching children at once — not just one slow-crashing child, so that
  escalation means "truly broken", never "the DB is slow".
  """
  use Supervisor

  def start_link(init_arg) do
    Supervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @impl true
  def init(_init_arg) do
    children =
      [
        # StreamBuffer telemetry metrics (observer of StreamBuffer, which
        # stays in the parent tree)
        ReactiveProxy.Telemetry.StreamBufferMetrics
      ] ++
        performance_metrics_child() ++
        [
          # Observability for the recording queues (measure-first step of the
          # backpressure decision — docs/WS_RECORDER_DROP_RETHINK.md). Samples
          # buffer ETS + mailbox depths every second; observes only.
          ReactiveProxy.Telemetry.RecordingBufferDepth,
          # Socket monitor to detect leaks
          ReactiveProxy.Proxy.SocketMonitor,
          # Passthrough stats collector for aggregating proxy statistics
          ReactiveProxy.Proxy.PassthroughStatsCollector,
          # Passthrough stats aggregator for hourly/daily rollups and cleanup
          ReactiveProxy.Proxy.PassthroughStatsAggregator,
          # WebSocket recorder for tracking WebSocket sessions and messages.
          # Must start before WebSocketSessionCleanupWorker (which calls
          # cleanup_stale_memory/1 on it).
          ReactiveProxy.Proxy.WebSocketRecorder,
          # WebSocket session cleanup worker for periodic stale session removal
          ReactiveProxy.Proxy.WebSocketSessionCleanupWorker,
          # Connection cleanup worker: closes orphaned connection rows on boot
          # (before the listener starts accepting) and periodically thereafter
          ReactiveProxy.Proxy.ConnectionCleanupWorker,
          # Temp file cleanup worker for removing orphaned streaming body files
          ReactiveProxy.TempFileCleanup
        ]

    # Intensity is a SHARED budget across all 10 children, and the realistic
    # failure mode is correlated: DB saturation crashes several DB-touching
    # children together (recorder flush timeouts, aggregator rollups). 30 in
    # 10s absorbs a handful of children each crashing a few times per window;
    # only a tight crash-loop (crash-in-init class, where something is truly
    # broken) exhausts it and escalates to the parent.
    Supervisor.init(children, strategy: :one_for_one, max_restarts: 30, max_seconds: 10)
  end

  defp performance_metrics_child do
    if ReactiveProxy.Licensing.feature_enabled?(:metrics) do
      [ReactiveProxy.Telemetry.PerformanceMetrics]
    else
      []
    end
  end
end

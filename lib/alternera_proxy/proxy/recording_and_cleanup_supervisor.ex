defmodule AlterneraProxy.Proxy.RecordingAndCleanupSupervisor do
  @moduledoc """
  One_for_one island for the recording, observability, and cleanup children
  of the proxy tree. Nothing on the data plane depends on these processes
  being alive, so a crash here restarts one child — never `HttpProxyServer`.
  (Before this isolation, any such crash cascaded through the parent's
  `:rest_for_one` to the listener, closing port 8888 — observed as ~24k
  `connect_failed` errors after a WebSocketRecorder crash under post-load-test
  DB saturation.)

  ## Membership contract

  A child belongs here iff the data plane tolerates its brief absence:
  its data-plane call-sites must be casts, whereis-guarded casts, or direct
  writes to ETS tables owned OUTSIDE this island (by `RecordingBufferTables`),
  and any sync caller must guard against exits. Adding a sync data-plane
  dependency on an island child is a design error — either guard the call
  site or move the child out. Policy for telemetry children: proxy-coupled
  observers live here; app-wide ones (e.g. `ProxyMonitorMetrics`) stay in
  the application supervisor.

  ## Placement (do not move)

  The island sits inside `Proxy.Supervisor`, BEFORE the listener and AFTER
  `RecordingBufferTables`:

  - Before the listener: `ConnectionCleanupWorker`'s boot sweep and
    `WebSocketRecorder`/buffer registration complete before the first accept
    (recording policy: never drop).
  - After `RecordingBufferTables`: it owns the buffer/counter ETS tables the
    children here write to. Enforced structurally: buffer children assert
    their tables exist (`RecordingBufferTables.ensure_tables!/1`) instead of
    creating them, so a broken ordering fails the boot loudly instead of
    silently handing table ownership to a crash-prone child.

  ## Escalation path (intentional)

  If this supervisor's restart intensity is exhausted, it dies and the
  parent's `:rest_for_one` restarts it and everything after it, including
  the listener — the standard OTP ladder for persistent failure. The
  intensity in `init/1` is sized for the realistic CORRELATED failure mode
  (DB saturation crashing several DB-touching children at once), so that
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
        # LiveView live-tail batching. UI-only and drop-tolerant by design
        # (producers whereis-guard their casts; subscribers lose their
        # subscription on ANY restart of this process, island or not).
        AlterneraProxy.StreamBuffer
      ] ++
        execution_buffer_child() ++
        exchange_buffer_child() ++
        websocket_session_buffer_child() ++
        websocket_message_buffer_child() ++
        test_execution_buffer_child() ++
        [
          # StreamBuffer telemetry metrics (its ETS table is owned by
          # RecordingBufferTables in the parent tree)
          AlterneraProxy.Telemetry.StreamBufferMetrics
        ] ++
        performance_metrics_child() ++
        [
          # Observability for the recording queues (measure-first step of the
          # backpressure decision — docs/WS_RECORDER_DROP_RETHINK.md). Samples
          # buffer ETS + mailbox depths every second; observes only.
          AlterneraProxy.Telemetry.RecordingBufferDepth,
          # Socket monitor to detect leaks
          AlterneraProxy.Proxy.SocketMonitor,
          # Passthrough stats collector for aggregating proxy statistics
          AlterneraProxy.Proxy.PassthroughStatsCollector,
          # (Passthrough stats hourly/daily rollups + cleanup moved to the Oban
          # cron worker AlterneraProxy.Workers.PassthroughStatsWorker so it runs
          # once cluster-wide instead of once per node.)
          # WebSocket recorder for tracking WebSocket sessions and messages.
          # Must start before WebSocketSessionCleanupWorker (which calls
          # cleanup_stale_memory/1 on it).
          AlterneraProxy.Proxy.WebSocketRecorder,
          # Bulk-writes live session tallies from the recorder's counters ETS
          # table (one UPDATE per tick for ALL changed sessions, replacing a
          # per-10-messages single-row UPDATE per session). Must follow the
          # recorder: it asserts the recorder's counters table exists.
          AlterneraProxy.Proxy.WebSocketSessionStatsSweeper,
          # WebSocket session cleanup worker for periodic stale session removal
          AlterneraProxy.Proxy.WebSocketSessionCleanupWorker,
          # Connection cleanup worker: closes orphaned connection rows on boot
          # (before the listener starts accepting) and periodically thereafter
          AlterneraProxy.Proxy.ConnectionCleanupWorker,
          # Temp file cleanup worker for removing orphaned streaming body files
          AlterneraProxy.TempFileCleanup,
          # LAST on purpose, and its moduledoc says why: children terminate in
          # reverse start order, so this is the FIRST to stop. Its terminate/2
          # waits for the unlinked processes recording writes run on, which the
          # tree otherwise knows nothing about — they reach the buffer ETS
          # tables before the buffers above terminate and drain those tables.
          # Anywhere earlier in this list and it would wait after the drain had
          # already happened.
          AlterneraProxy.Proxy.RecordingDrainBarrier
        ]

    # Intensity is a SHARED budget across all children here, and the realistic
    # failure mode is correlated: DB saturation crashes several DB-touching
    # children together (recorder flush timeouts, aggregator rollups). 30 in
    # 10s absorbs a handful of children each crashing a few times per window;
    # only a tight crash-loop (crash-in-init class, where something is truly
    # broken) exhausts it and escalates to the parent.
    Supervisor.init(children, strategy: :one_for_one, max_restarts: 30, max_seconds: 10)
  end

  defp performance_metrics_child do
    # Boot-time snapshot: this init re-runs on every restart of this
    # supervisor, and a licensing check must not sit on that path (nor
    # silently change the child set mid-run when config flips).
    if AlterneraProxy.Licensing.feature_enabled_at_boot?(:metrics) do
      [AlterneraProxy.Telemetry.PerformanceMetrics]
    else
      []
    end
  end

  # Before ExchangeBuffer on purpose: children stop in reverse order, so this
  # stops after it, and the executions ExchangeBuffer queues while it drains
  # at shutdown are still written. Off (the test suite) leaves
  # `Pipelines.Engine` writing each exchange's executions from a task.
  defp execution_buffer_child do
    if Application.get_env(:alternera_proxy, :pipeline_execution_buffer_enabled, true) do
      buffer_config = Application.get_env(:alternera_proxy, :pipeline_execution_buffer, [])
      [{AlterneraProxy.Pipelines.ExecutionBuffer, buffer_config}]
    else
      []
    end
  end

  defp exchange_buffer_child do
    # On by default, like the three buffers below. Off leaves HttpExchangeRecorder
    # inserting each row inline instead; the test suite switches it off so
    # recorder writes stay on the calling test's sandbox connection.
    if Application.get_env(:alternera_proxy, :exchange_buffer_enabled, true) do
      buffer_config = Application.get_env(:alternera_proxy, :exchange_buffer, [])
      [{AlterneraProxy.Proxy.ExchangeBuffer, buffer_config}]
    else
      []
    end
  end

  defp websocket_session_buffer_child do
    # WebSocketSessionBuffer is always enabled - handles batching under load
    buffer_config = Application.get_env(:alternera_proxy, :websocket_session_buffer, [])
    [{AlterneraProxy.Proxy.WebSocketSessionBuffer, buffer_config}]
  end

  defp websocket_message_buffer_child do
    # WebSocketMessageBuffer is always enabled - handles batching under load
    buffer_config = Application.get_env(:alternera_proxy, :websocket_message_buffer, [])
    [{AlterneraProxy.Proxy.WebSocketMessageBuffer, buffer_config}]
  end

  defp test_execution_buffer_child do
    # TestExecutionBuffer is always enabled - batches test execution inserts
    buffer_config = Application.get_env(:alternera_proxy, :test_execution_buffer, [])
    [{AlterneraProxy.Testing.TestExecutionBuffer, buffer_config}]
  end
end

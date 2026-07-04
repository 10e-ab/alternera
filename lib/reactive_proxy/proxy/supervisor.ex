defmodule ReactiveProxy.Proxy.Supervisor do
  @moduledoc """
  Supervisor for proxy-related processes.

  Uses :rest_for_one strategy to ensure that if a critical dependency fails,
  all dependent processes (including the proxy server) are restarted in order.

  This prevents race conditions where the proxy server accepts connections
  before its dependencies (like SettingsCache, StreamBuffer, etc.) are ready.

  Child startup order:
  0. RecordingBufferTables - owns the recording-buffer ETS tables (crash-safe rows)
  1. StreamBuffer - batches high-frequency updates
  1b. ExchangeBuffer - adaptive bulk insert buffering for HTTP exchanges (optional)
  1c. WebSocketSessionBuffer - adaptive bulk insert buffering for WebSocket sessions
  1d. WebSocketMessageBuffer - adaptive bulk insert buffering for WebSocket messages
  1e. TestExecutionBuffer - batch insert buffering for test executions
  4. SocketMonitor - monitors for socket leaks
  5. PassthroughStatsCollector - collects proxy statistics
  6. PassthroughStatsAggregator - aggregates stats for reporting
  7. RoutingRuleEngine - processes routing rule transformations
  8. Runtime - manages compiled routing rules
  9. CompilationSupervisor - compiles routing rules
  10. TestsRuntime - manages compiled tests/mocks
  11. WebSocketRecorder - records WebSocket sessions
  12. WebSocketSessionCleanupWorker - cleans up stale sessions
  13. TempFileCleanup - removes orphaned temp files
  14. RateLimitManager - manages rate limiting counters and mode state
  15. MemoryPressure - adaptive H2 inbound window based on system RAM
  16. SettingsCache - caches tenant settings
  17. AcceptWorkerSupervisor - DynamicSupervisor for accept workers
  18. HttpProxyServer - LAST (depends on all of the above)

  If any child from 1-16 crashes and restarts, children 17+ (including the proxy server)
  will also restart, ensuring they never operate with stale or missing dependencies.
  """
  use Supervisor

  def start_link(init_arg) do
    Supervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @impl true
  def init(_init_arg) do
    children =
      [
        # Owns the recording-buffer ETS tables so queued rows survive a
        # buffer crash — MUST start before the buffer children below.
        ReactiveProxy.Proxy.RecordingBufferTables,
        # StreamBuffer for batching high-frequency LiveView updates
        ReactiveProxy.StreamBuffer,
        # StreamBuffer telemetry metrics
        ReactiveProxy.Telemetry.StreamBufferMetrics
      ] ++
        performance_metrics_child() ++
        exchange_buffer_child() ++
        websocket_session_buffer_child() ++
        websocket_message_buffer_child() ++
        test_execution_buffer_child() ++
        [
          # Observability for the recording queues (measure-first step of the
          # backpressure decision — docs/WS_RECORDER_DROP_RETHINK.md). Samples
          # buffer ETS + mailbox depths every second; observes only.
          ReactiveProxy.Telemetry.RecordingBufferDepth,
          # Pool manager for graceful pool recreation when settings change
          ReactiveProxy.Proxy.PoolManager,
          # Socket monitor to detect leaks
          ReactiveProxy.Proxy.SocketMonitor,
          # Passthrough stats collector for aggregating proxy statistics
          ReactiveProxy.Proxy.PassthroughStatsCollector,
          # Passthrough stats aggregator for hourly/daily rollups and cleanup
          ReactiveProxy.Proxy.PassthroughStatsAggregator,
          # Routing rule engine for processing request transformations
          ReactiveProxy.Proxy.RoutingRuleEngine,
          # Compiled rules runtime manager for hot-code reloading
          ReactiveProxy.RoutingRules.Runtime,
          # Compilation supervisor for managing rule compilation
          ReactiveProxy.RoutingRules.CompilationSupervisor,
          # Compiled tests runtime manager for hot-code reloading of mocks/spies
          ReactiveProxy.Testing.TestsRuntime,
          # WebSocket recorder for tracking WebSocket sessions and messages
          ReactiveProxy.Proxy.WebSocketRecorder,
          # WebSocket session cleanup worker for periodic stale session removal
          ReactiveProxy.Proxy.WebSocketSessionCleanupWorker,
          # Connection cleanup worker for marking orphaned connections as closed on restart
          ReactiveProxy.Proxy.ConnectionCleanupWorker,
          # Temp file cleanup worker for removing orphaned streaming body files
          ReactiveProxy.TempFileCleanup,
          # Rate limit manager for tracking counters and mode state
          ReactiveProxy.RateLimiting.RateLimitManager,
          # Registry for broadcasting stream budget SETTINGS updates to Http2Handlers
          {Registry, keys: :duplicate, name: ReactiveProxy.Http2HandlerRegistry},
          # Adaptive H2 inbound window based on system RAM pressure.
          # Placed before StreamBudget so the persistent_term key is populated before
          # any H2 connection expansion logic runs.
          ReactiveProxy.Proxy.MemoryPressure,
          # Per-tenant HTTP/2 stream budget (AIMD adaptive limiting).
          # Placed before SettingsCache so that under :rest_for_one, a StreamBudget
          # crash restarts SettingsCache and the proxy server (ensuring clean state),
          # but does not restart earlier children (WebSocketRecorder, RateLimitManager, etc.).
          # StreamBudget is designed to be recoverable:
          # ETS tables are recreated in init, and in-flight streams gracefully degrade.
          ReactiveProxy.Proxy.StreamBudget,
          # Settings cache MUST come before proxy server (server depends on it)
          ReactiveProxy.SettingsCache,
          # Connection admission controller for overload protection
          # Limits concurrent handshakes to prevent CPU exhaustion under load
          ReactiveProxy.Proxy.ConnectionAdmission,
          # Auth rate limiter for blocking IPs with too many failed auth attempts
          ReactiveProxy.Proxy.AuthRateLimiter,
          # Single-use loopback auth tokens for the replay/probe executors.
          # Must start before HttpProxyServer so the Authenticator can consume
          # tokens on the first request.
          ReactiveProxy.Proxy.InternalAuth,
          # Reaps per-connection handler processes for ConnectionTracker cleanup.
          # Must start before AcceptWorkerSupervisor so workers can hand off
          # handler monitoring to it instead of blocking their own accept loops.
          ReactiveProxy.Proxy.ConnectionReaper,
          # Accept worker supervisor - manages the pool of accept workers
          # Must start before HttpProxyServer so it's ready to receive workers
          ReactiveProxy.Proxy.AcceptWorkerSupervisor,
          # Streaming-path upstream connection registries/supervisors (FR-017a/b).
          # Must come before HttpProxyServer so codecs can acquire holders.
          ReactiveProxy.Proxy.Streaming.H2HolderRegistry,
          ReactiveProxy.Proxy.Streaming.H2HolderSupervisor,
          # Per-key acquire serializer registry + supervisor — closes
          # the race that previously let concurrent `acquire/5` calls
          # spawn duplicate upstream holders for the same key.
          ReactiveProxy.Proxy.Streaming.H2AcquireRegistry,
          ReactiveProxy.Proxy.Streaming.H2AcquireSupervisor,
          # H1 streaming-path connection pools (FR-017a). One poolboy
          # pool per (tenant_id, host, port, scheme), spawned lazily by
          # H1ConnectionPool.acquire/5 and named via H1PoolRegistry.
          ReactiveProxy.Proxy.Streaming.H1PoolRegistry,
          ReactiveProxy.Proxy.Streaming.H1PoolSupervisor,
          # Idle-pool sweeper. Owns the activity-tracking ETS table that
          # H1ConnectionPool.transaction/3 writes to on every checkout.
          ReactiveProxy.Proxy.Streaming.H1PoolSweeper
        ] ++ proxy_server_child()

    # Use :rest_for_one strategy:
    # If SettingsCache (or any earlier child) crashes and restarts,
    # HttpProxyServer will also restart to ensure it doesn't operate
    # with stale cached data or missing dependencies.
    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp performance_metrics_child do
    if ReactiveProxy.Licensing.feature_enabled?(:metrics) do
      [ReactiveProxy.Telemetry.PerformanceMetrics]
    else
      []
    end
  end

  defp exchange_buffer_child do
    # Only start ExchangeBuffer when adaptive buffering is enabled
    if Application.get_env(:reactive_proxy, :exchange_buffer_enabled, false) do
      buffer_config = Application.get_env(:reactive_proxy, :exchange_buffer, [])
      [{ReactiveProxy.Proxy.ExchangeBuffer, buffer_config}]
    else
      []
    end
  end

  defp websocket_session_buffer_child do
    # WebSocketSessionBuffer is always enabled - handles batching under load
    buffer_config = Application.get_env(:reactive_proxy, :websocket_session_buffer, [])
    [{ReactiveProxy.Proxy.WebSocketSessionBuffer, buffer_config}]
  end

  defp websocket_message_buffer_child do
    # WebSocketMessageBuffer is always enabled - handles batching under load
    buffer_config = Application.get_env(:reactive_proxy, :websocket_message_buffer, [])
    [{ReactiveProxy.Proxy.WebSocketMessageBuffer, buffer_config}]
  end

  defp test_execution_buffer_child do
    # TestExecutionBuffer is always enabled - batches test execution inserts
    buffer_config = Application.get_env(:reactive_proxy, :test_execution_buffer, [])
    [{ReactiveProxy.Testing.TestExecutionBuffer, buffer_config}]
  end

  defp proxy_server_child do
    # Start proxy server unless explicitly disabled
    # In test environment, set DISABLE_PROXY_SERVER=true
    if System.get_env("DISABLE_PROXY_SERVER") != "true" do
      # Precedence: :proxy (env var overrides) -> :proxy_defaults (config.exs)
      proxy_config = Application.get_env(:reactive_proxy, :proxy, [])
      proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])

      proxy_port =
        Keyword.get(proxy_config, :port, Keyword.get(proxy_defaults, :port, 8888))

      accept_workers =
        Keyword.get(
          proxy_config,
          :accept_workers,
          Keyword.get(proxy_defaults, :accept_workers, 10)
        )

      [{ReactiveProxy.Proxy.HttpProxyServer, [port: proxy_port, accept_workers: accept_workers]}]
    else
      []
    end
  end
end

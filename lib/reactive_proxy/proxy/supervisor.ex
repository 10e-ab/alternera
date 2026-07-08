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
  2. RecordingAndCleanupSupervisor - one_for_one island for pure observability and
     cleanup children (telemetry metrics, SocketMonitor, passthrough stats,
     WebSocketRecorder, session/connection/temp-file cleanup workers). A crash
     inside it restarts only the crashed child — NOT the proxy server. It sits
     before the listener so boot ordering is preserved (connection sweep and
     recorder registration complete before the first accept). See its
     moduledoc for the degradation contract.
  3. PoolManager - graceful pool recreation when settings change
  4. RoutingRuleEngine - processes routing rule transformations
  5. Runtime - manages compiled routing rules
  6. CompilationSupervisor - compiles routing rules
  7. TestsRuntime - manages compiled tests/mocks
  8. RateLimitManager - manages rate limiting counters and mode state
  9. MemoryPressure - adaptive H2 inbound window based on system RAM
  10. StreamBudget - per-tenant HTTP/2 stream budget
  11. SettingsCache - caches tenant settings
  12. ConnectionAdmission / AuthRateLimiter / InternalAuth / ConnectionReaper
  13. AcceptWorkerSupervisor - DynamicSupervisor for accept workers
  14. Streaming registries/supervisors (H2 holders, H1 pools)
  15. HttpProxyServer - LAST (depends on all of the above)

  If any direct child crashes and restarts, all later children (including the
  proxy server) also restart, ensuring they never operate with stale or
  missing dependencies. Observability/cleanup children are deliberately NOT
  direct children for exactly that reason — they have no data-plane
  dependents, so their crashes must not close the listen socket
  (see RecordingAndCleanupSupervisor).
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
        ReactiveProxy.StreamBuffer
      ] ++
        exchange_buffer_child() ++
        websocket_session_buffer_child() ++
        websocket_message_buffer_child() ++
        test_execution_buffer_child() ++
        [
          # One-for-one island for pure observability/cleanup children
          # (telemetry metrics, SocketMonitor, passthrough stats,
          # WebSocketRecorder, cleanup workers). Placed before the listener so
          # boot ordering is preserved, but crashes inside it CANNOT restart
          # the proxy server. See RecordingAndCleanupSupervisor moduledoc.
          ReactiveProxy.Proxy.RecordingAndCleanupSupervisor,
          # Pool manager for graceful pool recreation when settings change
          ReactiveProxy.Proxy.PoolManager,
          # Routing rule engine for processing request transformations
          ReactiveProxy.Proxy.RoutingRuleEngine,
          # Compiled rules runtime manager for hot-code reloading
          ReactiveProxy.RoutingRules.Runtime,
          # Compilation supervisor for managing rule compilation
          ReactiveProxy.RoutingRules.CompilationSupervisor,
          # Compiled tests runtime manager for hot-code reloading of mocks/spies
          ReactiveProxy.Testing.TestsRuntime,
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
          # but does not restart earlier children (RecordingAndCleanupSupervisor,
          # RateLimitManager, etc.).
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
    #
    # Intensity is chosen explicitly (default would be 3 in 5s). Each
    # cascade through the listener costs ~10s of graceful drain, so slow
    # cascades can never trip any small-window limit — this ceiling only
    # matters for fast-failing restarts (a child crashing in init, e.g.
    # SettingsCache's initial DB load during an outage). 10 in 10s rides
    # out a brief DB blip instead of giving up after ~3 quick failures,
    # while still escalating to the application supervisor (and app exit,
    # which ops will notice) if the tree genuinely cannot come up.
    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 10, max_seconds: 10)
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

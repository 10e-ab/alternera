defmodule ReactiveProxy.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # SSL debugging can be enabled via environment variable if needed
    if System.get_env("ENABLE_SSL_DEBUG") == "true" do
      :application.set_env(:ssl, :debug, true)
      :application.set_env(:ssl, :log_level, :debug)
      IO.puts("SSL low-level debugging enabled")
    end

    # Initialize SSL certificate manager
    ReactiveProxy.SSL.CertificateManager.init()

    # Initialize proxy authentication cache
    ReactiveProxy.Proxy.Authenticator.init_cache()

    # Initialize routing rules cache (ETS table)
    ReactiveProxy.RoutingRules.start_cache()

    children =
      [
        ReactiveProxyWeb.Telemetry,
        ReactiveProxy.Repo,
        {DNSCluster, query: Application.get_env(:reactive_proxy, :dns_cluster_query) || :ignore},
        {Phoenix.PubSub, name: ReactiveProxy.PubSub},
        # Finch HTTP client for Mint-based requests (kept for backward compatibility)
        finch_child_spec(),
        # Connection pool manager for HTTP client
        ReactiveProxy.Proxy.ConnectionPoolManager,
        # Tenant-isolated HTTP client with Finch pools and automatic protocol negotiation
        ReactiveProxy.Proxy.TenantPoolHttpClient,
        # Protocol detection and caching
        ReactiveProxy.Proxy.ProtocolCache,
        # Mint-based HTTP client with direct protocol detection
        ReactiveProxy.Proxy.MintPoolHttpClient,
        # Fast HTTP client with optimized pooling (single global pool)
        ReactiveProxy.Proxy.FastHttpClient,
        # Registry for HTTP worker pool
        {Registry, keys: :duplicate, name: ReactiveProxy.HttpWorkerRegistry},
        # HTTP worker pool for message-passing based requests
        ReactiveProxy.Proxy.HttpWorkerPool,
        # HTTP/1 per-tenant pool manager using Finch (kept for backward compatibility)
        ReactiveProxy.Proxy.Http1PoolManager,
        # Registry to track LiveView pause states
        {Registry, keys: :duplicate, name: ReactiveProxy.LiveViewRegistry},
        # Proxy message buffer GenServer
        ReactiveProxy.ProxyMessageBuffer,
        # ProxyMonitor telemetry metrics
        ReactiveProxy.Telemetry.ProxyMonitorMetrics,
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
        # WebSocket recorder for tracking WebSocket sessions and messages
        ReactiveProxy.Proxy.WebSocketRecorder,
        # WebSocket session cleanup worker for periodic stale session removal
        ReactiveProxy.Proxy.WebSocketSessionCleanupWorker,
        # Start settings cache before proxy server
        ReactiveProxy.SettingsCache,
        # Start a worker by calling: ReactiveProxy.Worker.start_link(arg)
        # {ReactiveProxy.Worker, arg},
        # Start to serve requests, typically the last entry
        ReactiveProxyWeb.Endpoint,
        {Absinthe.Subscription, ReactiveProxyWeb.Endpoint},
        AshGraphql.Subscription.Batcher,
        {AshAuthentication.Supervisor, [otp_app: :reactive_proxy]}
      ] ++ proxy_server_child()

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: ReactiveProxy.Supervisor]

    case Supervisor.start_link(children, opts) do
      {:ok, _pid} = result ->
        # Clean up stale WebSocket sessions from previous server runs
        Task.start(fn ->
          # Use 0 minutes to close any "connected"/"connecting" sessions immediately
          ReactiveProxy.Proxy.WebSocketSessionCleanup.cleanup_stale_sessions(
            stale_after_minutes: 0
          )
        end)

        # Attach telemetry handlers after supervisor starts
        ReactiveProxy.Telemetry.PassthroughMetrics.attach_handlers()
        ReactiveProxy.Telemetry.RoutingRulesHandler.setup()
        result

      error ->
        error
    end
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    ReactiveProxyWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp proxy_server_child do
    # Start proxy server unless explicitly disabled
    # In test environment, set DISABLE_PROXY_SERVER=true
    if System.get_env("DISABLE_PROXY_SERVER") != "true" do
      proxy_port = System.get_env("PROXY_PORT", "8888") |> String.to_integer()
      [{ReactiveProxy.Proxy.HttpProxyServer, [port: proxy_port]}]
    else
      []
    end
  end

  defp finch_child_spec do
    # Configure Finch pools for different protocols
    # Default configuration for most hosts
    default_pool_config = [
      size: 50,
      count: 1,
      conn_opts: [
        transport_opts: [
          verify: :verify_none
        ]
      ]
    ]

    {Finch,
     name: ReactiveProxy.Finch,
     pools: %{
       default: default_pool_config
     }}
  end
end

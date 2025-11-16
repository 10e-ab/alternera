defmodule ReactiveProxy.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application
  require Logger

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

    # Add logger file backends (Elixir 1.19/OTP 28 approach)
    LoggerBackends.add({LoggerFileBackend, :debug_log})
    LoggerBackends.add({LoggerFileBackend, :info_log})
    LoggerBackends.add({LoggerFileBackend, :error_log})

    LoggerBackends.configure({LoggerFileBackend, :debug_log},
      path: "logs/debug.log",
      level: :debug,
      format: "$date $time [$level] $message\n",
      metadata: [:request_id]
    )

    LoggerBackends.configure({LoggerFileBackend, :info_log},
      path: "logs/reactive_proxy.log",
      level: :info,
      format: "$date $time [$level] $message\n",
      metadata: [:request_id]
    )

    LoggerBackends.configure({LoggerFileBackend, :error_log},
      path: "logs/error.log",
      level: :error,
      format: "$date $time [$level] $message\n",
      metadata: [:request_id]
    )

    children = [
      # Core infrastructure (independent services)
      ReactiveProxyWeb.Telemetry,
      ReactiveProxy.Repo,
      {Oban, Application.fetch_env!(:reactive_proxy, Oban)},
      {DNSCluster, query: Application.get_env(:reactive_proxy, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: ReactiveProxy.PubSub},
      # Registry to track LiveView pause states
      {Registry, keys: :duplicate, name: ReactiveProxy.LiveViewRegistry},
      # ProxyMonitor telemetry metrics
      ReactiveProxy.Telemetry.ProxyMonitorMetrics,

      # Proxy infrastructure supervisor (manages all proxy-related processes)
      # Uses :rest_for_one strategy internally to handle dependencies
      ReactiveProxy.Proxy.Supervisor,

      # Web UI and GraphQL (depends on core + proxy infrastructure)
      ReactiveProxyWeb.Endpoint,
      {Absinthe.Subscription, ReactiveProxyWeb.Endpoint},
      AshGraphql.Subscription.Batcher,
      {AshAuthentication.Supervisor, [otp_app: :reactive_proxy]}
    ]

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
end

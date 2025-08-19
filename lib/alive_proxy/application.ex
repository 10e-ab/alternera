defmodule AliveProxy.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Enable low-level SSL debugging in development
    if Mix.env() == :dev do
      # Enable SSL application debug logging
      :application.set_env(:ssl, :debug, true)
      :application.set_env(:ssl, :log_level, :debug)

      # Enable kernel inet debugging for socket operations
      # :application.set_env(:kernel, :inet_default_connect_options, [{:debug, true}])
      # :application.set_env(:kernel, :inet_default_listen_options, [{:debug, true}])

      IO.puts("SSL low-level debugging enabled")
    end

    # Initialize SSL certificate manager
    AliveProxy.SSL.CertificateManager.init()
    
    # Initialize proxy authentication cache
    AliveProxy.Proxy.Authenticator.init_cache()

    children =
      [
        AliveProxyWeb.Telemetry,
        AliveProxy.Repo,
        {DNSCluster, query: Application.get_env(:alive_proxy, :dns_cluster_query) || :ignore},
        {Phoenix.PubSub, name: AliveProxy.PubSub},
        # Registry to track LiveView pause states
        {Registry, keys: :duplicate, name: AliveProxy.LiveViewRegistry},
        # Proxy message buffer GenServer
        AliveProxy.ProxyMessageBuffer,
        # ProxyMonitor telemetry metrics
        AliveProxy.Telemetry.ProxyMonitorMetrics,
        # Socket monitor to detect leaks
        AliveProxy.Proxy.SocketMonitor,
        # Start settings cache before proxy server
        AliveProxy.SettingsCache,
        # Start a worker by calling: AliveProxy.Worker.start_link(arg)
        # {AliveProxy.Worker, arg},
        # Start to serve requests, typically the last entry
        AliveProxyWeb.Endpoint,
        {Absinthe.Subscription, AliveProxyWeb.Endpoint},
        AshGraphql.Subscription.Batcher,
        {AshAuthentication.Supervisor, [otp_app: :alive_proxy]}
      ] ++ proxy_server_child()

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: AliveProxy.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    AliveProxyWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp proxy_server_child do
    # Only start the proxy server if not in test environment
    if Mix.env() != :test do
      [{AliveProxy.Proxy.SimpleServer, [port: 8080]}]
    else
      []
    end
  end
end

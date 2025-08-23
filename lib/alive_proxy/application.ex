defmodule AliveProxy.Application do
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
    # Start proxy server unless explicitly disabled
    # In test environment, set DISABLE_PROXY_SERVER=true
    if System.get_env("DISABLE_PROXY_SERVER") != "true" do
      proxy_port = System.get_env("PROXY_PORT", "8888") |> String.to_integer()
      [{AliveProxy.Proxy.HttpProxyServer, [port: proxy_port]}]
    else
      []
    end
  end
end

defmodule App10eProxy.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Initialize SSL certificate manager
    App10eProxy.SSL.CertificateManager.init()

    children = [
      App10eProxyWeb.Telemetry,
      App10eProxy.Repo,
      {DNSCluster, query: Application.get_env(:app_10e_proxy, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: App10eProxy.PubSub},
      # Start a worker by calling: App10eProxy.Worker.start_link(arg)
      # {App10eProxy.Worker, arg},
      # Start to serve requests, typically the last entry
      App10eProxyWeb.Endpoint,
      {Absinthe.Subscription, App10eProxyWeb.Endpoint},
      AshGraphql.Subscription.Batcher,
      {AshAuthentication.Supervisor, [otp_app: :app_10e_proxy]},
      # Start the HTTP proxy server
      {App10eProxy.Proxy.SimpleServer, [port: 8899]}
    ]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: App10eProxy.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    App10eProxyWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end

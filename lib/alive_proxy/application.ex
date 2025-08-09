defmodule AliveProxy.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Initialize SSL certificate manager
    AliveProxy.SSL.CertificateManager.init()

    children = [
      AliveProxyWeb.Telemetry,
      AliveProxy.Repo,
      {DNSCluster, query: Application.get_env(:alive_proxy, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: AliveProxy.PubSub},
      # Start a worker by calling: AliveProxy.Worker.start_link(arg)
      # {AliveProxy.Worker, arg},
      # Start to serve requests, typically the last entry
      AliveProxyWeb.Endpoint,
      {Absinthe.Subscription, AliveProxyWeb.Endpoint},
      AshGraphql.Subscription.Batcher,
      {AshAuthentication.Supervisor, [otp_app: :alive_proxy]},
      # Start the HTTP proxy server
      {AliveProxy.Proxy.SimpleServer, [port: 8080]}
    ]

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
end

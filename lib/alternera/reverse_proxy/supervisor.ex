defmodule Alternera.ReverseProxy.Supervisor do
  @moduledoc """
  Supervises the reverse-proxy ingress: the site cache and the plain and
  TLS listeners.

  `child_spec_if_enabled/0` includes it in `Alternera.Application`'s
  children only when the installation flag
  `config :alternera, :reverse_proxy, enabled: true` is set — with it
  off, no reverse process starts and no reverse port is ever opened,
  regardless of tenant configuration.

  Tenant-level and site-level gating are runtime concerns handled by
  `Alternera.Proxy.SiteCache`, not by supervision.
  """

  use Supervisor

  def start_link(init_arg) do
    Supervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @doc """
  Returns `[child_spec]` when the installation flag allows the reverse proxy,
  `[]` otherwise. Intended for `++` inclusion in `Alternera.Application`
  children.
  """
  @spec child_spec_if_enabled() :: [Supervisor.child_spec() | module()]
  def child_spec_if_enabled do
    config = Application.get_env(:alternera, :reverse_proxy, [])

    # A load node listens at no door (`Alternera.NodeRole`).
    if Keyword.get(config, :enabled, false) == true and not Alternera.NodeRole.load?(),
      do: [__MODULE__],
      else: []
  end

  @impl true
  def init(init_arg), do: start_listeners(init_arg)

  defp start_listeners(_init_arg) do
    # Config is read here (not at child_spec time) so test-time app-env
    # overrides set right before `start_supervised!` take effect. Each
    # listener binds its port in its own `init/1`, so both ports are
    # LISTENING by the time `Supervisor.start_link/2` returns (the
    # listener contract the integration test helper relies on).
    config = Application.get_env(:alternera, :reverse_proxy, [])
    accept_workers = Keyword.get(config, :accept_workers, 4)

    children = [
      Alternera.Proxy.SiteCache,
      {Alternera.ReverseProxy.Listener,
       mode: :plain, port: Keyword.get(config, :http_port, 8080), accept_workers: accept_workers},
      {Alternera.ReverseProxy.Listener,
       mode: :tls, port: Keyword.get(config, :tls_port, 8443), accept_workers: accept_workers}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end

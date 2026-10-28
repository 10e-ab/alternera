defmodule AlterneraProxy.ReverseProxy.Supervisor do
  @moduledoc """
  Supervises the reverse-proxy ingress: the site cache and the plain and
  TLS listeners.

  Two gates decide whether it runs. `child_spec_if_enabled/0` includes it in
  `AlterneraProxy.Application`'s children only when the installation flag
  `config :alternera_proxy, :reverse_proxy, enabled: true` is set — with it
  off, no reverse process starts and no reverse port is ever opened,
  regardless of tenant configuration. `init/1` then consults
  `Licensing.feature_enabled_at_boot?(:reverse_proxy)`, the boot snapshot,
  and returns `:ignore` when the installation is not licensed for it; the
  licence lives in the database and is read by `Licensing.Loader` after the
  children list is built, so the check cannot happen at child-spec time.

  Tenant-level and site-level gating are runtime concerns handled by
  `AlterneraProxy.ReverseProxy.SiteCache`, not by supervision.
  """

  use Supervisor

  alias AlterneraProxy.Licensing

  def start_link(init_arg) do
    Supervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @doc """
  Returns `[child_spec]` when the installation flag allows the reverse proxy,
  `[]` otherwise. Intended for `++` inclusion in `AlterneraProxy.Application`
  children.

  The licensing half of the gate is NOT decided here. The children list is
  built before the supervision tree starts, and the licence key lives in the
  database, which `Licensing.Loader` reads only once the Repo is up. So the
  licence is checked in `init/1`, which runs after the loader, and an
  unlicensed installation gets `:ignore`: the child sits in the tree with no
  process, no port is opened, and nothing restarts it until the next boot.
  """
  @spec child_spec_if_enabled() :: [Supervisor.child_spec() | module()]
  def child_spec_if_enabled do
    config = Application.get_env(:alternera_proxy, :reverse_proxy, [])

    if Keyword.get(config, :enabled, false) == true, do: [__MODULE__], else: []
  end

  @impl true
  def init(init_arg) do
    if Licensing.feature_enabled_at_boot?(:reverse_proxy),
      do: start_listeners(init_arg),
      else: :ignore
  end

  defp start_listeners(_init_arg) do
    # Config is read here (not at child_spec time) so test-time app-env
    # overrides set right before `start_supervised!` take effect. Each
    # listener binds its port in its own `init/1`, so both ports are
    # LISTENING by the time `Supervisor.start_link/2` returns (the
    # listener contract the integration test helper relies on).
    config = Application.get_env(:alternera_proxy, :reverse_proxy, [])
    accept_workers = Keyword.get(config, :accept_workers, 4)

    children = [
      AlterneraProxy.ReverseProxy.SiteCache,
      {AlterneraProxy.ReverseProxy.Listener,
       mode: :plain, port: Keyword.get(config, :http_port, 8080), accept_workers: accept_workers},
      {AlterneraProxy.ReverseProxy.Listener,
       mode: :tls, port: Keyword.get(config, :tls_port, 8443), accept_workers: accept_workers}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end

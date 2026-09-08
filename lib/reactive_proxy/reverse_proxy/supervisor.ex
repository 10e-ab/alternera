defmodule ReactiveProxy.ReverseProxy.Supervisor do
  @moduledoc """
  Supervision tree for the reverse-proxy ingress (feature 026).

  A `:one_for_one` sibling of `ReactiveProxy.Proxy.Supervisor` — deliberately
  NOT part of that `:rest_for_one` chain, so reverse-listener restarts never
  bounce the forward proxy and vice versa.

  This supervisor is only included in the application child list when BOTH
  gates hold (see `child_spec_if_enabled/0`):

    * the installation feature flag `config :reactive_proxy, :reverse_proxy,
      enabled: true` — with it off, no reverse process starts and no reverse
      port is ever opened, regardless of tenant configuration
    * `Licensing.feature_enabled_at_boot?(:reverse_proxy)` — the boot
      snapshot, per the Licensing rule that supervisor init paths must never
      sit on a live licensing check

  Tenant-level and site-level gating are runtime concerns handled by
  `ReactiveProxy.ReverseProxy.SiteCache`, not by supervision.
  """

  use Supervisor

  alias ReactiveProxy.Licensing

  def start_link(init_arg) do
    Supervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @doc """
  Returns `[child_spec]` when the installation flag allows the reverse proxy,
  `[]` otherwise. Intended for `++` inclusion in `ReactiveProxy.Application`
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
    config = Application.get_env(:reactive_proxy, :reverse_proxy, [])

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
    config = Application.get_env(:reactive_proxy, :reverse_proxy, [])
    accept_workers = Keyword.get(config, :accept_workers, 4)

    children = [
      ReactiveProxy.ReverseProxy.SiteCache,
      {ReactiveProxy.ReverseProxy.Listener,
       mode: :plain, port: Keyword.get(config, :http_port, 8080), accept_workers: accept_workers},
      {ReactiveProxy.ReverseProxy.Listener,
       mode: :tls, port: Keyword.get(config, :tls_port, 8443), accept_workers: accept_workers}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end

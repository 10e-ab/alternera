defmodule AlterneraProxy.PluginHosts.Supervisor do
  @moduledoc """
  Supervises one kind's plugin hosts (`PluginHosts.Kind`, the `:kind`
  option): a registry of pools by name, the registry their ready members
  join, the `:pg` scope they join across the cluster with the cache of
  what other nodes run (`PluginHosts.Cluster`), a `DynamicSupervisor` with
  one `PluginHosts.Pool` per host the kind's application environment
  configures (`AlterneraProxy.PluginHosts`), and the `PluginHosts.Starter`
  that starts each pool once its tenant's slug is looked up, and the
  `PluginHosts.Refresher` that restarts the members of a host whose tenant
  variables changed. Each kind's plugin
  package starts one in its own application. A Host restarts its own OS
  process; a supervisor here restarts a Host or a Pool only if it crashed
  itself, which is a bug in it, not in the plugin. Nothing a host does
  reaches the processes around this supervisor.
  """

  use Supervisor

  require Logger

  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Cluster
  alias AlterneraProxy.PluginHosts.Refresher
  alias AlterneraProxy.PluginHosts.Starter

  def child_spec(opts) do
    kind = Keyword.fetch!(opts, :kind)
    %{id: {__MODULE__, kind}, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}
  end

  def start_link(opts) do
    kind = Keyword.fetch!(opts, :kind)
    Supervisor.start_link(__MODULE__, kind, name: Module.concat(kind, HostSupervisor))
  end

  @impl true
  def init(kind) do
    Enum.each(PluginHosts.invalid_hosts(kind), &log_invalid(kind, &1))

    children = [
      {Registry, keys: :unique, name: PluginHosts.registry(kind)},
      # Pool members, under {:pool, key}, while they are ready.
      {Registry, keys: :duplicate, name: PluginHosts.pool_registry(kind)},
      # The nodes that configure each host, their ready members and
      # outages across the cluster, and what this node knows of hosts it
      # does not configure.
      Cluster.pg_child_spec(kind),
      Cluster.child_spec(kind),
      Starter.pools_child_spec(kind),
      # Should it restart, it finds the pools still running.
      Starter.child_spec(kind),
      # Restarts the members of a host whose tenant variables changed.
      Refresher.child_spec(kind)
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp log_invalid(kind, {entry, problem}) do
    Logger.error(
      "#{kind.host_label()} plugin host #{Map.get(entry, :name)} not started: " <>
        problem
    )
  end
end

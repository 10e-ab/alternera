defmodule AlterneraProxy.PluginHosts.Supervisor do
  @moduledoc """
  Supervises one kind's plugin hosts (`PluginHosts.Kind`, the `:kind`
  option): a registry of pools by name, the registry their ready members
  join, the `:pg` scope they join across the cluster with the cache of
  what other nodes run (`PluginHosts.Cluster`), and one `PluginHosts.Pool`
  per host the kind's application environment configures
  (`AlterneraProxy.PluginHosts`). Each kind's plugin
  package starts one in its own application. A Host restarts its own OS
  process; a supervisor here restarts a Host or a Pool only if it crashed
  itself, which is a bug in it, not in the plugin. Nothing a host does
  reaches the processes around this supervisor.
  """

  use Supervisor

  require Logger

  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Cluster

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
    Enum.each(PluginHosts.configured(kind), &warn_without_tenants(kind, &1))
    pools = Enum.map(PluginHosts.configured(kind), &PluginHosts.pool_child(kind, &1))

    children =
      [
        {Registry, keys: :unique, name: PluginHosts.registry(kind)},
        # Pool members, under {:pool, name}, while they are ready.
        {Registry, keys: :duplicate, name: PluginHosts.pool_registry(kind)},
        # The nodes that configure each host, their ready members and
        # outages across the cluster, and what this node knows of hosts it
        # does not configure.
        Cluster.pg_child_spec(kind),
        Cluster.child_spec(kind)
      ] ++ pools

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp log_invalid(kind, entry) do
    Logger.error(
      "#{kind.host_label()} plugin host #{entry.name} not started: " <>
        PluginHosts.problem(entry)
    )
  end

  defp warn_without_tenants(_kind, %{tenants: tenants}) when tenants == :all or is_list(tenants),
    do: :ok

  defp warn_without_tenants(kind, entry) do
    Logger.warning(
      "#{kind.host_label()} plugin host #{entry.name} has no `tenants` (:all or a list): " <>
        "no tenant can call it"
    )
  end
end

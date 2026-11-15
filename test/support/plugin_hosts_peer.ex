defmodule AlterneraProxy.PluginHosts.ClusterPeer do
  @moduledoc """
  Boots the Camel kind's plugin hosts runtime (`PluginHosts.Supervisor`)
  with no hosts configured, and no other part of the application, on a
  `:peer` node, for the cluster tests of plugin hosts. Lives here rather
  than in the test because test modules are compiled in memory and a peer
  could not load one.
  """

  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.{Cluster, Pool}
  alias AlterneraProxy.Plugins.Camel

  def boot(test_node) do
    true = Node.connect(test_node)
    {:ok, _} = Application.ensure_all_started(:logger)
    Application.put_env(:alternera_plugin_camel, :hosts, [])

    # Owned by this spawned process: the caller is an `:erpc` process,
    # which ends with the call and would take the supervisor with it.
    caller = self()

    spawn(fn ->
      {:ok, _supervisor} = PluginHosts.Supervisor.start_link(kind: Camel)
      send(caller, :booted)
      Process.sleep(:infinity)
    end)

    receive do
      :booted -> :ok
    after
      5_000 -> raise "peer did not boot"
    end
  end

  @doc """
  Makes this node run a pool of Camel host `entry` whose members are all
  down: its entry configured and a `Pool` of `min: 0` registered as its
  pool, which starts no member. `PluginHosts.local?/2` is then true and a
  call finds no ready member. With `announce: true` it announces the host
  to the cluster (`Cluster.announce/3`), as a configured pool does; a
  member it starts fails, its spec being empty. `tenant_id` (an option) is
  the tenant the pool belongs to.
  """
  def down_pool(entry, opts \\ []) do
    Application.put_env(:alternera_plugin_camel, :hosts, [entry])
    caller = self()

    # A pool that starts no member (`min: 0`), as a pool whose members have
    # all stopped is to its callers. Its spec is read only when a member
    # starts.
    key = PluginHosts.key(Keyword.fetch!(opts, :tenant_id), entry.name)

    spawn(fn ->
      {:ok, _} =
        Pool.start_link(
          name: key,
          min: 0,
          max: 1,
          spec: %{},
          scope: if(Keyword.get(opts, :announce, false), do: Cluster.scope(Camel)),
          registry: PluginHosts.pool_registry(Camel),
          supervisor_name:
            {:via, Registry, {PluginHosts.registry(Camel), {:pool_sup, key}, entry}}
        )

      send(caller, :registered)
      Process.sleep(:infinity)
    end)

    receive do
      :registered -> :ok
    after
      5_000 -> raise "pool not registered"
    end
  end

  @doc """
  Puts a process of this node in the `{:pool, key}` group of the Camel
  scope, as a ready member joins it: other nodes then count this node as
  one with a ready member of host `key` (`PluginHosts.key/2`).
  """
  def stand_in_ready(key) do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    :ok = Cluster.join(Cluster.scope(Camel), key, pid)
    pid
  end

  @doc """
  Puts a process of this node in the `{:outage, key}` group of the Camel
  scope, as a manager whose members cannot start does: other nodes then
  forward to this node last. It leaves the group when it is killed.
  """
  def stand_in_outage(key) do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    :ok = Cluster.outage(Cluster.scope(Camel), key, pid, true)
    pid
  end
end

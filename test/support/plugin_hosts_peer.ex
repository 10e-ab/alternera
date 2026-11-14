defmodule AlterneraProxy.PluginHosts.ClusterPeer do
  @moduledoc """
  Boots the Camel kind's plugin hosts runtime (`PluginHosts.Supervisor`)
  with no hosts configured, and no other part of the application, on a
  `:peer` node, for the cluster tests of plugin hosts. Lives here rather
  than in the test because test modules are compiled in memory and a peer
  could not load one.
  """

  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Pool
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
  call finds no ready member.
  """
  def down_pool(entry) do
    Application.put_env(:alternera_plugin_camel, :hosts, [entry])
    caller = self()

    # A pool that starts no member (`min: 0`, which a configured entry may
    # not say yet), as a pool whose members have all stopped is to its
    # callers. Its spec is read only when a member starts.
    spawn(fn ->
      {:ok, _} =
        Pool.start_link(
          name: entry.name,
          min: 0,
          max: 1,
          spec: %{},
          registry: PluginHosts.pool_registry(Camel),
          supervisor_name:
            {:via, Registry, {PluginHosts.registry(Camel), {:pool_sup, entry.name}}}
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
end

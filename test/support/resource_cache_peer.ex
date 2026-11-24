defmodule AlterneraProxy.Resources.ResourceCachePeer do
  @moduledoc """
  Boots what a resource lookup reads on a `:peer` node: the PubSub, a real
  `Repo` on the test database (the resource repo is routed to it in the
  tests) and `Resources.Cache`. Lives here rather than in the test because
  test modules are compiled in memory and a peer could not load one.
  """

  alias AlterneraProxy.Repo
  alias AlterneraProxy.Resources.Cache

  @apps ~w(logger telemetry crypto ssl phoenix_pubsub postgrex ecto_sql ash)a

  @doc "Starts the node's side; `envs` is `[{app, env}]` to copy from the test node."
  def boot(test_node, envs) do
    true = Node.connect(test_node)
    Enum.each(envs, fn {app, env} -> Application.put_all_env([{app, env}]) end)
    Enum.each(@apps, &({:ok, _} = Application.ensure_all_started(&1)))

    # The test's pool is the sandbox; a peer reads what the test committed.
    Application.put_env(
      :alternera_proxy,
      Repo,
      :alternera_proxy
      |> Application.fetch_env!(Repo)
      |> Keyword.merge(pool: DBConnection.ConnectionPool, pool_size: 2)
    )

    # Owned by this spawned process: the caller is an `:erpc` process, which
    # ends with the call and would take the tables and the links with it.
    caller = self()

    spawn(fn ->
      {:ok, _supervisor} =
        Supervisor.start_link([{Phoenix.PubSub, name: AlterneraProxy.PubSub}, Repo, Cache],
          strategy: :one_for_one
        )

      send(caller, :booted)
      Process.sleep(:infinity)
    end)

    receive do
      :booted -> :ok
    after
      30_000 -> raise "peer did not boot"
    end
  end

  @doc "Tells `test_pid` when a broadcast on `topic` reaches this node: the cluster has joined."
  def echo(topic, test_pid) do
    spawn(fn ->
      :ok = Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, topic)

      receive do
        :ping -> send(test_pid, :pong)
      end
    end)

    :ok
  end
end

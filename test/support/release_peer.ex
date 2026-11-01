defmodule AlterneraProxy.Pipelines.ReleasePeer do
  @moduledoc """
  Boots what a request of a tenant under release control reads on a `:peer`
  node: the PubSub, a real `Repo` on the test database, `SettingsCache`, the
  pipelines cache and `Pipelines.Engine`. Lives here rather than in the test
  because test modules are compiled in memory and a peer could not load one.
  """

  alias AlterneraProxy.Pipelines.Cache
  alias AlterneraProxy.Pipelines.Engine
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SettingsCache

  @apps ~w(logger telemetry crypto ssl phoenix_pubsub postgrex ecto_sql ash)a

  def boot(test_node, env) do
    true = Node.connect(test_node)
    Enum.each(@apps, &({:ok, _} = Application.ensure_all_started(&1)))
    Application.put_all_env(alternera_proxy: env)

    # The test's pool is the sandbox; a peer reads what the test committed.
    Application.put_env(
      :alternera_proxy,
      Repo,
      env
      |> Keyword.fetch!(Repo)
      |> Keyword.merge(pool: DBConnection.ConnectionPool, pool_size: 2)
    )

    # Owned by this spawned process: the caller is an `:erpc` process, which
    # ends with the call and would take the tables and the links with it.
    caller = self()

    spawn(fn ->
      SettingsCache.init_cache()
      Cache.start()

      {:ok, _supervisor} =
        Supervisor.start_link(
          [{Phoenix.PubSub, name: AlterneraProxy.PubSub}, Repo, SettingsCache, Engine],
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

  @doc "Whether this node still keeps a list for `tenant_id`."
  def served?(tenant_id), do: :ets.member(:pipelines_cache, {tenant_id, :pipelines_served})
end

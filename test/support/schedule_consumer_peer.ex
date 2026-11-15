defmodule AlterneraProxy.Pipelines.ScheduleConsumerPeer do
  @moduledoc """
  Boots what a consume schedule's runner needs on a `:peer` node: the
  PubSub, a real `Repo` on the test database, `SettingsCache`, the
  pipelines cache and `Pipelines.Engine` (a run finds its pipeline through
  `CallTargets`), the task supervisor the runner's tasks run under, and the
  schedules' registry and runner supervisor. Lives here rather than in the
  test because test modules are compiled in memory and a peer could not
  load one.

  It is also the forward call of the runs on the peer
  (`config :alternera_proxy, :forward_call`): each run tells the process
  the test registered globally as `#{inspect(__MODULE__)}` which message
  it ran and on which node, and answers 200.
  """

  @behaviour AlterneraProxy.Proxy.ForwardCall

  alias AlterneraProxy.Pipelines.Cache
  alias AlterneraProxy.Pipelines.Engine
  alias AlterneraProxy.Pipelines.Schedules.Runner
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SettingsCache

  @apps ~w(logger telemetry crypto ssl phoenix_pubsub postgrex ecto_sql ash)a

  # How long a run takes: long enough that the two nodes' slots overlap.
  @run_ms 20

  def boot(test_node, env) do
    true = Node.connect(test_node)
    Enum.each(@apps, &({:ok, _} = Application.ensure_all_started(&1)))
    Application.put_all_env(alternera_proxy: env)
    Application.put_env(:alternera_proxy, :forward_call, __MODULE__)

    # The test's pool is the sandbox; a peer reads what the test committed.
    Application.put_env(
      :alternera_proxy,
      Repo,
      env
      |> Keyword.fetch!(Repo)
      |> Keyword.merge(pool: DBConnection.ConnectionPool, pool_size: 4)
    )

    # Owned by this spawned process: the caller is an `:erpc` process, which
    # ends with the call and would take the tables and the links with it.
    caller = self()

    spawn(fn ->
      SettingsCache.init_cache()
      Cache.start()

      {:ok, _supervisor} =
        Supervisor.start_link(
          [
            {Phoenix.PubSub, name: AlterneraProxy.PubSub},
            Repo,
            SettingsCache,
            Engine,
            {Task.Supervisor, name: AlterneraProxy.TaskSupervisor},
            {Registry, keys: :unique, name: Runner.registry()},
            {DynamicSupervisor,
             name: AlterneraProxy.Pipelines.Schedules.RunnerSupervisor, strategy: :one_for_one}
          ],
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

  @doc "Starts a runner of `schedule` with `loops` slots on this node; its pid."
  def start_runner(schedule, loops) do
    {:ok, pid} =
      DynamicSupervisor.start_child(
        AlterneraProxy.Pipelines.Schedules.RunnerSupervisor,
        {Runner, {schedule, loops}}
      )

    pid
  end

  @impl true
  def request(call, _opts) do
    Process.sleep(@run_ms)
    id = call.url |> String.split("/") |> List.last()

    case :global.whereis_name(__MODULE__) do
      pid when is_pid(pid) -> send(pid, {:ran, id, node()})
      :undefined -> :ok
    end

    {:ok, %{status: 200, headers: [], body: "ok", exchange_id: Uniq.UUID.uuid7()}}
  end
end

defmodule AlterneraProxy.Pipelines.Triggers do
  @moduledoc """
  Pipeline triggers (`Pipelines.Trigger`): a pipeline that runs on its
  own, on a schedule (a cron expression, an interval, or continuously) or
  once for each message a source delivers (`docs/PIPELINE_SCHEDULES_DESIGN.md`).

  Every node runs `Triggers.Supervisor` (started with the pipelines'
  service children, `Pipelines.ProxyHook`). Its `Triggers.Coordinator`
  reads the enabled triggers and starts a `Triggers.Runner` for each one
  this node should run; a runner starts the runs (`Triggers.Run`) and
  writes the trigger's state (`Triggers.State`).

  A write to a trigger calls `changed/1`, which tells every node's
  coordinator over PubSub; it reads the triggers again and starts, stops
  or restarts runners to match.

  Nothing runs without the `pipeline_triggers` licence, or where
  `config :alternera_proxy, :pipeline_triggers_enabled` is false (the
  test suite).
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Trigger
  alias AlterneraProxy.Pipelines.Triggers.Run
  alias AlterneraProxy.Pipelines.Triggers.Runner
  alias AlterneraProxy.Pipelines.Triggers.State
  alias AlterneraProxy.Pipelines.TriggerState

  @topic "pipeline_triggers"

  @doc "The PubSub topic a change to any tenant's triggers is announced on."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc """
  The PubSub topic a change to `tenant_id`'s triggers is announced on, for
  the pages that show them (the flow's Triggers sheet): a page hears its
  own tenant only, where the coordinators hear `topic/0`.
  """
  @spec tenant_topic(String.t()) :: String.t()
  def tenant_topic(tenant_id), do: "#{@topic}:#{tenant_id}"

  @doc "Tells every node, and the pages of the tenant, that `tenant_id`'s triggers changed."
  @spec changed(String.t() | nil) :: :ok
  def changed(tenant_id) do
    message = {:triggers_changed, tenant_id}
    Phoenix.PubSub.broadcast(AlterneraProxy.PubSub, @topic, message)

    if tenant_id,
      do: Phoenix.PubSub.broadcast(AlterneraProxy.PubSub, tenant_topic(tenant_id), message),
      else: :ok
  end

  @doc """
  The states (`Pipelines.TriggerState`) of `tenant_id`'s triggers, by
  trigger id. `opts`: `:actor`, or `authorize?: false`; `:trigger_ids`
  to read those only. `{:error, error}` is the caller's to log.
  """
  @spec states(String.t(), keyword()) :: {:ok, %{String.t() => struct()}} | {:error, term()}
  def states(tenant_id, opts \\ []) do
    {ids, opts} = Keyword.pop(opts, :trigger_ids)

    TriggerState
    |> Ash.Query.for_read(:for_tenant, %{tenant_id: tenant_id})
    |> then(fn query ->
      if ids, do: Ash.Query.filter(query, trigger_id in ^ids), else: query
    end)
    |> Ash.read(Keyword.put(opts, :tenant, tenant_id))
    |> case do
      {:ok, states} -> {:ok, Map.new(states, &{&1.trigger_id, &1})}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  The URL a triggered run's exchange is recorded under starts with this
  (`http://triggers.alternera/<trigger name>`), which tells its
  pipeline executions apart from traffic's.
  """
  @spec run_url_prefix() :: String.t()
  def run_url_prefix, do: "http://#{Run.host()}/"

  @doc """
  Every prefix a triggered run's exchange has been recorded under: today's
  (`run_url_prefix/0`) and `http://schedules.alternera/`, where runs were
  recorded while triggers were called schedules, so those runs still count
  as triggered and not as traffic.
  """
  @spec run_url_prefixes() :: [String.t()]
  def run_url_prefixes, do: [run_url_prefix(), "http://schedules.alternera/"]

  @doc "Whether triggers run on this installation: licensed and switched on."
  @spec running?() :: boolean()
  def running? do
    Application.get_env(:alternera_proxy, :pipeline_triggers_enabled, true) and
      Licensing.feature_enabled?(:pipeline_triggers)
  end

  @doc """
  Starts one run of the trigger `trigger_id` now. An enabled trigger's run
  starts on the node that runs it: this one's runner if it has one, else
  the request goes to every node's coordinator (`Triggers.Coordinator`),
  and the node holding the trigger starts it (a spread consumer, one on
  each node running its loops). A trigger that is off has no runner: its
  one run starts on this node, one at a time (a second Run now while it
  runs is refused), and is written to the trigger's state as a runner's
  would be, so a trigger can be tried before it is switched on. Returns
  `:ok` once it is asked, or `{:error, message}` when triggers do not run
  here (unlicensed or switched off) or the off trigger's run is still
  going.
  """
  @spec run_now(Trigger.t()) :: :ok | {:error, String.t()}
  def run_now(%Trigger{mode: :source}),
    do: {:error, "a source trigger runs when a message arrives; it has no run to start"}

  def run_now(%Trigger{enabled: false} = trigger) do
    if running?() do
      start_once(trigger)
    else
      {:error, "triggers do not run on this installation: the feature is not licensed"}
    end
  end

  def run_now(%Trigger{id: trigger_id}), do: run_enabled(trigger_id)

  defp run_enabled(trigger_id) do
    cond do
      not running?() ->
        {:error, "triggers do not run on this installation: the feature is not licensed"}

      pid = Runner.whereis(trigger_id) ->
        GenServer.cast(pid, :run_now)

      true ->
        Phoenix.PubSub.broadcast(AlterneraProxy.PubSub, @topic, {:run_now, trigger_id})
    end
  end

  # Starts the run of a trigger that is off, unless one started here is
  # still going: the task takes `{:run_once, id}` in the triggers'
  # registry for as long as it runs, so clicks or an agent's calls do not
  # pile up runs no `max_parallel` bounds. The caller waits only for the
  # task to say whether it took the key.
  defp start_once(trigger) do
    caller = self()
    ref = make_ref()

    {:ok, _pid} =
      Task.Supervisor.start_child(AlterneraProxy.TaskSupervisor, fn ->
        case Registry.register(Runner.registry(), {:run_once, trigger.id}, nil) do
          {:ok, _owner} ->
            send(caller, {ref, :started})
            run_once(trigger)

          {:error, {:already_registered, _pid}} ->
            send(caller, {ref, :running})
        end
      end)

    receive do
      {^ref, :started} ->
        :ok

      {^ref, :running} ->
        Logger.warning("[Triggers] Run now of off trigger #{trigger.id} refused: a run is going")
        {:error, "its last Run now is still going; try again when it ends"}
    after
      5_000 ->
        Logger.error("[Triggers] Run now of off trigger #{trigger.id} did not start in 5 s")
        {:error, "the run did not start in 5 seconds"}
    end
  end

  # The one run of a trigger that is off (`run_now/1`): its result is
  # written as a runner's are, keeping the runs-in-row counts the state
  # holds, since one try does not start or end a stretch of failures.
  # Counted as the runner counts (`Runner`'s `count_failures/2`): a failed
  # run adds one to the failures in a row, any other ends the stretch and
  # resolves its "Trigger failing" notice. A run of a trigger that is off
  # raises no notice of its own: it is a try, and nothing runs after it.
  defp run_once(trigger) do
    result = Run.run(trigger)
    {failures, messages} = State.in_row(trigger.id)

    failures =
      case result.outcome do
        :failed ->
          failures + 1

        _done_or_empty ->
          if failures >= trigger.notify_after_failures, do: Runner.resolve_notice(trigger)
          0
      end

    pending = State.empty() |> State.add_started() |> State.add_run(result)
    State.flush(trigger.id, trigger.tenant_id, pending, failures, messages)
  end
end

defmodule Alternera.Pipelines.Triggers do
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

  Nothing runs where `config :alternera, :pipeline_triggers_enabled`
  is false (the test suite).
  """

  require Ash.Query
  require Logger

  alias Alternera.Licensing
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers.Run
  alias Alternera.Pipelines.Triggers.Runner
  alias Alternera.Pipelines.Triggers.State
  alias Alternera.Pipelines.Triggers.Unit
  alias Alternera.Pipelines.TriggerState
  alias Alternera.Repo
  alias Alternera.Testing.Environment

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
    Phoenix.PubSub.broadcast(Alternera.PubSub, @topic, message)

    if tenant_id,
      do: Phoenix.PubSub.broadcast(Alternera.PubSub, tenant_topic(tenant_id), message),
      else: :ok
  end

  @doc """
  The states (`Pipelines.TriggerState`) of `tenant_id`'s triggers in one
  environment (`Triggers.Unit`), by trigger id. `opts`: `:actor`, or
  `authorize?: false`; `:trigger_ids` to read those only;
  `:environment_id`, the environment (nil, the default, for Live).
  `{:error, error}` is the caller's to log.
  """
  @spec states(String.t(), keyword()) :: {:ok, %{String.t() => struct()}} | {:error, term()}
  def states(tenant_id, opts \\ []) do
    {ids, opts} = Keyword.pop(opts, :trigger_ids)
    {environment_id, opts} = Keyword.pop(opts, :environment_id)
    environment_id = environment_id || Unit.live_uuid()

    TriggerState
    |> Ash.Query.for_read(:for_tenant, %{tenant_id: tenant_id})
    |> Ash.Query.filter(environment_id == ^environment_id)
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

  @doc """
  Takes deleted environment `environment_id` out of `tenant_id`'s
  triggers and drops their states there (`Triggers.Unit`), then tells
  every node (`changed/1`), whose runners in it stop, and resolves the
  failing notices those triggers raised there. A trigger that ran only
  there runs nowhere until it is given another place. `:ok`, or
  `{:error, error}` (logged).
  """
  @spec forget_environment(String.t(), String.t()) :: :ok | {:error, term()}
  def forget_environment(tenant_id, environment_id) do
    params = [Ecto.UUID.dump!(environment_id), Ecto.UUID.dump!(tenant_id)]

    Repo.transaction(fn ->
      %{rows: rows} =
        Repo.query!(
          "UPDATE pipeline_triggers SET environment_ids = array_remove(environment_ids, $1), " <>
            "updated_at = now() WHERE tenant_id = $2 AND $1 = ANY(environment_ids) " <>
            "RETURNING id::text",
          params
        )

      Repo.query!(
        "DELETE FROM pipeline_trigger_states WHERE environment_id = $1 AND tenant_id = $2",
        params
      )

      Enum.map(rows, fn [id] -> id end)
    end)
    |> case do
      {:ok, trigger_ids} ->
        # Logged by `SystemNotifications` when one fails.
        for id <- trigger_ids do
          SystemNotifications.resolve(Unit.notice_reference({id, environment_id}),
            tenant_id: tenant_id
          )
        end

        changed(tenant_id)

      {:error, error} ->
        Logger.error(
          "[Triggers] Could not take environment #{environment_id} out of tenant " <>
            "#{tenant_id}'s triggers: #{inspect(error)}"
        )

        {:error, error}
    end
  rescue
    error ->
      Logger.error(
        "[Triggers] Could not take environment #{environment_id} out of tenant " <>
          "#{tenant_id}'s triggers: #{inspect(error)}"
      )

      {:error, error}
  end

  @doc "Whether triggers run on this installation: `config :alternera, :pipeline_triggers_enabled`."
  @spec running?() :: boolean()
  def running?, do: Application.get_env(:alternera, :pipeline_triggers_enabled, true)

  @doc """
  Starts one run of `trigger` now, in `environment_id` (nil for Live,
  `Triggers.Unit`). Where the trigger runs (enabled, and in that
  environment), the run starts on the node that runs it there: this one's
  runner if it has one, else the request goes to every node's coordinator
  (`Triggers.Coordinator`), and the node holding the unit starts it (a
  spread consumer, one on each node running its loops). Anywhere else (a
  trigger that is off, or an environment it does not run in) there is no
  runner: its one run starts on this node, one at a time (a second Run
  now while it runs is refused), and is written to the unit's state as a
  runner's would be, so a trigger can be tried before it is switched on.
  Returns `:ok` once it is asked, or `{:error, message}` when triggers do
  not run here (switched off), when the environment is not
  one the licence allows, or the last such run is still going.
  """
  @spec run_now(Trigger.t(), String.t() | nil) :: :ok | {:error, String.t()}
  def run_now(trigger, environment_id \\ nil)

  def run_now(%Trigger{mode: :source}, _environment_id),
    do: {:error, "a source trigger runs when a message arrives; it has no run to start"}

  def run_now(%Trigger{} = trigger, environment_id) do
    trigger = Unit.put(trigger, environment_id)

    cond do
      not running?() ->
        {:error, "triggers do not run on this installation: they are switched off"}

      Alternera.TenantFeatures.off?(trigger.tenant_id, :pipelines) ->
        {:error, "Pipelines is turned off for this tenant"}

      environment_id && not Licensing.feature_enabled?(:environments) ->
        {:error, "running in a named environment needs the environments licence"}

      environment_id && not tenant_environment?(trigger.tenant_id, environment_id) ->
        {:error, "#{environment_id} is not an environment of the tenant"}

      trigger.enabled and environment_id in Unit.environments(trigger) ->
        run_enabled(Unit.of(trigger))

      true ->
        start_once(trigger)
    end
  end

  # Whether `environment_id` is one of `tenant_id`'s environments: an
  # environment's settings are read by its id alone, so a run in another
  # tenant's would take them on. A failed read is logged and refuses.
  defp tenant_environment?(tenant_id, environment_id) do
    Environment
    |> Ash.Query.filter(id == ^environment_id)
    |> Ash.Query.select([:id])
    |> Ash.read_one(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, found} ->
        found != nil

      {:error, error} ->
        Logger.error(
          "[Triggers] Could not read environment #{environment_id} of tenant #{tenant_id}: " <>
            inspect(error)
        )

        false
    end
  end

  defp run_enabled(unit) do
    case Runner.whereis(unit) do
      nil -> Phoenix.PubSub.broadcast(Alternera.PubSub, @topic, {:run_now, unit})
      pid -> GenServer.cast(pid, :run_now)
    end
  end

  # Starts the run of a trigger where it has no runner, unless one started here is
  # still going: the task takes `{:run_once, id}` in the triggers'
  # registry for as long as it runs, so clicks or an agent's calls do not
  # pile up runs no `max_parallel` bounds. The caller waits only for the
  # task to say whether it took the key.
  defp start_once(trigger) do
    caller = self()
    ref = make_ref()

    {:ok, _pid} =
      Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
        case Registry.register(Runner.registry(), {:run_once, Unit.of(trigger)}, nil) do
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

  # The one run of a trigger where it has no runner (`run_now/2`): its result is
  # written as a runner's are, keeping the runs-in-row counts the state
  # holds, since one try does not start or end a stretch of failures.
  # Counted as the runner counts (`Runner`'s `count_failures/2`): a failed
  # run adds one to the failures in a row, any other ends the stretch and
  # resolves its "Trigger failing" notice. A run of a trigger that is off
  # raises no notice of its own: it is a try, and nothing runs after it.
  defp run_once(trigger) do
    result = Run.run(trigger)
    unit = Unit.of(trigger)
    {failures, messages} = State.in_row(unit)

    failures =
      case result.outcome do
        :failed ->
          failures + 1

        _done_or_empty ->
          if failures >= trigger.notify_after_failures, do: Runner.resolve_notice(trigger)
          0
      end

    pending = State.empty() |> State.add_started() |> State.add_run(result)
    State.flush(unit, trigger.tenant_id, pending, failures, messages)
  end
end

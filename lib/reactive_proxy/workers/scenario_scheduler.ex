defmodule ReactiveProxy.Workers.ScenarioScheduler do
  @moduledoc """
  Oban worker that runs every minute to check for scheduled scenarios.

  For each scenario with schedule_enabled=true and a matching cron_schedule,
  it enqueues an execution job.

  This worker respects the :scenarios_enabled feature flag. When disabled,
  no scenarios will be scheduled or executed.
  """

  use Oban.Worker,
    queue: :scenarios,
    max_attempts: 1,
    unique: [period: 50, states: [:available, :scheduled, :executing]]

  require Logger

  alias Crontab.CronExpression.Parser
  alias Crontab.DateChecker
  alias ReactiveProxy.Features
  alias ReactiveProxy.Testing.{Scenario, ScenarioExecutor}

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    # Skip on Free tier
    if ReactiveProxy.Licensing.feature_enabled?(:scheduled_scenarios) do
      do_perform(args)
    else
      :ok
    end
  end

  defp do_perform(args) do
    # Skip execution if scenarios feature is disabled
    if Features.scenarios_enabled?() do
      case args do
        %{"action" => "execute", "scenario_id" => scenario_id, "tenant_id" => tenant_id} ->
          execute_scenario(scenario_id, tenant_id)

        _ ->
          schedule_due_scenarios()
      end
    else
      Logger.debug("[ScenarioScheduler] Scenarios feature is disabled, skipping")
      :ok
    end
  end

  @doc """
  Called every minute by Oban cron to find and schedule due scenarios.
  """
  def schedule_due_scenarios do
    Logger.debug("[ScenarioScheduler] Checking for due scenarios")

    now = DateTime.utc_now()
    scenarios = list_scheduled_scenarios()
    due_scenarios = Enum.filter(scenarios, &scenario_due?(&1, now))

    Logger.debug(
      "[ScenarioScheduler] Found #{length(due_scenarios)} due scenarios out of #{length(scenarios)} scheduled"
    )

    Enum.each(due_scenarios, &enqueue_scenario_execution/1)
    :ok
  end

  defp list_scheduled_scenarios do
    # Single query across all tenants - bypasses Ash tenant scoping for efficiency
    import Ecto.Query

    query =
      from(s in "scenarios",
        where: s.enabled == true,
        where: s.schedule_enabled == true,
        where: not is_nil(s.cron_schedule),
        select: %{
          id: s.id,
          tenant_id: s.tenant_id,
          cron_schedule: s.cron_schedule
        }
      )

    ReactiveProxy.Repo.all(query)
  end

  defp scenario_due?(scenario, now) do
    case Parser.parse(scenario.cron_schedule) do
      {:ok, cron_expr} ->
        DateChecker.matches_date?(cron_expr, now)

      {:error, reason} ->
        Logger.warning(
          "[ScenarioScheduler] Invalid cron expression for scenario #{scenario.id}: #{inspect(reason)}"
        )

        false
    end
  end

  defp enqueue_scenario_execution(scenario) do
    job_args = %{
      "action" => "execute",
      "scenario_id" => scenario.id,
      "tenant_id" => scenario.tenant_id
    }

    case Oban.insert(new(job_args, unique: [period: 60, keys: [:scenario_id]])) do
      {:ok, job} ->
        Logger.debug(
          "[ScenarioScheduler] Enqueued execution job #{job.id} for scenario #{scenario.id}"
        )

      {:error, %Ecto.Changeset{errors: [unique: _]}} ->
        Logger.debug("[ScenarioScheduler] Scenario #{scenario.id} already scheduled, skipping")

      {:error, error} ->
        Logger.error(
          "[ScenarioScheduler] Failed to enqueue scenario #{scenario.id}: #{inspect(error)}"
        )
    end
  end

  defp execute_scenario(scenario_id, tenant_id) do
    Logger.info("[ScenarioScheduler] Executing scheduled scenario #{scenario_id}")

    case Ash.get(Scenario, scenario_id, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, scenario} ->
        case ScenarioExecutor.execute(scenario, tenant_id, triggered_by: :scheduled) do
          {:ok, execution} ->
            Logger.info(
              "[ScenarioScheduler] Scenario #{scenario_id} completed: #{execution.execution_result}"
            )

            {:ok, execution}

          {:error, error} ->
            Logger.error("[ScenarioScheduler] Scenario #{scenario_id} failed: #{inspect(error)}")
            {:error, error}
        end

      {:error, %Ash.Error.Query.NotFound{}} ->
        Logger.warning(
          "[ScenarioScheduler] Scenario #{scenario_id} not found, may have been deleted"
        )

        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "[ScenarioScheduler] Failed to load scenario #{scenario_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end
end

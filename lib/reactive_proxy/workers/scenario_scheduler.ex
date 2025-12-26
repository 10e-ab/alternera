defmodule ReactiveProxy.Workers.ScenarioScheduler do
  @moduledoc """
  Oban worker that runs every minute to check for scheduled scenarios.

  For each scenario with schedule_enabled=true and a matching cron_schedule,
  it enqueues an execution job.
  """

  use Oban.Worker,
    queue: :scenarios,
    max_attempts: 1,
    unique: [period: 50, states: [:available, :scheduled, :executing]]

  require Logger

  alias Crontab.CronExpression.Parser
  alias Crontab.DateChecker
  alias ReactiveProxy.Testing.{Scenario, ScenarioExecutor}

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case args do
      %{"action" => "execute", "scenario_id" => scenario_id, "tenant_id" => tenant_id} ->
        execute_scenario(scenario_id, tenant_id)

      _ ->
        schedule_due_scenarios()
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
    import Ash.Query

    # Get all tenants first
    tenants = ReactiveProxy.Accounts.Tenant |> Ash.read!(authorize?: false)

    # Query scheduled scenarios for each tenant
    Enum.flat_map(tenants, fn tenant ->
      query =
        Scenario
        |> filter(enabled == true and schedule_enabled == true and not is_nil(cron_schedule))

      case Ash.read(query, authorize?: false, tenant: tenant.id) do
        {:ok, tenant_scenarios} -> tenant_scenarios
        {:error, _} -> []
      end
    end)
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

    case Ash.get(Scenario, scenario_id, authorize?: false) do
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

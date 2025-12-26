defmodule ReactiveProxy.Workers.ProbeScheduler do
  @moduledoc """
  Oban worker that runs every minute to check for scheduled probe tests.

  For each test with schedule_enabled=true and a matching cron_schedule,
  it enqueues an execution job.
  """

  use Oban.Worker,
    queue: :probes,
    max_attempts: 1,
    unique: [period: 50, states: [:available, :scheduled, :executing]]

  require Logger

  alias Crontab.CronExpression.Parser
  alias Crontab.DateChecker
  alias ReactiveProxy.Testing.ProbeExecutor
  alias ReactiveProxy.Testing.Test

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case args do
      %{"action" => "execute", "test_id" => test_id, "tenant_id" => tenant_id} ->
        execute_test(test_id, tenant_id)

      _ ->
        schedule_due_tests()
    end
  end

  @doc """
  Called every minute by Oban cron to find and schedule due tests.
  """
  def schedule_due_tests do
    Logger.debug("[ProbeScheduler] Checking for due probe tests")

    now = DateTime.utc_now()
    tests = list_scheduled_tests()
    due_tests = Enum.filter(tests, &test_due?(&1, now))

    Logger.debug(
      "[ProbeScheduler] Found #{length(due_tests)} due tests out of #{length(tests)} scheduled"
    )

    Enum.each(due_tests, &enqueue_test_execution/1)
    :ok
  end

  defp list_scheduled_tests do
    import Ash.Query

    # Get all tenants first
    tenants = ReactiveProxy.Accounts.Tenant |> Ash.read!(authorize?: false)

    # Query scheduled tests for each tenant
    Enum.flat_map(tenants, fn tenant ->
      query =
        Test
        |> filter(type == :probe and schedule_enabled == true and not is_nil(cron_schedule))

      case Ash.read(query, authorize?: false, tenant: tenant.id) do
        {:ok, tenant_tests} -> tenant_tests
        {:error, _} -> []
      end
    end)
  end

  defp test_due?(test, now) do
    case Parser.parse(test.cron_schedule) do
      {:ok, cron_expr} ->
        DateChecker.matches_date?(cron_expr, now)

      {:error, reason} ->
        Logger.warning(
          "[ProbeScheduler] Invalid cron expression for test #{test.id}: #{inspect(reason)}"
        )

        false
    end
  end

  defp enqueue_test_execution(test) do
    job_args = %{
      "action" => "execute",
      "test_id" => test.id,
      "tenant_id" => test.tenant_id
    }

    case Oban.insert(new(job_args, unique: [period: 60, keys: [:test_id]])) do
      {:ok, job} ->
        Logger.debug("[ProbeScheduler] Enqueued execution job #{job.id} for test #{test.id}")

      {:error, %Ecto.Changeset{errors: [unique: _]}} ->
        Logger.debug("[ProbeScheduler] Test #{test.id} already scheduled, skipping")

      {:error, error} ->
        Logger.error("[ProbeScheduler] Failed to enqueue test #{test.id}: #{inspect(error)}")
    end
  end

  defp execute_test(test_id, tenant_id) do
    Logger.info("[ProbeScheduler] Executing scheduled test #{test_id}")

    case Ash.get(Test, test_id, authorize?: false) do
      {:ok, nil} ->
        Logger.warning("[ProbeScheduler] Test #{test_id} not found")
        {:error, :not_found}

      {:ok, test} ->
        case ProbeExecutor.execute(test, tenant_id, triggered_by: :scheduled) do
          {:ok, execution} ->
            Logger.info(
              "[ProbeScheduler] Test #{test_id} executed: #{execution.execution_result}"
            )

            :ok

          {:error, error} ->
            Logger.error("[ProbeScheduler] Test #{test_id} failed: #{inspect(error)}")
            {:error, error}
        end

      {:error, error} ->
        Logger.error("[ProbeScheduler] Failed to load test #{test_id}: #{inspect(error)}")
        {:error, error}
    end
  end
end

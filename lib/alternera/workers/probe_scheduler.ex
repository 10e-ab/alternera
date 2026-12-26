defmodule Alternera.Workers.ProbeScheduler do
  @moduledoc """
  Oban worker that runs every minute to check for scheduled probe tests.

  For each test with schedule_enabled=true and a matching cron_schedule,
  it enqueues an execution job.

  This worker respects the :probes_enabled feature flag. When disabled,
  no probe tests will be scheduled or executed.
  """

  use Oban.Worker,
    queue: :probes,
    max_attempts: 1,
    unique: [period: 50, states: :incomplete]

  require Logger

  alias Alternera.Features
  alias Alternera.TenantFeatures
  alias Alternera.Testing.ProbeExecutor
  alias Alternera.Testing.Test
  alias Crontab.CronExpression.Parser
  alias Crontab.DateChecker

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    # Skip execution if probes feature is disabled
    if Features.probes_enabled?() do
      case args do
        %{"action" => "execute", "test_id" => test_id, "tenant_id" => tenant_id} ->
          # Turned off between the tick and the job (`TenantFeatures`).
          if TenantFeatures.off?(tenant_id, :tests),
            do: :ok,
            else: execute_test(test_id, tenant_id)

        _ ->
          schedule_due_tests()
      end
    else
      Logger.debug("[ProbeScheduler] Probes feature is disabled, skipping")
      :ok
    end
  end

  @doc """
  Called every minute by Oban cron to find and schedule due tests.
  """
  def schedule_due_tests do
    Logger.debug("[ProbeScheduler] Checking for due probe tests")

    now = DateTime.utc_now()
    tests = Enum.reject(list_scheduled_tests(), &TenantFeatures.off?(&1.tenant_id, :tests))
    due_tests = Enum.filter(tests, &test_due?(&1, now))

    Logger.debug(
      "[ProbeScheduler] Found #{length(due_tests)} due tests out of #{length(tests)} scheduled"
    )

    Enum.each(due_tests, &enqueue_test_execution/1)
    :ok
  end

  defp list_scheduled_tests do
    # Single query across all tenants - bypasses Ash tenant scoping for efficiency
    import Ecto.Query

    query =
      from(t in "tests",
        where: t.type == "probe",
        where: t.schedule_enabled == true,
        where: not is_nil(t.cron_schedule),
        # A table without a schema gives raw 16-byte ids, which a job's JSON
        # arguments cannot hold.
        select: %{
          id: type(t.id, Ecto.UUID),
          tenant_id: type(t.tenant_id, Ecto.UUID),
          cron_schedule: t.cron_schedule
        }
      )

    Alternera.Repo.all(query)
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

    case Ash.get(Test, test_id, actor: Alternera.SystemActor.new()) do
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

defmodule ReactiveProxy.Workers.RequestTestScheduler do
  @moduledoc """
  Oban worker that runs every minute to check for scheduled request tests.

  For each test with schedule_enabled=true and a matching cron_schedule,
  it enqueues an execution job.
  """

  use Oban.Worker,
    queue: :request_tests,
    max_attempts: 1,
    unique: [period: 50, states: [:available, :scheduled, :executing]]

  require Logger

  alias ReactiveProxy.Testing.RequestExecutor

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
    Logger.debug("[RequestTestScheduler] Checking for due request tests")

    now = DateTime.utc_now()

    # Find all enabled scheduled request tests
    case list_scheduled_tests() do
      {:ok, tests} ->
        due_tests = Enum.filter(tests, &test_is_due?(&1, now))

        Logger.debug(
          "[RequestTestScheduler] Found #{length(due_tests)} due tests out of #{length(tests)} scheduled"
        )

        Enum.each(due_tests, &enqueue_test_execution/1)
        :ok

      {:error, error} ->
        Logger.error("[RequestTestScheduler] Failed to list scheduled tests: #{inspect(error)}")
        {:error, error}
    end
  end

  defp list_scheduled_tests do
    import Ash.Query

    query =
      ReactiveProxy.Testing.Test
      |> filter(type == :request and schedule_enabled == true and not is_nil(cron_schedule))

    Ash.read(query, authorize?: false)
  end

  defp test_is_due?(test, now) do
    case Crontab.CronExpression.Parser.parse(test.cron_schedule) do
      {:ok, cron_expr} ->
        Crontab.DateChecker.matches_date?(cron_expr, now)

      {:error, reason} ->
        Logger.warning(
          "[RequestTestScheduler] Invalid cron expression for test #{test.id}: #{inspect(reason)}"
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
        Logger.debug(
          "[RequestTestScheduler] Enqueued execution job #{job.id} for test #{test.id}"
        )

      {:error, %Ecto.Changeset{errors: [unique: _]}} ->
        Logger.debug("[RequestTestScheduler] Test #{test.id} already scheduled, skipping")

      {:error, error} ->
        Logger.error(
          "[RequestTestScheduler] Failed to enqueue test #{test.id}: #{inspect(error)}"
        )
    end
  end

  defp execute_test(test_id, tenant_id) do
    Logger.info("[RequestTestScheduler] Executing scheduled test #{test_id}")

    case Ash.get(ReactiveProxy.Testing.Test, test_id, authorize?: false) do
      {:ok, nil} ->
        Logger.warning("[RequestTestScheduler] Test #{test_id} not found")
        {:error, :not_found}

      {:ok, test} ->
        case RequestExecutor.execute(test, tenant_id, triggered_by: :scheduled) do
          {:ok, execution} ->
            Logger.info(
              "[RequestTestScheduler] Test #{test_id} executed: #{execution.execution_result}"
            )

            :ok

          {:error, error} ->
            Logger.error("[RequestTestScheduler] Test #{test_id} failed: #{inspect(error)}")
            {:error, error}
        end

      {:error, error} ->
        Logger.error("[RequestTestScheduler] Failed to load test #{test_id}: #{inspect(error)}")
        {:error, error}
    end
  end
end

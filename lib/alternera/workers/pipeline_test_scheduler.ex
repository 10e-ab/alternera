defmodule Alternera.Workers.PipelineTestScheduler do
  @moduledoc """
  Runs scheduled pipeline tests (spec 067 S8, FR-034), every minute by
  Oban cron, as `Workers.ProbeScheduler` does for probes.

  A tick reads every tenant's enabled `Testing.PipelineTestSchedule`s and
  enqueues an `execute` job for each one whose cron matches the minute
  (unique per schedule for 50 s). The job runs the schedule's scope with
  `PipelineTests.run_scope/3` and `trigger: :schedule`, stores the run, and
  marks the schedule's `last_run_at`. A tenant that turned Tests or
  Pipelines off (`Alternera.TenantFeatures`) has none run.
  """

  use Oban.Worker,
    queue: :pipeline_tests,
    max_attempts: 1,
    unique: [period: 50, states: :incomplete]

  require Logger
  require Ash.Query

  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.PipelineTestSchedule
  alias Crontab.CronExpression.Parser
  alias Crontab.DateChecker

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case args do
      %{"action" => "execute", "schedule_id" => id, "tenant_id" => tenant_id} ->
        execute(id, tenant_id)

      _tick ->
        schedule_due(DateTime.utc_now())
    end
  end

  @doc "Enqueues the schedules due at `now` (a tick)."
  @spec schedule_due(DateTime.t()) :: :ok
  def schedule_due(now) do
    PipelineTestSchedule
    |> Ash.Query.filter(enabled == true)
    |> Ash.read(actor: SystemActor.new())
    |> case do
      {:ok, schedules} ->
        schedules
        |> Enum.reject(&off?(&1.tenant_id))
        |> Enum.filter(&due?(&1, now))
        |> Enum.each(&enqueue/1)

      {:error, error} ->
        Logger.error("[PipelineTestScheduler] Could not read the schedules: #{inspect(error)}")
    end

    :ok
  end

  # A scheduled run needs both the tests and the pipelines they test
  # (`Alternera.TenantFeatures`).
  defp off?(tenant_id),
    do: TenantFeatures.off?(tenant_id, :tests) or TenantFeatures.off?(tenant_id, :pipelines)

  defp due?(schedule, now) do
    case Parser.parse(schedule.cron_schedule) do
      {:ok, cron} ->
        DateChecker.matches_date?(cron, now)

      {:error, reason} ->
        Logger.warning(
          "[PipelineTestScheduler] Schedule #{schedule.id} has an invalid cron: #{inspect(reason)}"
        )

        false
    end
  end

  defp enqueue(schedule) do
    args = %{
      "action" => "execute",
      "schedule_id" => schedule.id,
      "tenant_id" => schedule.tenant_id
    }

    # Under the minute between ticks, so a `* * * * *` schedule whose tick
    # comes a little early is not taken for the last one's duplicate.
    case Oban.insert(new(args, unique: [period: 50, keys: [:schedule_id]])) do
      {:ok, _job} ->
        :ok

      {:error, error} ->
        Logger.error(
          "[PipelineTestScheduler] Could not enqueue schedule #{schedule.id}: #{inspect(error)}"
        )
    end
  end

  defp execute(id, tenant_id) do
    case Ash.get(PipelineTestSchedule, id, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, %{enabled: true} = schedule} ->
        # Turned off between the tick and the job.
        if off?(tenant_id), do: :ok, else: run(schedule, tenant_id)

      {:ok, _disabled} ->
        :ok

      {:error, error} ->
        Logger.warning(
          "[PipelineTestScheduler] Schedule #{id} could not be read: #{inspect(error)}"
        )

        :ok
    end
  end

  defp run(schedule, tenant_id) do
    scope = PipelineTestSchedule.scope(schedule)

    case PipelineTests.run_scope(scope, tenant_id, trigger: :schedule, schedule_id: schedule.id) do
      {:ok, run, _results} ->
        Logger.info("[PipelineTestScheduler] Schedule #{schedule.id} ran: #{inspect(run.counts)}")
        mark_run(schedule, tenant_id)

      {:error, error} ->
        Logger.error("[PipelineTestScheduler] Schedule #{schedule.id} failed: #{inspect(error)}")
        {:error, error}
    end
  end

  defp mark_run(schedule, tenant_id) do
    case PipelineTestSchedule.mark_run(schedule, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, _schedule} ->
        :ok

      {:error, error} ->
        Logger.error(
          "[PipelineTestScheduler] Could not mark schedule #{schedule.id} run: #{inspect(error)}"
        )

        :ok
    end
  end
end

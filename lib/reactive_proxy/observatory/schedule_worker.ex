defmodule ReactiveProxy.Observatory.ScheduleWorker do
  @moduledoc """
  Oban worker that runs every minute to fire due Observatory schedules (027).

  Modeled on `ReactiveProxy.Workers.ProbeScheduler`: a single dual-purpose
  worker — the minutely tick (no args) finds due `Observatory.Schedule` rows
  and enqueues itself with `%{"action" => "execute", ...}`; the execute job
  enqueues `PullWorker` with the schedule's test type, options, and target.

  Double-firing is prevented by minute-granularity cron matching plus Oban
  uniqueness on the execute job (`keys: [:schedule_id]`, 60s). Respects the
  :observatory_enabled feature flag.

  Runs on its own `:observatory_scheduler` queue, NOT `:observatory` — that
  queue has concurrency 1 and is occupied for minutes by an executing
  TestWorker, which would delay the tick past its minute and silently skip
  exact-minute schedules (`due?/2` evaluates against the tick's actual
  execution time). Tick and execute-dispatch are both lightweight; only
  PullWorker/TestWorker belong on the serialized run queue.
  """

  use Oban.Worker,
    queue: :observatory_scheduler,
    max_attempts: 1,
    unique: [period: 50, states: :incomplete]

  require Ash.Query
  require Logger

  alias Crontab.CronExpression.Parser
  alias Crontab.DateChecker
  alias ReactiveProxy.Features
  alias ReactiveProxy.Observatory.PullWorker
  alias ReactiveProxy.Observatory.Schedule

  # Every option any run type carries from a schedule into the job args.
  # ⚠️ `protocol` (singular, download runs) is NOT `protocols` (plural, load
  # runs): without it a scheduled download run would silently drop its
  # protocol and always take the first leg.
  @load_config_keys ~w(protocols payloads warmup scenarios multiplier test_files mode suite suites protocol)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    if Features.observatory_enabled?() do
      case args do
        %{"action" => "execute", "schedule_id" => schedule_id} ->
          execute_schedule(schedule_id)

        _ ->
          schedule_due_schedules()
      end
    else
      :ok
    end
  end

  @doc """
  True when `cron` fires at the minute of `now`. Invalid expressions log a
  warning and return false — a corrupt row must never take the tick down.
  """
  def due?(cron, now) do
    case Parser.parse(cron) do
      {:ok, expr} ->
        DateChecker.matches_date?(expr, now)

      {:error, reason} ->
        Logger.warning(
          "[Observatory.ScheduleWorker] invalid cron expression #{inspect(cron)}: #{inspect(reason)}"
        )

        false
    end
  end

  @doc """
  Called every minute by Oban cron. `now` is injectable for tests.
  """
  def schedule_due_schedules(now \\ DateTime.utc_now()) do
    case Schedule
         |> Ash.Query.filter(enabled == true)
         |> Ash.read(actor: ReactiveProxy.SystemActor.new()) do
      {:ok, schedules} ->
        due = Enum.filter(schedules, &due?(&1.cron_schedule, now))

        if due != [] do
          Logger.info(
            "[Observatory.ScheduleWorker] #{length(due)}/#{length(schedules)} schedule(s) due"
          )
        end

        Enum.each(due, &enqueue_execution/1)
        :ok

      {:error, error} ->
        Logger.error("[Observatory.ScheduleWorker] failed to list schedules: #{inspect(error)}")
        {:error, error}
    end
  end

  defp enqueue_execution(schedule) do
    job_args = %{"action" => "execute", "schedule_id" => schedule.id}

    case Oban.insert(new(job_args, unique: [period: 60, keys: [:schedule_id]])) do
      {:ok, _job} ->
        :ok

      {:error, %Ecto.Changeset{errors: [unique: _]}} ->
        Logger.debug(
          "[Observatory.ScheduleWorker] schedule #{schedule.id} already enqueued, skipping"
        )

      {:error, error} ->
        Logger.error(
          "[Observatory.ScheduleWorker] failed to enqueue schedule #{schedule.id}: #{inspect(error)}"
        )
    end
  end

  defp execute_schedule(schedule_id) do
    actor = ReactiveProxy.SystemActor.new()

    case Ash.get(Schedule, schedule_id, actor: actor, error?: false) do
      {:ok, nil} ->
        Logger.warning(
          "[Observatory.ScheduleWorker] schedule #{schedule_id} no longer exists, skipping"
        )

        :ok

      {:ok, %Schedule{enabled: false}} ->
        Logger.info("[Observatory.ScheduleWorker] schedule #{schedule_id} disabled, skipping")
        :ok

      {:ok, schedule} ->
        enqueue_pull_worker(schedule)

      {:error, error} ->
        Logger.error(
          "[Observatory.ScheduleWorker] failed to load schedule #{schedule_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp enqueue_pull_worker(schedule) do
    options =
      (schedule.options || %{})
      |> Map.take(@load_config_keys)

    args =
      Map.merge(options, %{
        "test_type" => to_string(schedule.test_type),
        "trigger" => "scheduled",
        "schedule_id" => schedule.id,
        "target_id" => schedule.target_id
      })

    # last_run_at/last_run_id are written ONCE, by PullWorker.record_schedule_run/2
    # when the run row exists — a second early write here would leave a window
    # where last_run_at is ahead of last_run_id (review finding on PR #70)
    #
    # Deliberately NOT pinned to this instance's queue (unlike the manual
    # trigger, which pins to the instance whose tab is watching): a scheduled
    # run has no watcher, so leaving it on the shared queue lets any live
    # instance take it instead of stranding it if this one goes down. Whichever
    # instance picks it up pins the rest of the chain to itself.
    case args |> PullWorker.new() |> Oban.insert() do
      {:ok, _job} ->
        :ok

      {:error, error} ->
        Logger.error(
          "[Observatory.ScheduleWorker] failed to enqueue PullWorker for schedule #{schedule.id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end
end

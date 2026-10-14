defmodule ReactiveProxy.Observatory.StuckRunCleanupWorker do
  @moduledoc """
  Periodic Oban worker that finds and fails test runs stuck in :pending or :running.

  Runs every 5 minutes via cron. Marks as failed:
  - Runs in :pending for more than 5 minutes, unless they are QUEUED
  - Runs in :running for more than 130 minutes

  ⚠️ The queued exemption is load-bearing. Only one Observatory run executes at
  a time, so a run triggered behind a long one legitimately sits `:pending` for
  as long as that run takes — its `TestWorker` job snoozes, re-checks, and
  stamps `config["queued"]`. Failing those after five minutes would kill
  exactly the runs the queue is working through.

  The exemption is deliberately narrow: it applies only while another run is
  actually executing. A run marked queued with nothing running is not waiting
  for anything — it is stuck, and gets failed like any other.

  Additionally cancels stale Oban jobs executing for more than 135 minutes
  (intentionally staggered beyond the running timeout to allow normal cleanup first).
  """

  use Oban.Worker,
    queue: :observatory,
    max_attempts: 1

  require Ash.Query
  require Logger

  alias ReactiveProxy.Observatory.LiveOutput
  alias ReactiveProxy.Observatory.TestRun

  @pending_timeout_minutes 5
  # The system suite takes about 80 minutes at 3,000 tests (2026-10); a run
  # that is still going at 130 is stuck, and TestWorker's 120-minute port
  # timeout has already killed its process by then.
  @running_timeout_minutes 130

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    result = cleanup_stuck_runs()
    cancel_stale_oban_jobs()
    result
  end

  defp cleanup_stuck_runs do
    actor = ReactiveProxy.SystemActor.new()
    now = DateTime.utc_now()

    pending_cutoff = DateTime.add(now, -@pending_timeout_minutes, :minute)
    running_cutoff = DateTime.add(now, -@running_timeout_minutes, :minute)

    case TestRun
         |> Ash.Query.filter(
           (status == :pending and inserted_at < ^pending_cutoff) or
             (status == :running and started_at < ^running_cutoff)
         )
         |> Ash.read(actor: actor) do
      {:ok, []} ->
        :ok

      {:ok, candidates} ->
        waiting_for_a_slot? = run_executing?(actor)
        stuck_runs = Enum.reject(candidates, &queued?(&1, waiting_for_a_slot?))

        Logger.warning(
          "Observatory StuckRunCleanupWorker: found #{length(stuck_runs)} stuck run(s)" <>
            queued_note(length(candidates) - length(stuck_runs))
        )

        Enum.each(stuck_runs, fn run ->
          reason =
            "Marked as failed by periodic cleanup (stuck in #{run.status} for too long)"

          # Only clean up live output for runs that were actually streaming
          if run.status == :running, do: LiveOutput.finish_run(run.id)

          case TestRun.fail_stuck(run.id, %{raw_output: reason}, actor: actor) do
            {:ok, _} ->
              Logger.info(
                "Observatory StuckRunCleanupWorker: marked run #{run.id} (#{run.type}/#{run.status}) as failed"
              )

              cancel_pending_jobs_for_run(run.id)
              TestRun.broadcast_run_completed(run.id)

            {:error, error} ->
              Logger.error(
                "Observatory StuckRunCleanupWorker: failed to mark run #{run.id} as failed: #{inspect(error)}"
              )
          end
        end)

        :ok

      {:error, error} ->
        Logger.error(
          "Observatory StuckRunCleanupWorker: failed to query stuck runs: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # Cancels the not-yet-executing jobs belonging to a run we just failed.
  #
  # Run execution is pinned to the instance that started it
  # (`Observatory.instance_queue/0`), so a job whose instance never comes back
  # stays `available` on a queue nobody polls — and would spring to life much
  # later if that instance ever did return, executing a run already marked
  # failed. Matching on the run id (rather than an age cutoff over the queue)
  # is what keeps this precise: jobs legitimately waiting behind a long run on
  # a live instance's queue belong to runs that are NOT stuck, so they are
  # never touched.
  # A pending run that said it is waiting its turn, while something really is
  # executing, is QUEUED — not stuck. Running runs are judged on their own
  # timeout and are never excused this way.
  defp queued?(%TestRun{status: :pending, config: config}, true) when is_map(config),
    do: Map.get(config, "queued") == true

  defp queued?(%TestRun{}, _executing?), do: false

  defp run_executing?(actor) do
    case TestRun
         |> Ash.Query.filter(status == :running)
         |> Ash.Query.limit(1)
         |> Ash.read(actor: actor) do
      {:ok, [_ | _]} ->
        true

      {:ok, []} ->
        false

      {:error, error} ->
        # Fail SAFE: if we cannot tell, do not fail runs that may be queued.
        Logger.error(
          "Observatory StuckRunCleanupWorker: could not check for running runs: #{inspect(error)}"
        )

        true
    end
  end

  defp queued_note(0), do: ""
  defp queued_note(n), do: " (#{n} more still queued behind another run)"

  defp cancel_pending_jobs_for_run(run_id) do
    import Ecto.Query

    jobs =
      Oban.Job
      |> where([j], j.state in ["available", "scheduled", "retryable"])
      |> where([j], fragment("?->>'run_id' = ?", j.args, ^run_id))
      |> ReactiveProxy.ObanRepo.all()

    Enum.each(jobs, fn job ->
      case Oban.cancel_job(job) do
        :ok ->
          Logger.info(
            "Observatory StuckRunCleanupWorker: cancelled queued job #{job.id} " <>
              "(#{job.worker} on #{job.queue}) for failed run #{run_id}"
          )

        {:error, err} ->
          Logger.error(
            "Observatory StuckRunCleanupWorker: failed to cancel job #{job.id} " <>
              "for run #{run_id}: #{inspect(err)}"
          )
      end
    end)
  end

  # Note: Oban.cancel_job/1 only updates the job's DB state — it cannot terminate
  # an already-executing worker process. The actual process cleanup relies on the
  # 120-minute port timeout in TestWorker.collect_port_output/3, which kills the
  # OS process and returns. This cancellation prevents Oban from retrying the job
  # if it eventually returns, and keeps the jobs table clean.
  #
  # The queue match covers the shared "observatory" queue AND the per-instance
  # queues run execution is pinned to (`Observatory.instance_queue/0`).
  defp cancel_stale_oban_jobs do
    import Ecto.Query

    cutoff = DateTime.add(DateTime.utc_now(), -135, :minute)
    instance_queues = ReactiveProxy.Observatory.instance_queue_like_pattern()

    stale_jobs =
      Oban.Job
      |> where(
        [j],
        (j.queue == "observatory" or like(j.queue, ^instance_queues)) and
          j.state == "executing" and j.attempted_at < ^cutoff
      )
      |> ReactiveProxy.ObanRepo.all()

    case stale_jobs do
      [] ->
        :ok

      jobs ->
        Enum.each(jobs, fn job ->
          case Oban.cancel_job(job) do
            :ok ->
              :ok

            {:error, err} ->
              Logger.error(
                "StuckRunCleanupWorker: failed to cancel Oban job #{job.id}: #{inspect(err)}"
              )
          end
        end)

        Logger.warning("StuckRunCleanupWorker: cancelled #{length(jobs)} stale Oban job(s)")
    end
  end
end

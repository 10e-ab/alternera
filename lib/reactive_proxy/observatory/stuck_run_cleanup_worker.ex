defmodule ReactiveProxy.Observatory.StuckRunCleanupWorker do
  @moduledoc """
  Periodic Oban worker that finds and fails test runs stuck in :pending or :running.

  Runs every 5 minutes via cron. Marks as failed:
  - Runs in :pending for more than 5 minutes
  - Runs in :running for more than 60 minutes

  Additionally cancels stale Oban jobs executing for more than 65 minutes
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
  @running_timeout_minutes 60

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

      {:ok, stuck_runs} ->
        Logger.warning(
          "Observatory StuckRunCleanupWorker: found #{length(stuck_runs)} stuck run(s)"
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

  # Note: Oban.cancel_job/1 only updates the job's DB state — it cannot terminate
  # an already-executing worker process. The actual process cleanup relies on the
  # 70-minute port timeout in TestWorker.collect_port_output/3, which kills the
  # OS process and returns. This cancellation prevents Oban from retrying the job
  # if it eventually returns, and keeps the jobs table clean.
  defp cancel_stale_oban_jobs do
    import Ecto.Query

    cutoff = DateTime.add(DateTime.utc_now(), -65, :minute)

    stale_jobs =
      Oban.Job
      |> where(
        [j],
        j.queue == "observatory" and j.state == "executing" and j.attempted_at < ^cutoff
      )
      |> ReactiveProxy.ObanRepo.all()

    case stale_jobs do
      [] ->
        :ok

      jobs ->
        Enum.each(jobs, fn job ->
          case Oban.cancel_job(job.id) do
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

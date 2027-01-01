defmodule Alternera.Observatory.StuckRunCleanupWorker do
  @moduledoc """
  Periodic Oban worker that finds and fails test runs stuck in :pending or :running.

  Runs every 5 minutes via cron. Marks as failed:
  - Runs in :pending for more than 5 minutes, unless they are QUEUED
  - Runs in :running for more than 130 minutes
  - Sub-runs of a load batch still :running more than 5 minutes after their
    parent finished. The batch completes its parent only after every sub-run
    has returned, so such a row is one whose completion was lost; left alone
    it holds `TestRun.has_active_run?/2`, and with it every later run, until
    the 130-minute timeout.

  ⚠️ The queued exemption is load-bearing. Only one Observatory run executes at
  a time, so a run triggered behind a long one legitimately sits `:pending` for
  as long as that run takes — its `TestWorker` job snoozes, re-checks, and
  stamps `config["queued"]`. Failing those after five minutes would kill
  exactly the runs the queue is working through.

  The exemption is deliberately narrow: it applies while another run is
  executing, and for 5 minutes after one ended. A waiting run asks for the
  free slot only when its job's snooze ends, so right after a run there is a
  gap in which nothing is running and the next one is still `:pending`. A run
  marked queued that leaves a free slot unused for longer is stuck, and gets
  failed like any other.

  Additionally cancels stale Oban jobs executing for more than 135 minutes
  (intentionally staggered beyond the running timeout to allow normal cleanup first).
  """

  use Oban.Worker,
    queue: :observatory,
    max_attempts: 1

  require Ash.Query
  require Logger

  alias Alternera.Observatory.LiveOutput
  alias Alternera.Observatory.TestRun

  @pending_timeout_minutes 5
  # The system suite takes about 80 minutes at 3,000 tests (2026-10); a run
  # that is still going at 130 is stuck, and TestWorker's 120-minute port
  # timeout has already killed its process by then.
  @running_timeout_minutes 130
  # Grace after a parent finishes before its still-running sub-run counts as
  # orphaned: an abort cancels the parent first and kills the sub-run's
  # process a moment later.
  @orphan_grace_minutes 5
  # How long after a run ended a queued one may still be about to claim the
  # slot. TestWorker asks every 15 seconds; the rest covers a restart between
  # the two runs.
  @free_slot_grace_minutes 5

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    result = cleanup_stuck_runs()
    cancel_stale_oban_jobs()
    result
  end

  defp cleanup_stuck_runs do
    actor = Alternera.SystemActor.new()
    now = DateTime.utc_now()

    pending_cutoff = DateTime.add(now, -@pending_timeout_minutes, :minute)
    running_cutoff = DateTime.add(now, -@running_timeout_minutes, :minute)

    case TestRun
         |> Ash.Query.filter(
           (status == :pending and inserted_at < ^pending_cutoff) or
             (status == :running and started_at < ^running_cutoff)
         )
         |> Ash.read(actor: actor) do
      {:ok, timed_out} ->
        orphans = orphaned_sub_runs(actor, now)
        candidates = Enum.uniq_by(timed_out ++ Map.keys(orphans), & &1.id)
        orphan_parents = Map.new(orphans, fn {run, parent_id} -> {run.id, parent_id} end)
        fail_runs(candidates, orphan_parents, actor)

      {:error, error} ->
        Logger.error(
          "Observatory StuckRunCleanupWorker: failed to query stuck runs: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp fail_runs([], _orphan_parents, _actor), do: :ok

  defp fail_runs(candidates, orphan_parents, actor) do
    waiting_for_a_slot? = slot_in_use?(actor)
    stuck_runs = Enum.reject(candidates, &queued?(&1, waiting_for_a_slot?))

    Logger.warning(
      "Observatory StuckRunCleanupWorker: found #{length(stuck_runs)} stuck run(s)" <>
        queued_note(length(candidates) - length(stuck_runs))
    )

    Enum.each(stuck_runs, fn run ->
      reason = failure_reason(run, Map.get(orphan_parents, run.id))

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
  end

  # `TestRun.fail_stuck` derives the failure summary from these phrases
  # ("stuck in …", "after its parent run"); keep the two in step.
  defp failure_reason(run, nil),
    do: "Marked as failed by periodic cleanup (stuck in #{run.status} for too long)"

  defp failure_reason(_run, parent_id),
    do:
      "Marked as failed by periodic cleanup (still running after its parent run " <>
        "#{parent_id} finished)"

  # Running sub-runs whose parent (`config["parent_run_id"]`) finished more
  # than @orphan_grace_minutes ago, as %{run => parent_id}.
  defp orphaned_sub_runs(actor, now) do
    cutoff = DateTime.add(now, -@orphan_grace_minutes, :minute)

    # Only the columns the sweep and fail_runs/3 use: a running row's
    # raw_output can be large, and this runs every five minutes.
    with {:ok, running} <-
           TestRun
           |> Ash.Query.filter(status == :running)
           |> Ash.Query.select([:id, :status, :type, :config])
           |> Ash.read(actor: actor),
         sub_runs = Enum.filter(running, &parent_id/1),
         parent_ids = sub_runs |> Enum.map(&parent_id/1) |> Enum.uniq(),
         {:ok, finished_parents} <- finished_parents(parent_ids, cutoff, actor) do
      finished = MapSet.new(finished_parents, & &1.id)

      for run <- sub_runs, MapSet.member?(finished, parent_id(run)), into: %{} do
        {run, parent_id(run)}
      end
    else
      {:error, error} ->
        Logger.error(
          "Observatory StuckRunCleanupWorker: failed to query orphaned sub-runs: " <>
            inspect(error)
        )

        %{}
    end
  end

  defp finished_parents([], _cutoff, _actor), do: {:ok, []}

  defp finished_parents(parent_ids, cutoff, actor) do
    TestRun
    |> Ash.Query.filter(
      id in ^parent_ids and status not in [:pending, :running] and finished_at < ^cutoff
    )
    |> Ash.read(actor: actor)
  end

  defp parent_id(%TestRun{config: %{"parent_run_id" => id}}) when is_binary(id), do: id
  defp parent_id(%TestRun{}), do: nil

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
  # A pending run that said it is waiting its turn, while the slot is taken or
  # has just come free, is QUEUED — not stuck. Running runs are judged on their
  # own timeout and are never excused this way.
  defp queued?(%TestRun{status: :pending, config: config}, true) when is_map(config),
    do: Map.get(config, "queued") == true

  defp queued?(%TestRun{}, _slot_in_use?), do: false

  # True while a run executes and for @free_slot_grace_minutes after one ended.
  # A run that never started never held the slot, so failing one here does not
  # count. `updated_at` and not `finished_at`: a run closed because its result
  # could not be recorded has no `finished_at`.
  defp slot_in_use?(actor) do
    freed_cutoff = DateTime.add(DateTime.utc_now(), -@free_slot_grace_minutes, :minute)

    case TestRun
         |> Ash.Query.filter(
           status == :running or
             (status != :pending and not is_nil(started_at) and updated_at > ^freed_cutoff)
         )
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
      |> Alternera.ObanRepo.all()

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
    instance_queues = Alternera.Observatory.instance_queue_like_pattern()

    stale_jobs =
      Oban.Job
      |> where(
        [j],
        (j.queue == "observatory" or like(j.queue, ^instance_queues)) and
          j.state == "executing" and j.attempted_at < ^cutoff
      )
      |> Alternera.ObanRepo.all()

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

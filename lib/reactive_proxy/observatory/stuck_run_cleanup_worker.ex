defmodule ReactiveProxy.Observatory.StuckRunCleanupWorker do
  @moduledoc """
  Periodic Oban worker that finds and fails test runs stuck in :pending or :running.

  Runs every 5 minutes via cron. Marks as failed:
  - Runs in :pending for more than 5 minutes
  - Runs in :running for more than 30 minutes
  """

  use Oban.Worker,
    queue: :observatory,
    max_attempts: 1

  require Ash.Query
  require Logger

  alias ReactiveProxy.Observatory.TestRun

  @pending_timeout_minutes 5
  @running_timeout_minutes 30

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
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

          case TestRun.fail_stuck(run.id, %{raw_output: reason}, actor: actor) do
            {:ok, _} ->
              Logger.info(
                "Observatory StuckRunCleanupWorker: marked run #{run.id} (#{run.type}/#{run.status}) as failed"
              )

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
end

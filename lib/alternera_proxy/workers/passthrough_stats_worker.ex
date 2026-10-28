defmodule AlterneraProxy.Workers.PassthroughStatsWorker do
  @moduledoc """
  Oban cron worker for passthrough-stats rollups and cleanup.

  Replaces the old per-node `PassthroughStatsAggregator` GenServer, which
  ticked hourly on EVERY instance and therefore double-counted rollups and
  raced on deleting the aggregated minute rows. As an Oban cron job (like the
  sibling `DataCleanupWorker`/`PartitionCleanupWorker`) it runs exactly once
  per hour cluster-wide, coordinated through the shared DB.
  """

  # The unique period MUST exceed the hourly cron interval: otherwise a run that
  # is still :executing past the window no longer dedupes the next tick, and two
  # concurrent runs would double-sum the (non-atomic) rollups and race on
  # deleting the source rows — the exact bug this cluster-wide job prevents.
  # 90 min covers overruns while still letting the next hour's run enqueue once
  # the prior run has completed.
  #
  # A bare `:period` integer is SECONDS, so `:timer.minutes(90)` was a 62-day
  # window that stopped the schedule after its first run. The guard is also
  # against an in-flight run only: under Oban's default states a COMPLETED run
  # would suppress the next hourly tick, the opposite of what is described
  # above.
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: {90, :minutes}, states: :incomplete]

  alias AlterneraProxy.Proxy.PassthroughStatsAggregator

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    PassthroughStatsAggregator.run()
  end
end

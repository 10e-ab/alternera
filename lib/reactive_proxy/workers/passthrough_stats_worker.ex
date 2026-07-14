defmodule ReactiveProxy.Workers.PassthroughStatsWorker do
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
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: :timer.minutes(90)]

  alias ReactiveProxy.Proxy.PassthroughStatsAggregator

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    PassthroughStatsAggregator.run()
  end
end

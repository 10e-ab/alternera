defmodule ReactiveProxy.Workers.PassthroughStatsWorker do
  @moduledoc """
  Oban cron worker for passthrough-stats rollups and cleanup.

  Replaces the old per-node `PassthroughStatsAggregator` GenServer, which
  ticked hourly on EVERY instance and therefore double-counted rollups and
  raced on deleting the aggregated minute rows. As an Oban cron job (like the
  sibling `DataCleanupWorker`/`PartitionCleanupWorker`) it runs exactly once
  per hour cluster-wide, coordinated through the shared DB.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: :timer.minutes(50)]

  alias ReactiveProxy.Proxy.PassthroughStatsAggregator

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    PassthroughStatsAggregator.run()
  end
end

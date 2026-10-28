defmodule AlterneraProxy.Repo.Migrations.MigrateCleanupQueueToMaintenance do
  use Ecto.Migration

  @doc """
  Moves any stranded Oban jobs from the old :cleanup queue to the new :maintenance queue.

  DataCleanupWorker was renamed from `queue: :cleanup` to `queue: :maintenance`.
  Without this migration, any existing jobs in the old queue would never be picked up.
  """

  def up do
    execute("""
    UPDATE oban_jobs
    SET queue = 'maintenance'
    WHERE queue = 'cleanup'
      AND state IN ('available', 'scheduled', 'retryable')
    """)
  end

  def down do
    # No-op: we don't want to move jobs back to the old queue
    :ok
  end
end

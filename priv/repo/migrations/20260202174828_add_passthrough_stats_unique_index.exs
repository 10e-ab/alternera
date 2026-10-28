defmodule AlterneraProxy.Repo.Migrations.AddPassthroughStatsUniqueIndex do
  use Ecto.Migration

  def change do
    # Add unique constraint for the Ash identity :unique_period_stats
    # Identity is on [:tenant_id, :period_start, :stats_type, :host, :aggregation_level]
    # Note: Index may already exist from previous manual creation
    create_if_not_exists unique_index(
                           :passthrough_stats,
                           [:tenant_id, :period_start, :stats_type, :host, :aggregation_level],
                           name: "passthrough_stats_unique_period_stats_index"
                         )
  end
end

defmodule AlterneraProxy.Repo.Migrations.UpdatePassthroughStatsPerHost do
  use Ecto.Migration

  def change do
    # Drop existing data since we're changing the structure
    execute "TRUNCATE TABLE passthrough_stats"

    # Add host column
    alter table(:passthrough_stats) do
      add :host, :string, null: false
      remove :top_hosts
    end

    # Add index for host queries
    create index(:passthrough_stats, [:tenant_id, :host, :period_start])
    create index(:passthrough_stats, [:tenant_id, :period_start])
    create index(:passthrough_stats, [:host])
  end
end

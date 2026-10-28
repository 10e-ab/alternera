defmodule AlterneraProxy.Repo.Migrations.DropLegacyTablesAndCreateTestUpdateCandidates do
  @moduledoc """
  Drops all legacy tables left over from the original partitioning cutover,
  orphaned partition staging tables, and creates the test_update_candidates
  table that was missing a migration.
  """

  use Ecto.Migration

  @legacy_tables [
    "http_exchanges_legacy",
    "websocket_sessions_legacy",
    "websocket_messages_legacy",
    "rule_executions_legacy",
    "test_executions_legacy",
    "passthrough_stats_legacy",
    "certificate_errors_legacy",
    "performance_metric_snapshots_legacy",
    "inbound_connections_legacy",
    "outbound_connections_legacy"
  ]

  def up do
    # Drop legacy tables (remnants of the pre-partition cutover)
    for table <- @legacy_tables do
      execute "DROP TABLE IF EXISTS #{table} CASCADE"
    end

    # Drop orphaned partition staging tables
    execute "DROP TABLE IF EXISTS partition_staging_328770"
    execute "DROP TABLE IF EXISTS partition_staging_379810"

    # Create test_update_candidates (Ash resource existed but migration was never generated)
    create_if_not_exists table(:test_update_candidates, primary_key: false) do
      add :id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()")
      add :tenant_id, references(:tenants, type: :uuid, on_delete: :delete_all), null: false
      add :test_id, references(:tests, type: :uuid, on_delete: :delete_all), null: false
      add :exchange_id, :uuid, null: false
      add :similarity_score, :float, null: false
      add :diff_summary, :map, default: %{}
      add :response_diff, :text
      add :headers_diff, :map, default: %{}
      add :status_code_changed, :boolean, default: false
      add :detected_at, :utc_datetime_usec, null: false
      add :dismissed_at, :utc_datetime_usec
      add :applied_at, :utc_datetime_usec
      add :dismissed_reason, :text

      timestamps(type: :utc_datetime_usec)
    end

    create_if_not_exists index(:test_update_candidates, [:tenant_id])
    create_if_not_exists index(:test_update_candidates, [:test_id])
    create_if_not_exists index(:test_update_candidates, [:exchange_id])
  end

  def down do
    drop_if_exists table(:test_update_candidates)
  end
end

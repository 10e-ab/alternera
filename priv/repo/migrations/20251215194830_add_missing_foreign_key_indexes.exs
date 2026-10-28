defmodule AlterneraProxy.Repo.Migrations.AddMissingForeignKeyIndexes do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    # High impact - frequently joined/filtered
    create index(:certificate_errors, [:http_exchange_id], concurrently: true)
    create index(:certificate_errors, [:tenant_id], concurrently: true)
    create index(:rule_executions, [:exchange_id], concurrently: true)

    # Medium/Low impact - smaller tables but still good practice
    create index(:api_keys, [:user_id], concurrently: true)
    create index(:cleanup_stats, [:tenant_id], concurrently: true)
    create index(:rate_limit_events, [:admin_id], concurrently: true)
    create index(:upstream_ca_certificates, [:tenant_id], concurrently: true)
  end
end

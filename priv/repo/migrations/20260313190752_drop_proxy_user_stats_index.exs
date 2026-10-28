defmodule AlterneraProxy.Repo.Migrations.DropProxyUserStatsIndex do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    execute "DROP INDEX CONCURRENTLY IF EXISTS http_exchanges_default_partition_proxy_user_stats_idx"
  end

  def down do
    execute """
    CREATE INDEX CONCURRENTLY IF NOT EXISTS http_exchanges_default_partition_proxy_user_stats_idx
    ON http_exchanges_default_partition (tenant_id, proxy_user_id, requested_at DESC)
    WHERE proxy_user_id IS NOT NULL
    """
  end
end

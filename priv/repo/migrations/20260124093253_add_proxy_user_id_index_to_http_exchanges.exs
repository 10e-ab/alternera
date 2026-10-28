defmodule AlterneraProxy.Repo.Migrations.AddProxyUserIdIndexToHttpExchanges do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    # Create index on the default partition (where current data lives)
    # PostgreSQL doesn't support CREATE INDEX CONCURRENTLY on partitioned tables,
    # but it works on individual partitions.
    # Note: After cutover migration, the partition is named http_exchanges_default_partition
    execute """
    CREATE INDEX CONCURRENTLY IF NOT EXISTS http_exchanges_default_partition_proxy_user_stats_idx
    ON http_exchanges_default_partition (tenant_id, proxy_user_id, requested_at DESC)
    WHERE proxy_user_id IS NOT NULL
    """
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS http_exchanges_default_partition_proxy_user_stats_idx"
  end
end

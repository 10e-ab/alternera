defmodule AlterneraProxy.Repo.Migrations.CutoverToPartitionedHttpExchanges do
  @moduledoc """
  Cutover migration: switches from old http_exchanges to partitioned table.

  IMPORTANT: Run this migration with the app STOPPED.

  Migration sequence:
  1. Stop the application
  2. Run snapshot backfill (while old table still exists):
     iex> AlterneraProxy.Testing.SnapshotBackfill.run()
  3. Run this migration: mix ecto.migrate
  4. Run data migration (copies from legacy to partitioned):
     iex> AlterneraProxy.Partition.Migration.run()
  5. Start the application

  This migration:
  1. Renames http_exchanges -> http_exchanges_legacy
  2. Renames http_exchanges_partitioned -> http_exchanges
  3. Renames default partition to match
  4. Updates index names
  """

  use Ecto.Migration

  def up do
    # Step 1: Rename old table to legacy
    execute "ALTER TABLE http_exchanges RENAME TO http_exchanges_legacy"

    # Step 2: Rename partitioned table to main name
    execute "ALTER TABLE http_exchanges_partitioned RENAME TO http_exchanges"

    # Step 3: Rename the default partition to match new parent name
    execute "ALTER TABLE http_exchanges_default RENAME TO http_exchanges_default_partition"

    # Step 4: Rename indexes on the new main table
    execute """
    ALTER INDEX IF EXISTS http_exchanges_partitioned_tenant_requested_at_idx
    RENAME TO http_exchanges_tenant_requested_at_idx
    """

    execute """
    ALTER INDEX IF EXISTS http_exchanges_partitioned_proxy_user_id_idx
    RENAME TO http_exchanges_proxy_user_id_idx
    """

    execute """
    ALTER INDEX IF EXISTS http_exchanges_partitioned_rules_applied_idx
    RENAME TO http_exchanges_rules_applied_idx
    """

    execute """
    ALTER INDEX IF EXISTS http_exchanges_partitioned_protocol_requested_at_idx
    RENAME TO http_exchanges_protocol_requested_at_idx
    """

    # Note: Foreign keys from tests table reference http_exchanges by ID
    # Since we're keeping the same IDs, no FK updates needed
  end

  def down do
    # Reverse the renames
    execute "ALTER TABLE http_exchanges RENAME TO http_exchanges_partitioned"
    execute "ALTER TABLE http_exchanges_default_partition RENAME TO http_exchanges_default"
    execute "ALTER TABLE http_exchanges_legacy RENAME TO http_exchanges"

    # Rename indexes back
    execute """
    ALTER INDEX IF EXISTS http_exchanges_tenant_requested_at_idx
    RENAME TO http_exchanges_partitioned_tenant_requested_at_idx
    """

    execute """
    ALTER INDEX IF EXISTS http_exchanges_proxy_user_id_idx
    RENAME TO http_exchanges_partitioned_proxy_user_id_idx
    """

    execute """
    ALTER INDEX IF EXISTS http_exchanges_rules_applied_idx
    RENAME TO http_exchanges_partitioned_rules_applied_idx
    """

    execute """
    ALTER INDEX IF EXISTS http_exchanges_protocol_requested_at_idx
    RENAME TO http_exchanges_partitioned_protocol_requested_at_idx
    """
  end
end

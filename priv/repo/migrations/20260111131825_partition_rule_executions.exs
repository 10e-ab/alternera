defmodule AlterneraProxy.Repo.Migrations.PartitionRuleExecutions do
  @moduledoc """
  Converts rule_executions to a partitioned table using composite (tenant_id, week) strategy.

  Partition structure:
  - Parent table: rule_executions (LIST partitioned by tenant_id)
  - Tenant partition: rule_exec_tenant_{short_id} (RANGE partitioned by inserted_at)
  - Week partition: rule_exec_tenant_{short_id}_{year}w{week}

  This migration:
  1. Creates partitioned table structure
  2. Migrates existing data
  3. Swaps tables (old -> _legacy, new -> rule_executions)

  Note: Foreign keys to rule_executions from other tables must be handled separately.
  The FK to routing_rules is dropped because PostgreSQL doesn't support FKs to
  partitioned tables unless all partition key columns are included.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    # Step 0: Clean up any partial state from previous failed runs
    execute """
    DO $$
    DECLARE
      is_partitioned BOOLEAN;
    BEGIN
      -- Check if rule_executions is already partitioned
      SELECT EXISTS (
        SELECT 1 FROM pg_partitioned_table pt
        JOIN pg_class c ON pt.partrelid = c.oid
        WHERE c.relname = 'rule_executions'
      ) INTO is_partitioned;

      IF is_partitioned THEN
        -- Already partitioned from a partial run, drop it and restore legacy
        DROP TABLE IF EXISTS rule_executions CASCADE;
        IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'rule_executions_legacy') THEN
          ALTER TABLE rule_executions_legacy RENAME TO rule_executions;
        END IF;
      END IF;

      -- Drop the intermediate partitioned table if it exists
      IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'rule_executions_partitioned') THEN
        DROP TABLE rule_executions_partitioned CASCADE;
      END IF;

      -- If rule_executions doesn't exist but legacy does, restore it
      IF NOT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'rule_executions')
         AND EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'rule_executions_legacy') THEN
        ALTER TABLE rule_executions_legacy RENAME TO rule_executions;
      END IF;

      -- Clean up orphaned indexes from previous partial runs
      DROP INDEX IF EXISTS rule_executions_routing_rule_id_index;
      DROP INDEX IF EXISTS rule_executions_tenant_id_index;
      DROP INDEX IF EXISTS rule_executions_inserted_at_index;
      DROP INDEX IF EXISTS rule_executions_routing_rule_id_inserted_at_index;
      DROP INDEX IF EXISTS rule_executions_partitioned_routing_rule_id_index;
      DROP INDEX IF EXISTS rule_executions_partitioned_tenant_id_index;
      DROP INDEX IF EXISTS rule_executions_partitioned_inserted_at_index;
    END $$
    """

    # Step 1: Create new partitioned table with composite primary key
    execute """
    CREATE TABLE rule_executions_partitioned (
      id uuid NOT NULL DEFAULT gen_random_uuid(),
      routing_rule_id uuid NOT NULL,
      tenant_id uuid NOT NULL,
      exchange_id uuid,
      request_id text,
      method text,
      original_url text,
      transformed_url text,
      conditions_matched boolean,
      transformations_applied jsonb DEFAULT '{}'::jsonb,
      execution_time_ms double precision,
      success boolean,
      error_message text,
      inserted_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      PRIMARY KEY (id, tenant_id, inserted_at)
    ) PARTITION BY LIST (tenant_id)
    """

    # Step 2: Create default partition for unmapped tenants
    execute """
    CREATE TABLE rule_exec_default PARTITION OF rule_executions_partitioned
    DEFAULT
    """

    # Step 3: Get all tenant IDs and create partitions for each
    flush()

    # Get distinct tenant_ids from existing data
    {:ok, %{rows: tenant_rows}} =
      repo().query("SELECT DISTINCT tenant_id FROM rule_executions WHERE tenant_id IS NOT NULL")

    for [tenant_id_binary] <- tenant_rows do
      {:ok, tenant_id} = Ecto.UUID.load(tenant_id_binary)
      short_id = String.slice(String.replace(tenant_id, "-", ""), 0, 8)
      tenant_partition = "rule_exec_tenant_#{short_id}"

      # Create tenant partition
      execute """
      CREATE TABLE IF NOT EXISTS #{tenant_partition}
      PARTITION OF rule_executions_partitioned
      FOR VALUES IN ('#{tenant_id}')
      PARTITION BY RANGE (inserted_at)
      """

      # Get week ranges for this tenant's data
      {:ok, %{rows: week_rows}} =
        repo().query(
          """
          SELECT DISTINCT
            EXTRACT(isoyear FROM inserted_at)::int as year,
            EXTRACT(week FROM inserted_at)::int as week
          FROM rule_executions
          WHERE tenant_id = $1
          ORDER BY year, week
          """,
          [tenant_id_binary]
        )

      for [year, week] <- week_rows do
        week_str = String.pad_leading("#{week}", 2, "0")
        week_partition = "#{tenant_partition}_#{year}w#{week_str}"

        # Calculate week boundaries
        week_start = week_start_date(year, week)
        week_end = Date.add(week_start, 7)

        execute """
        CREATE TABLE IF NOT EXISTS #{week_partition}
        PARTITION OF #{tenant_partition}
        FOR VALUES FROM ('#{week_start}') TO ('#{week_end}')
        """
      end
    end

    # Step 4: Copy data from old table to new partitioned table
    execute """
    INSERT INTO rule_executions_partitioned (
      id, routing_rule_id, tenant_id, exchange_id, request_id,
      method, original_url, transformed_url, conditions_matched,
      transformations_applied, execution_time_ms, success, error_message,
      inserted_at
    )
    SELECT
      id, routing_rule_id, tenant_id, exchange_id, request_id,
      method, original_url, transformed_url, conditions_matched,
      transformations_applied, execution_time_ms, success, error_message,
      inserted_at
    FROM rule_executions
    """

    # Step 5: Create indexes on partitioned table
    execute """
    CREATE INDEX rule_executions_partitioned_routing_rule_id_index
    ON rule_executions_partitioned (routing_rule_id)
    """

    execute """
    CREATE INDEX rule_executions_partitioned_tenant_id_index
    ON rule_executions_partitioned (tenant_id)
    """

    execute """
    CREATE INDEX rule_executions_partitioned_inserted_at_index
    ON rule_executions_partitioned (inserted_at)
    """

    execute """
    CREATE INDEX rule_executions_partitioned_routing_rule_id_inserted_at_index
    ON rule_executions_partitioned (routing_rule_id, inserted_at)
    """

    # Step 6: Rename tables
    execute "ALTER TABLE rule_executions RENAME TO rule_executions_legacy"
    execute "ALTER TABLE rule_executions_partitioned RENAME TO rule_executions"

    # Step 7: Rename indexes (idempotent - only rename if source exists)
    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'rule_executions_partitioned_routing_rule_id_index') THEN
        ALTER INDEX rule_executions_partitioned_routing_rule_id_index
        RENAME TO rule_executions_routing_rule_id_index;
      END IF;
    END $$
    """

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'rule_executions_partitioned_tenant_id_index') THEN
        ALTER INDEX rule_executions_partitioned_tenant_id_index
        RENAME TO rule_executions_tenant_id_index;
      END IF;
    END $$
    """

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'rule_executions_partitioned_inserted_at_index') THEN
        ALTER INDEX rule_executions_partitioned_inserted_at_index
        RENAME TO rule_executions_inserted_at_index;
      END IF;
    END $$
    """

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'rule_executions_partitioned_routing_rule_id_inserted_at_index') THEN
        ALTER INDEX rule_executions_partitioned_routing_rule_id_inserted_at_index
        RENAME TO rule_executions_routing_rule_id_inserted_at_index;
      END IF;
    END $$
    """

    # Note: FK constraints to partitioned tables are not recreated.
    # PostgreSQL requires all partition key columns in FK constraints to partitioned tables.
    # Data integrity is maintained by:
    # 1. Application-level validation
    # 2. Tenant-based queries (always filtered by tenant_id)
    # 3. Partition-based cleanup (dropping partition cascades to related data)
  end

  def down do
    # Check if legacy table exists
    {:ok, %{rows: [[legacy_exists]]}} =
      repo().query(
        "SELECT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'rule_executions_legacy')"
      )

    if legacy_exists do
      # Swap tables back
      execute "DROP TABLE IF EXISTS rule_executions CASCADE"
      execute "ALTER TABLE rule_executions_legacy RENAME TO rule_executions"
    end
  end

  # Helper function to calculate ISO week start date
  defp week_start_date(year, week) do
    # Get January 4th of the year (always in week 1)
    jan4 = Date.new!(year, 1, 4)
    day_of_week = Date.day_of_week(jan4)
    # Get Monday of week 1
    week1_monday = Date.add(jan4, 1 - day_of_week)
    # Add weeks to get target week Monday
    Date.add(week1_monday, (week - 1) * 7)
  end
end

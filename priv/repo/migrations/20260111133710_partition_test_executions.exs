defmodule AlterneraProxy.Repo.Migrations.PartitionTestExecutions do
  @moduledoc """
  Converts test_executions to a partitioned table using composite (tenant_id, week) strategy.

  Partition structure:
  - Parent table: test_executions (LIST partitioned by tenant_id)
  - Tenant partition: test_exec_tenant_{short_id} (RANGE partitioned by inserted_at)
  - Week partition: test_exec_tenant_{short_id}_{year}w{week}

  This migration:
  1. Drops FK constraints (PostgreSQL doesn't support FKs to partitioned tables)
  2. Creates partitioned table structure
  3. Migrates existing data
  4. Swaps tables (old -> _legacy, new -> test_executions)

  Note: Foreign keys to/from test_executions must be handled separately.
  The FKs are dropped because PostgreSQL doesn't support FKs to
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
      -- Check if test_executions is already partitioned
      SELECT EXISTS (
        SELECT 1 FROM pg_partitioned_table pt
        JOIN pg_class c ON pt.partrelid = c.oid
        WHERE c.relname = 'test_executions'
      ) INTO is_partitioned;

      IF is_partitioned THEN
        -- Already partitioned from a partial run, drop it and restore legacy
        DROP TABLE IF EXISTS test_executions CASCADE;
        IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'test_executions_legacy') THEN
          ALTER TABLE test_executions_legacy RENAME TO test_executions;
        END IF;
      END IF;

      -- Drop the intermediate partitioned table if it exists
      IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'test_executions_partitioned') THEN
        DROP TABLE test_executions_partitioned CASCADE;
      END IF;

      -- If test_executions doesn't exist but legacy does, restore it
      IF NOT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'test_executions')
         AND EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'test_executions_legacy') THEN
        ALTER TABLE test_executions_legacy RENAME TO test_executions;
      END IF;

      -- Clean up orphaned indexes from previous partial runs
      DROP INDEX IF EXISTS test_executions_test_id_index;
      DROP INDEX IF EXISTS test_executions_http_exchange_id_index;
      DROP INDEX IF EXISTS test_executions_tenant_id_index;
      DROP INDEX IF EXISTS test_executions_execution_result_index;
      DROP INDEX IF EXISTS test_executions_inserted_at_index;
      DROP INDEX IF EXISTS test_executions_test_id_inserted_at_index;
      DROP INDEX IF EXISTS test_executions_tenant_id_execution_result_inserted_at_index;
      DROP INDEX IF EXISTS test_executions_assertion_results_idx;
      DROP INDEX IF EXISTS test_executions_matched_conditions_idx;
    END $$
    """

    # Step 1: Drop FK from http_exchanges to test_executions (if exists)
    # Note: This may not exist if http_exchanges was already partitioned
    # (PostgreSQL doesn't support FKs from partitioned tables to other tables)
    execute """
    DO $$
    BEGIN
      -- Only try to drop if the constraint actually exists on a non-partitioned table
      IF EXISTS (
        SELECT 1 FROM pg_constraint c
        JOIN pg_class r ON c.conrelid = r.oid
        WHERE c.conname = 'http_exchanges_test_execution_id_fkey'
          AND r.relkind = 'r'
      ) THEN
        ALTER TABLE http_exchanges DROP CONSTRAINT http_exchanges_test_execution_id_fkey;
      END IF;
    EXCEPTION WHEN undefined_object THEN
      -- Constraint doesn't exist, nothing to do
      NULL;
    END $$
    """

    # Step 2: Create new partitioned table with composite primary key
    execute """
    CREATE TABLE test_executions_partitioned (
      id uuid NOT NULL DEFAULT gen_random_uuid(),
      test_id uuid NOT NULL,
      http_exchange_id uuid,
      tenant_id uuid NOT NULL,
      match_type character varying,
      matched_conditions jsonb,
      execution_type character varying,
      execution_result character varying,
      assertion_results jsonb,
      failure_reason text,
      matching_duration_ms integer,
      execution_duration_ms integer,
      response_time_ms integer,
      request_snapshot jsonb,
      inserted_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      triggered_by text DEFAULT 'manual'::text,
      request_sent_at timestamp without time zone,
      response_received_at timestamp without time zone,
      response_snapshot jsonb DEFAULT '{}'::jsonb,
      scenario_execution_id uuid,
      variables_used jsonb DEFAULT '{}'::jsonb,
      environment_id uuid,
      PRIMARY KEY (id, tenant_id, inserted_at)
    ) PARTITION BY LIST (tenant_id)
    """

    # Step 3: Create default partition for unmapped tenants
    execute """
    CREATE TABLE test_exec_default PARTITION OF test_executions_partitioned
    DEFAULT
    """

    # Step 4: Get all tenant IDs and create partitions for each
    flush()

    # Get distinct tenant_ids from existing data
    {:ok, %{rows: tenant_rows}} =
      repo().query("SELECT DISTINCT tenant_id FROM test_executions WHERE tenant_id IS NOT NULL")

    for [tenant_id_binary] <- tenant_rows do
      {:ok, tenant_id} = Ecto.UUID.load(tenant_id_binary)
      short_id = String.slice(String.replace(tenant_id, "-", ""), 0, 8)
      tenant_partition = "test_exec_tenant_#{short_id}"

      # Create tenant partition
      execute """
      CREATE TABLE IF NOT EXISTS #{tenant_partition}
      PARTITION OF test_executions_partitioned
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
          FROM test_executions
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

    # Step 5: Copy data from old table to new partitioned table
    # Use dynamic SQL to only insert columns that exist in the source table
    execute """
    DO $$
    DECLARE
      col_list TEXT;
      insert_sql TEXT;
    BEGIN
      -- Get list of columns that exist in both source and target tables
      SELECT string_agg(c.column_name, ', ' ORDER BY c.ordinal_position)
      INTO col_list
      FROM information_schema.columns c
      WHERE c.table_name = 'test_executions'
        AND c.column_name IN (
          'id', 'test_id', 'http_exchange_id', 'tenant_id', 'match_type',
          'matched_conditions', 'execution_type', 'execution_result',
          'assertion_results', 'failure_reason', 'matching_duration_ms',
          'execution_duration_ms', 'response_time_ms', 'request_snapshot',
          'inserted_at', 'triggered_by', 'request_sent_at', 'response_received_at',
          'response_snapshot', 'scenario_execution_id', 'variables_used', 'environment_id'
        );

      -- Build and execute dynamic INSERT
      IF col_list IS NOT NULL AND col_list != '' THEN
        insert_sql := format(
          'INSERT INTO test_executions_partitioned (%s) SELECT %s FROM test_executions',
          col_list, col_list
        );
        EXECUTE insert_sql;
      END IF;
    END $$
    """

    # Step 6: Create indexes on partitioned table
    execute """
    CREATE INDEX test_executions_partitioned_test_id_index
    ON test_executions_partitioned (test_id)
    """

    execute """
    CREATE INDEX test_executions_partitioned_http_exchange_id_index
    ON test_executions_partitioned (http_exchange_id)
    """

    execute """
    CREATE INDEX test_executions_partitioned_tenant_id_index
    ON test_executions_partitioned (tenant_id)
    """

    execute """
    CREATE INDEX test_executions_partitioned_execution_result_index
    ON test_executions_partitioned (execution_result)
    """

    execute """
    CREATE INDEX test_executions_partitioned_inserted_at_index
    ON test_executions_partitioned (inserted_at)
    """

    execute """
    CREATE INDEX test_executions_partitioned_test_id_inserted_at_index
    ON test_executions_partitioned (test_id, inserted_at)
    """

    execute """
    CREATE INDEX test_executions_partitioned_tenant_id_execution_result_inserted_at_index
    ON test_executions_partitioned (tenant_id, execution_result, inserted_at)
    """

    execute """
    CREATE INDEX test_executions_partitioned_assertion_results_idx
    ON test_executions_partitioned USING GIN (assertion_results)
    """

    execute """
    CREATE INDEX test_executions_partitioned_matched_conditions_idx
    ON test_executions_partitioned USING GIN (matched_conditions)
    """

    # Step 7: Rename tables
    execute "ALTER TABLE test_executions RENAME TO test_executions_legacy"
    execute "ALTER TABLE test_executions_partitioned RENAME TO test_executions"

    # Step 8: Rename indexes (idempotent - only rename if source exists)
    rename_index("test_executions_partitioned_test_id_index", "test_executions_test_id_index")

    rename_index(
      "test_executions_partitioned_http_exchange_id_index",
      "test_executions_http_exchange_id_index"
    )

    rename_index("test_executions_partitioned_tenant_id_index", "test_executions_tenant_id_index")

    rename_index(
      "test_executions_partitioned_execution_result_index",
      "test_executions_execution_result_index"
    )

    rename_index(
      "test_executions_partitioned_inserted_at_index",
      "test_executions_inserted_at_index"
    )

    rename_index(
      "test_executions_partitioned_test_id_inserted_at_index",
      "test_executions_test_id_inserted_at_index"
    )

    rename_index(
      "test_executions_partitioned_tenant_id_execution_result_inserted_at_index",
      "test_executions_tenant_id_execution_result_inserted_at_index"
    )

    rename_index(
      "test_executions_partitioned_assertion_results_idx",
      "test_executions_assertion_results_idx"
    )

    rename_index(
      "test_executions_partitioned_matched_conditions_idx",
      "test_executions_matched_conditions_idx"
    )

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
        "SELECT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'test_executions_legacy')"
      )

    if legacy_exists do
      # Swap tables back
      execute "DROP TABLE IF EXISTS test_executions CASCADE"
      execute "ALTER TABLE test_executions_legacy RENAME TO test_executions"

      # Re-create FK from http_exchanges if needed
      execute """
      DO $$
      BEGIN
        IF NOT EXISTS (
          SELECT 1 FROM pg_constraint WHERE conname = 'http_exchanges_test_execution_id_fkey'
        ) AND EXISTS (
          SELECT 1 FROM information_schema.columns
          WHERE table_name = 'http_exchanges' AND column_name = 'test_execution_id'
        ) THEN
          ALTER TABLE http_exchanges
          ADD CONSTRAINT http_exchanges_test_execution_id_fkey
          FOREIGN KEY (test_execution_id) REFERENCES test_executions(id);
        END IF;
      END $$
      """
    end
  end

  # Helper function to rename index idempotently
  defp rename_index(old_name, new_name) do
    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = '#{old_name}') THEN
        ALTER INDEX #{old_name} RENAME TO #{new_name};
      END IF;
    END $$
    """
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

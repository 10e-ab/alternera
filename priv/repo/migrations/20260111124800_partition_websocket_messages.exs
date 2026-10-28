defmodule AlterneraProxy.Repo.Migrations.PartitionWebsocketMessages do
  @moduledoc """
  Converts websocket_messages to a partitioned table using composite (tenant_id, week) strategy.

  Partition structure:
  - Parent table: websocket_messages (LIST partitioned by tenant_id)
  - Tenant partition: ws_messages_tenant_{short_id} (RANGE partitioned by timestamp)
  - Week partition: ws_messages_tenant_{short_id}_{year}w{week}

  This migration:
  1. Creates partitioned table structure
  2. Migrates existing data
  3. Swaps tables (old -> _legacy, new -> websocket_messages)
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    # Step 0: Clean up any partial state from previous failed runs
    # Since @disable_ddl_transaction is true, we need to handle idempotency
    execute """
    DO $$
    DECLARE
      is_partitioned BOOLEAN;
    BEGIN
      -- Check if websocket_messages is already partitioned
      SELECT EXISTS (
        SELECT 1 FROM pg_partitioned_table pt
        JOIN pg_class c ON pt.partrelid = c.oid
        WHERE c.relname = 'websocket_messages'
      ) INTO is_partitioned;

      IF is_partitioned THEN
        -- Already partitioned from a partial run, drop it and restore legacy
        DROP TABLE IF EXISTS websocket_messages CASCADE;
        IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'websocket_messages_legacy') THEN
          ALTER TABLE websocket_messages_legacy RENAME TO websocket_messages;
        END IF;
      END IF;

      -- Drop the intermediate partitioned table if it exists
      IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'websocket_messages_partitioned') THEN
        DROP TABLE websocket_messages_partitioned CASCADE;
      END IF;

      -- If websocket_messages doesn't exist but legacy does, restore it
      IF NOT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'websocket_messages')
         AND EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'websocket_messages_legacy') THEN
        ALTER TABLE websocket_messages_legacy RENAME TO websocket_messages;
      END IF;

      -- Clean up orphaned indexes from previous partial runs
      DROP INDEX IF EXISTS websocket_messages_unique_id_index;
      DROP INDEX IF EXISTS websocket_messages_session_tenant_index;
      DROP INDEX IF EXISTS websocket_messages_timestamp_index;
      DROP INDEX IF EXISTS websocket_messages_partitioned_unique_id_index;
      DROP INDEX IF EXISTS websocket_messages_partitioned_session_tenant_index;
      DROP INDEX IF EXISTS websocket_messages_partitioned_timestamp_index;
    END $$
    """

    # Step 1: Create new partitioned table with composite primary key
    execute """
    CREATE TABLE websocket_messages_partitioned (
      id uuid NOT NULL DEFAULT gen_random_uuid(),
      tenant_id uuid NOT NULL,
      session_id uuid NOT NULL,
      direction text NOT NULL,
      message_type text NOT NULL,
      opcode bigint NOT NULL,
      payload_size bigint DEFAULT 0,
      payload_preview text,
      payload_text text,
      payload_binary bytea,
      payload_storage_type text DEFAULT 'inline_text',
      payload_file_path text,
      is_truncated boolean DEFAULT false,
      is_masked boolean DEFAULT false,
      is_compressed boolean DEFAULT false,
      is_fragmented boolean DEFAULT false,
      timestamp timestamp without time zone NOT NULL,
      sequence_number bigint NOT NULL,
      metadata jsonb DEFAULT '{}'::jsonb,
      inserted_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      updated_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      PRIMARY KEY (id, tenant_id, timestamp)
    ) PARTITION BY LIST (tenant_id)
    """

    # Step 2: Create default partition for unmapped tenants
    execute """
    CREATE TABLE ws_messages_default PARTITION OF websocket_messages_partitioned
    DEFAULT
    """

    # Step 3: Get all tenant IDs and create partitions for each
    flush()

    # Get distinct tenant_ids from existing data
    {:ok, %{rows: tenant_rows}} =
      repo().query(
        "SELECT DISTINCT tenant_id FROM websocket_messages WHERE tenant_id IS NOT NULL"
      )

    for [tenant_id_binary] <- tenant_rows do
      {:ok, tenant_id} = Ecto.UUID.load(tenant_id_binary)
      short_id = String.slice(String.replace(tenant_id, "-", ""), 0, 8)
      tenant_partition = "ws_messages_tenant_#{short_id}"

      # Create tenant partition
      execute """
      CREATE TABLE IF NOT EXISTS #{tenant_partition}
      PARTITION OF websocket_messages_partitioned
      FOR VALUES IN ('#{tenant_id}')
      PARTITION BY RANGE (timestamp)
      """

      # Get week ranges for this tenant's data
      {:ok, %{rows: week_rows}} =
        repo().query(
          """
          SELECT DISTINCT
            EXTRACT(isoyear FROM timestamp)::int as year,
            EXTRACT(week FROM timestamp)::int as week
          FROM websocket_messages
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
    INSERT INTO websocket_messages_partitioned (
      id, tenant_id, session_id, direction, message_type, opcode,
      payload_size, payload_preview, payload_text, payload_binary,
      payload_storage_type, payload_file_path, is_truncated,
      is_masked, is_compressed, is_fragmented, timestamp,
      sequence_number, metadata, inserted_at, updated_at
    )
    SELECT
      id, tenant_id, session_id, direction, message_type, opcode,
      payload_size, payload_preview, payload_text, payload_binary,
      payload_storage_type, payload_file_path, is_truncated,
      is_masked, is_compressed, is_fragmented, timestamp,
      sequence_number, metadata, inserted_at, updated_at
    FROM websocket_messages
    """

    # Step 5: Create indexes on partitioned table
    # Note: Partitioned tables require all partition key columns in unique indexes
    execute """
    CREATE UNIQUE INDEX websocket_messages_partitioned_unique_id_index
    ON websocket_messages_partitioned (id, tenant_id, timestamp)
    """

    execute """
    CREATE INDEX websocket_messages_partitioned_session_tenant_index
    ON websocket_messages_partitioned (tenant_id, session_id)
    """

    execute """
    CREATE INDEX websocket_messages_partitioned_timestamp_index
    ON websocket_messages_partitioned (timestamp)
    """

    # Step 6: Rename tables
    execute "ALTER TABLE websocket_messages RENAME TO websocket_messages_legacy"
    execute "ALTER TABLE websocket_messages_partitioned RENAME TO websocket_messages"

    # Step 7: Rename indexes (idempotent - only rename if source exists)
    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'websocket_messages_partitioned_unique_id_index') THEN
        ALTER INDEX websocket_messages_partitioned_unique_id_index
        RENAME TO websocket_messages_unique_id_index;
      END IF;
    END $$
    """

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'websocket_messages_partitioned_session_tenant_index') THEN
        ALTER INDEX websocket_messages_partitioned_session_tenant_index
        RENAME TO websocket_messages_session_tenant_index;
      END IF;
    END $$
    """

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'websocket_messages_partitioned_timestamp_index') THEN
        ALTER INDEX websocket_messages_partitioned_timestamp_index
        RENAME TO websocket_messages_timestamp_index;
      END IF;
    END $$
    """
  end

  def down do
    # Reverse the migration

    # Check if legacy table exists
    {:ok, %{rows: [[legacy_exists]]}} =
      repo().query(
        "SELECT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'websocket_messages_legacy')"
      )

    if legacy_exists do
      # Swap tables back
      execute "DROP TABLE IF EXISTS websocket_messages CASCADE"
      execute "ALTER TABLE websocket_messages_legacy RENAME TO websocket_messages"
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

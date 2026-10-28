defmodule AlterneraProxy.Repo.Migrations.PartitionPassthroughStats do
  @moduledoc """
  Converts passthrough_stats to a partitioned table using composite (tenant_id, week) strategy.

  Partition structure:
  - Parent table: passthrough_stats (LIST partitioned by tenant_id)
  - Tenant partition: pass_stats_tenant_{short_id} (RANGE partitioned by period_start)
  - Week partition: pass_stats_tenant_{short_id}_{year}w{week}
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
      SELECT EXISTS (
        SELECT 1 FROM pg_partitioned_table pt
        JOIN pg_class c ON pt.partrelid = c.oid
        WHERE c.relname = 'passthrough_stats'
      ) INTO is_partitioned;

      IF is_partitioned THEN
        DROP TABLE IF EXISTS passthrough_stats CASCADE;
        IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'passthrough_stats_legacy') THEN
          ALTER TABLE passthrough_stats_legacy RENAME TO passthrough_stats;
        END IF;
      END IF;

      IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'passthrough_stats_partitioned') THEN
        DROP TABLE passthrough_stats_partitioned CASCADE;
      END IF;

      IF NOT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'passthrough_stats')
         AND EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'passthrough_stats_legacy') THEN
        ALTER TABLE passthrough_stats_legacy RENAME TO passthrough_stats;
      END IF;
    END $$
    """

    # Step 1: Create new partitioned table
    execute """
    CREATE TABLE passthrough_stats_partitioned (
      id uuid NOT NULL DEFAULT gen_random_uuid(),
      tenant_id uuid NOT NULL,
      period_start timestamp without time zone NOT NULL,
      period_end timestamp without time zone NOT NULL,
      stats_type character varying NOT NULL,
      host character varying NOT NULL,
      aggregation_level text NOT NULL,
      connection_count integer,
      request_count integer,
      bytes_sent bigint,
      bytes_received bigint,
      total_response_time_ms bigint,
      min_response_time_ms integer,
      max_response_time_ms integer,
      avg_response_time_ms integer,
      status_codes jsonb,
      fallback_reasons jsonb,
      last_request_at timestamp without time zone,
      last_request_host character varying,
      reason character varying,
      rate_limit_window character varying,
      inserted_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      updated_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      PRIMARY KEY (id, tenant_id, period_start)
    ) PARTITION BY LIST (tenant_id)
    """

    # Step 2: Create default partition
    execute """
    CREATE TABLE pass_stats_default PARTITION OF passthrough_stats_partitioned
    DEFAULT
    """

    # Step 3: Create tenant partitions
    flush()

    {:ok, %{rows: tenant_rows}} =
      repo().query("SELECT DISTINCT tenant_id FROM passthrough_stats WHERE tenant_id IS NOT NULL")

    for [tenant_id_binary] <- tenant_rows do
      {:ok, tenant_id} = Ecto.UUID.load(tenant_id_binary)
      short_id = String.slice(String.replace(tenant_id, "-", ""), 0, 8)
      tenant_partition = "pass_stats_tenant_#{short_id}"

      execute """
      CREATE TABLE IF NOT EXISTS #{tenant_partition}
      PARTITION OF passthrough_stats_partitioned
      FOR VALUES IN ('#{tenant_id}')
      PARTITION BY RANGE (period_start)
      """

      {:ok, %{rows: week_rows}} =
        repo().query(
          """
          SELECT DISTINCT
            EXTRACT(isoyear FROM period_start)::int as year,
            EXTRACT(week FROM period_start)::int as week
          FROM passthrough_stats
          WHERE tenant_id = $1
          ORDER BY year, week
          """,
          [tenant_id_binary]
        )

      for [year, week] <- week_rows do
        week_str = String.pad_leading("#{week}", 2, "0")
        week_partition = "#{tenant_partition}_#{year}w#{week_str}"
        week_start = week_start_date(year, week)
        week_end = Date.add(week_start, 7)

        execute """
        CREATE TABLE IF NOT EXISTS #{week_partition}
        PARTITION OF #{tenant_partition}
        FOR VALUES FROM ('#{week_start}') TO ('#{week_end}')
        """
      end
    end

    # Step 4: Copy data dynamically
    execute """
    DO $$
    DECLARE
      col_list TEXT;
      insert_sql TEXT;
    BEGIN
      SELECT string_agg(c.column_name, ', ' ORDER BY c.ordinal_position)
      INTO col_list
      FROM information_schema.columns c
      WHERE c.table_name = 'passthrough_stats'
        AND c.column_name IN (
          'id', 'tenant_id', 'period_start', 'period_end', 'stats_type', 'host',
          'aggregation_level', 'connection_count', 'request_count', 'bytes_sent',
          'bytes_received', 'total_response_time_ms', 'min_response_time_ms',
          'max_response_time_ms', 'avg_response_time_ms', 'status_codes',
          'fallback_reasons', 'last_request_at', 'last_request_host', 'reason',
          'rate_limit_window', 'inserted_at', 'updated_at'
        );

      IF col_list IS NOT NULL AND col_list != '' THEN
        insert_sql := format(
          'INSERT INTO passthrough_stats_partitioned (%s) SELECT %s FROM passthrough_stats',
          col_list, col_list
        );
        EXECUTE insert_sql;
      END IF;
    END $$
    """

    # Step 5: Create indexes
    execute "CREATE INDEX pass_stats_part_tenant_id_idx ON passthrough_stats_partitioned (tenant_id)"

    execute "CREATE INDEX pass_stats_part_period_start_idx ON passthrough_stats_partitioned (period_start)"

    execute "CREATE INDEX pass_stats_part_host_idx ON passthrough_stats_partitioned (host)"

    # Step 6: Swap tables
    execute "ALTER TABLE passthrough_stats RENAME TO passthrough_stats_legacy"
    execute "ALTER TABLE passthrough_stats_partitioned RENAME TO passthrough_stats"
  end

  def down do
    {:ok, %{rows: [[legacy_exists]]}} =
      repo().query(
        "SELECT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'passthrough_stats_legacy')"
      )

    if legacy_exists do
      execute "DROP TABLE IF EXISTS passthrough_stats CASCADE"
      execute "ALTER TABLE passthrough_stats_legacy RENAME TO passthrough_stats"
    end
  end

  defp week_start_date(year, week) do
    jan4 = Date.new!(year, 1, 4)
    day_of_week = Date.day_of_week(jan4)
    week1_monday = Date.add(jan4, 1 - day_of_week)
    Date.add(week1_monday, (week - 1) * 7)
  end
end

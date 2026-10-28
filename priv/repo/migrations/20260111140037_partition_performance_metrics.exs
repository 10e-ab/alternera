defmodule AlterneraProxy.Repo.Migrations.PartitionPerformanceMetrics do
  @moduledoc """
  Converts performance_metric_snapshots to a partitioned table using composite (tenant_id, week) strategy.

  Partition structure:
  - Parent table: performance_metric_snapshots (LIST partitioned by tenant_id)
  - Tenant partition: perf_metrics_tenant_{short_id} (RANGE partitioned by snapshot_at)
  - Week partition: perf_metrics_tenant_{short_id}_{year}w{week}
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
        WHERE c.relname = 'performance_metric_snapshots'
      ) INTO is_partitioned;

      IF is_partitioned THEN
        DROP TABLE IF EXISTS performance_metric_snapshots CASCADE;
        IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'performance_metric_snapshots_legacy') THEN
          ALTER TABLE performance_metric_snapshots_legacy RENAME TO performance_metric_snapshots;
        END IF;
      END IF;

      IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'performance_metric_snapshots_partitioned') THEN
        DROP TABLE performance_metric_snapshots_partitioned CASCADE;
      END IF;

      IF NOT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'performance_metric_snapshots')
         AND EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'performance_metric_snapshots_legacy') THEN
        ALTER TABLE performance_metric_snapshots_legacy RENAME TO performance_metric_snapshots;
      END IF;
    END $$
    """

    # Step 1: Create new partitioned table with all columns
    # Note: This table has many metric columns, we create them all
    execute """
    CREATE TABLE performance_metric_snapshots_partitioned (
      id uuid NOT NULL DEFAULT gen_random_uuid(),
      tenant_id uuid NOT NULL,
      snapshot_at timestamp without time zone NOT NULL,
      interval_seconds bigint NOT NULL,
      total_requests bigint,
      http1_requests bigint,
      http2_requests bigint,
      latency_avg double precision,
      latency_p50 double precision,
      latency_p95 double precision,
      latency_p99 double precision,
      latency_max double precision,
      latency_samples bigint,
      checkout_latency_avg double precision,
      checkout_latency_p95 double precision,
      checkout_latency_max double precision,
      checkout_latency_samples bigint,
      ssl_handshake_avg double precision,
      ssl_handshake_p95 double precision,
      ssl_handshake_max double precision,
      ssl_handshake_samples bigint,
      idle_timeouts bigint,
      connections_closed bigint,
      http2_connections_created bigint,
      http2_connections_exhausted bigint,
      http2_stream_contention bigint,
      http2_queue_waits bigint,
      http2_queue_timeouts bigint,
      http2_fallbacks bigint,
      http2_streams_refused bigint,
      http2_goaway bigint,
      db_queue_time_avg double precision,
      db_queue_time_p95 double precision,
      db_queue_time_max double precision,
      db_queue_time_samples bigint,
      overhead_auth_avg double precision,
      overhead_auth_p95 double precision,
      overhead_routing_avg double precision,
      overhead_routing_p95 double precision,
      overhead_request_prep_avg double precision,
      overhead_request_prep_p95 double precision,
      overhead_connect_setup_avg double precision,
      overhead_connect_setup_p95 double precision,
      overhead_broadcast_avg double precision,
      overhead_broadcast_p95 double precision,
      overhead_resp_proc_avg double precision,
      overhead_resp_proc_p95 double precision,
      overhead_response_send_avg double precision,
      overhead_response_send_p95 double precision,
      overhead_test_matching_avg double precision,
      overhead_test_matching_p95 double precision,
      total_overhead_avg double precision,
      total_overhead_p95 double precision,
      total_overhead_max double precision,
      max_requests_per_second bigint,
      inserted_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      updated_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      PRIMARY KEY (id, tenant_id, snapshot_at)
    ) PARTITION BY LIST (tenant_id)
    """

    # Step 2: Create default partition
    execute """
    CREATE TABLE perf_metrics_default PARTITION OF performance_metric_snapshots_partitioned
    DEFAULT
    """

    # Step 3: Create tenant partitions
    flush()

    {:ok, %{rows: tenant_rows}} =
      repo().query(
        "SELECT DISTINCT tenant_id FROM performance_metric_snapshots WHERE tenant_id IS NOT NULL"
      )

    for [tenant_id_binary] <- tenant_rows do
      {:ok, tenant_id} = Ecto.UUID.load(tenant_id_binary)
      short_id = String.slice(String.replace(tenant_id, "-", ""), 0, 8)
      tenant_partition = "perf_metrics_tenant_#{short_id}"

      execute """
      CREATE TABLE IF NOT EXISTS #{tenant_partition}
      PARTITION OF performance_metric_snapshots_partitioned
      FOR VALUES IN ('#{tenant_id}')
      PARTITION BY RANGE (snapshot_at)
      """

      {:ok, %{rows: week_rows}} =
        repo().query(
          """
          SELECT DISTINCT
            EXTRACT(isoyear FROM snapshot_at)::int as year,
            EXTRACT(week FROM snapshot_at)::int as week
          FROM performance_metric_snapshots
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

    # Step 4: Copy data dynamically (handles missing columns gracefully)
    execute """
    DO $$
    DECLARE
      col_list TEXT;
      insert_sql TEXT;
    BEGIN
      SELECT string_agg(c.column_name, ', ' ORDER BY c.ordinal_position)
      INTO col_list
      FROM information_schema.columns c
      WHERE c.table_name = 'performance_metric_snapshots'
        AND c.table_schema = 'public';

      IF col_list IS NOT NULL AND col_list != '' THEN
        insert_sql := format(
          'INSERT INTO performance_metric_snapshots_partitioned (%s) SELECT %s FROM performance_metric_snapshots',
          col_list, col_list
        );
        EXECUTE insert_sql;
      END IF;
    END $$
    """

    # Step 5: Create indexes
    execute "CREATE INDEX perf_metrics_part_tenant_id_idx ON performance_metric_snapshots_partitioned (tenant_id)"

    execute "CREATE INDEX perf_metrics_part_snapshot_at_idx ON performance_metric_snapshots_partitioned (snapshot_at)"

    # Step 6: Swap tables
    execute "ALTER TABLE performance_metric_snapshots RENAME TO performance_metric_snapshots_legacy"

    execute "ALTER TABLE performance_metric_snapshots_partitioned RENAME TO performance_metric_snapshots"
  end

  def down do
    {:ok, %{rows: [[legacy_exists]]}} =
      repo().query(
        "SELECT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'performance_metric_snapshots_legacy')"
      )

    if legacy_exists do
      execute "DROP TABLE IF EXISTS performance_metric_snapshots CASCADE"

      execute "ALTER TABLE performance_metric_snapshots_legacy RENAME TO performance_metric_snapshots"
    end
  end

  defp week_start_date(year, week) do
    jan4 = Date.new!(year, 1, 4)
    day_of_week = Date.day_of_week(jan4)
    week1_monday = Date.add(jan4, 1 - day_of_week)
    Date.add(week1_monday, (week - 1) * 7)
  end
end

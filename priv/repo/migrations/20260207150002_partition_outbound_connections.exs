defmodule AlterneraProxy.Repo.Migrations.PartitionOutboundConnections do
  @moduledoc """
  Converts outbound_connections to a partitioned table using composite (tenant_id, week) strategy.

  Partition structure:
  - Parent table: outbound_connections (LIST partitioned by tenant_id)
  - Tenant partition: outbound_conn_tenant_{short_id} (RANGE partitioned by connected_at)
  - Week partition: outbound_conn_tenant_{short_id}_{year}w{week}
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
        WHERE c.relname = 'outbound_connections'
      ) INTO is_partitioned;

      IF is_partitioned THEN
        DROP TABLE IF EXISTS outbound_connections CASCADE;
        IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'outbound_connections_legacy') THEN
          ALTER TABLE outbound_connections_legacy RENAME TO outbound_connections;
        END IF;
      END IF;

      IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'outbound_connections_partitioned') THEN
        DROP TABLE outbound_connections_partitioned CASCADE;
      END IF;

      IF NOT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'outbound_connections')
         AND EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'outbound_connections_legacy') THEN
        ALTER TABLE outbound_connections_legacy RENAME TO outbound_connections;
      END IF;
    END $$
    """

    # Step 1: Create new partitioned table
    execute """
    CREATE TABLE outbound_connections_partitioned (
      id uuid NOT NULL DEFAULT gen_random_uuid(),
      pool_type text NOT NULL,
      host text NOT NULL,
      port bigint NOT NULL,
      scheme text NOT NULL,
      tls_version text,
      cipher_suite text,
      alpn_protocol text,
      server_cert_fingerprint text,
      server_cert_subject text,
      server_cert_issuer text,
      server_cert_valid_from timestamp without time zone,
      server_cert_valid_until timestamp without time zone,
      server_cert_key_type text,
      server_cert_key_size bigint,
      connected_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      disconnected_at timestamp without time zone,
      close_reason text,
      handshake_duration_us bigint,
      max_concurrent_streams bigint,
      inserted_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      updated_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      tenant_id uuid NOT NULL,
      PRIMARY KEY (id, tenant_id, connected_at)
    ) PARTITION BY LIST (tenant_id)
    """

    # Step 2: Create default partition
    execute """
    CREATE TABLE outbound_conn_default PARTITION OF outbound_connections_partitioned
    DEFAULT
    """

    # Step 3: Create tenant partitions
    flush()

    {:ok, %{rows: tenant_rows}} =
      repo().query(
        "SELECT DISTINCT tenant_id FROM outbound_connections WHERE tenant_id IS NOT NULL"
      )

    for [tenant_id_binary] <- tenant_rows do
      {:ok, tenant_id} = Ecto.UUID.load(tenant_id_binary)
      short_id = String.slice(String.replace(tenant_id, "-", ""), 0, 8)
      tenant_partition = "outbound_conn_tenant_#{short_id}"

      execute """
      CREATE TABLE IF NOT EXISTS #{tenant_partition}
      PARTITION OF outbound_connections_partitioned
      FOR VALUES IN ('#{tenant_id}')
      PARTITION BY RANGE (connected_at)
      """

      # Create default sub-partition for safety
      execute """
      CREATE TABLE IF NOT EXISTS #{tenant_partition}_default
      PARTITION OF #{tenant_partition}
      DEFAULT
      """

      {:ok, %{rows: week_rows}} =
        repo().query(
          """
          SELECT DISTINCT
            EXTRACT(isoyear FROM connected_at)::int as year,
            EXTRACT(week FROM connected_at)::int as week
          FROM outbound_connections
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

    # Step 4: Copy data
    execute """
    DO $$
    DECLARE
      col_list TEXT;
      insert_sql TEXT;
    BEGIN
      SELECT string_agg(c.column_name, ', ' ORDER BY c.ordinal_position)
      INTO col_list
      FROM information_schema.columns c
      WHERE c.table_name = 'outbound_connections'
        AND c.column_name IN (
          'id', 'pool_type', 'host', 'port', 'scheme',
          'tls_version', 'cipher_suite', 'alpn_protocol',
          'server_cert_fingerprint', 'server_cert_subject', 'server_cert_issuer',
          'server_cert_valid_from', 'server_cert_valid_until', 'server_cert_key_type',
          'server_cert_key_size', 'connected_at', 'disconnected_at', 'close_reason',
          'handshake_duration_us', 'max_concurrent_streams',
          'inserted_at', 'updated_at', 'tenant_id'
        );

      IF col_list IS NOT NULL AND col_list != '' THEN
        insert_sql := format(
          'INSERT INTO outbound_connections_partitioned (%s) SELECT %s FROM outbound_connections',
          col_list, col_list
        );
        EXECUTE insert_sql;
      END IF;
    END $$
    """

    # Step 5: Create indexes
    execute "CREATE INDEX outbound_conn_part_tenant_id_connected_at_idx ON outbound_connections_partitioned (tenant_id, connected_at)"

    execute "CREATE INDEX outbound_conn_part_host_port_idx ON outbound_connections_partitioned (host, port)"

    # Step 6: Swap tables
    execute "ALTER TABLE outbound_connections RENAME TO outbound_connections_legacy"
    execute "ALTER TABLE outbound_connections_partitioned RENAME TO outbound_connections"
  end

  def down do
    {:ok, %{rows: [[legacy_exists]]}} =
      repo().query(
        "SELECT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'outbound_connections_legacy')"
      )

    if legacy_exists do
      execute "DROP TABLE IF EXISTS outbound_connections CASCADE"
      execute "ALTER TABLE outbound_connections_legacy RENAME TO outbound_connections"
    end
  end

  defp week_start_date(year, week) do
    jan4 = Date.new!(year, 1, 4)
    day_of_week = Date.day_of_week(jan4)
    week1_monday = Date.add(jan4, 1 - day_of_week)
    Date.add(week1_monday, (week - 1) * 7)
  end
end

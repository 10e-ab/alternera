defmodule AlterneraProxy.Repo.Migrations.PartitionInboundConnections do
  @moduledoc """
  Converts inbound_connections to a partitioned table using composite (tenant_id, week) strategy.

  Partition structure:
  - Parent table: inbound_connections (LIST partitioned by tenant_id)
  - Tenant partition: inbound_conn_tenant_{short_id} (RANGE partitioned by connected_at)
  - Week partition: inbound_conn_tenant_{short_id}_{year}w{week}

  Must first drop FK constraints from certificate_errors and websocket_sessions
  that reference inbound_connections(id).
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
        WHERE c.relname = 'inbound_connections'
      ) INTO is_partitioned;

      IF is_partitioned THEN
        DROP TABLE IF EXISTS inbound_connections CASCADE;
        IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'inbound_connections_legacy') THEN
          ALTER TABLE inbound_connections_legacy RENAME TO inbound_connections;
        END IF;
      END IF;

      IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'inbound_connections_partitioned') THEN
        DROP TABLE inbound_connections_partitioned CASCADE;
      END IF;

      IF NOT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'inbound_connections')
         AND EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'inbound_connections_legacy') THEN
        ALTER TABLE inbound_connections_legacy RENAME TO inbound_connections;
      END IF;
    END $$
    """

    # Step 1: Drop FK constraints referencing inbound_connections
    # These are on partitioned parent tables, so dropping from parent cascades to all partitions
    execute """
    DO $$
    BEGIN
      IF EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'certificate_errors_inbound_connection_id_fkey'
          AND conrelid = 'certificate_errors'::regclass
      ) THEN
        ALTER TABLE certificate_errors DROP CONSTRAINT certificate_errors_inbound_connection_id_fkey;
      END IF;
    EXCEPTION WHEN undefined_table THEN
      NULL;
    END $$
    """

    execute """
    DO $$
    BEGIN
      IF EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'websocket_sessions_inbound_connection_id_fkey'
          AND conrelid = 'websocket_sessions'::regclass
      ) THEN
        ALTER TABLE websocket_sessions DROP CONSTRAINT websocket_sessions_inbound_connection_id_fkey;
      END IF;
    EXCEPTION WHEN undefined_table THEN
      NULL;
    END $$
    """

    # Step 2: Create new partitioned table
    execute """
    CREATE TABLE inbound_connections_partitioned (
      id uuid NOT NULL DEFAULT gen_random_uuid(),
      connection_id text NOT NULL,
      connection_type text NOT NULL,
      client_ip text NOT NULL,
      client_port bigint,
      target_host text,
      target_port bigint,
      tls_version text,
      cipher_suite text,
      alpn_protocol text,
      sni_hostname text,
      proxy_cert_fingerprint text,
      proxy_cert_subject text,
      proxy_cert_valid_until timestamp without time zone,
      connected_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      disconnected_at timestamp without time zone,
      close_reason text,
      handshake_duration_us bigint,
      inserted_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      updated_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      tenant_id uuid NOT NULL,
      PRIMARY KEY (id, tenant_id, connected_at)
    ) PARTITION BY LIST (tenant_id)
    """

    # Step 3: Create default partition
    execute """
    CREATE TABLE inbound_conn_default PARTITION OF inbound_connections_partitioned
    DEFAULT
    """

    # Step 4: Create tenant partitions
    flush()

    {:ok, %{rows: tenant_rows}} =
      repo().query(
        "SELECT DISTINCT tenant_id FROM inbound_connections WHERE tenant_id IS NOT NULL"
      )

    for [tenant_id_binary] <- tenant_rows do
      {:ok, tenant_id} = Ecto.UUID.load(tenant_id_binary)
      short_id = String.slice(String.replace(tenant_id, "-", ""), 0, 8)
      tenant_partition = "inbound_conn_tenant_#{short_id}"

      execute """
      CREATE TABLE IF NOT EXISTS #{tenant_partition}
      PARTITION OF inbound_connections_partitioned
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
          FROM inbound_connections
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

    # Step 5: Copy data
    execute """
    DO $$
    DECLARE
      col_list TEXT;
      insert_sql TEXT;
    BEGIN
      SELECT string_agg(c.column_name, ', ' ORDER BY c.ordinal_position)
      INTO col_list
      FROM information_schema.columns c
      WHERE c.table_name = 'inbound_connections'
        AND c.column_name IN (
          'id', 'connection_id', 'connection_type', 'client_ip', 'client_port',
          'target_host', 'target_port', 'tls_version', 'cipher_suite', 'alpn_protocol',
          'sni_hostname', 'proxy_cert_fingerprint', 'proxy_cert_subject', 'proxy_cert_valid_until',
          'connected_at', 'disconnected_at', 'close_reason', 'handshake_duration_us',
          'inserted_at', 'updated_at', 'tenant_id'
        );

      IF col_list IS NOT NULL AND col_list != '' THEN
        insert_sql := format(
          'INSERT INTO inbound_connections_partitioned (%s) SELECT %s FROM inbound_connections',
          col_list, col_list
        );
        EXECUTE insert_sql;
      END IF;
    END $$
    """

    # Step 6: Create indexes
    execute "CREATE INDEX inbound_conn_part_tenant_id_connected_at_idx ON inbound_connections_partitioned (tenant_id, connected_at)"

    execute "CREATE INDEX inbound_conn_part_connection_id_idx ON inbound_connections_partitioned (connection_id)"

    # Step 7: Swap tables
    execute "ALTER TABLE inbound_connections RENAME TO inbound_connections_legacy"
    execute "ALTER TABLE inbound_connections_partitioned RENAME TO inbound_connections"
  end

  def down do
    {:ok, %{rows: [[legacy_exists]]}} =
      repo().query(
        "SELECT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'inbound_connections_legacy')"
      )

    if legacy_exists do
      execute "DROP TABLE IF EXISTS inbound_connections CASCADE"
      execute "ALTER TABLE inbound_connections_legacy RENAME TO inbound_connections"

      # Restore FK constraints
      execute """
      DO $$
      BEGIN
        ALTER TABLE certificate_errors
          ADD CONSTRAINT certificate_errors_inbound_connection_id_fkey
          FOREIGN KEY (inbound_connection_id) REFERENCES inbound_connections(id);
      EXCEPTION WHEN duplicate_object THEN NULL;
      END $$
      """

      execute """
      DO $$
      BEGIN
        ALTER TABLE websocket_sessions
          ADD CONSTRAINT websocket_sessions_inbound_connection_id_fkey
          FOREIGN KEY (inbound_connection_id) REFERENCES inbound_connections(id);
      EXCEPTION WHEN duplicate_object THEN NULL;
      END $$
      """
    end
  end

  defp week_start_date(year, week) do
    jan4 = Date.new!(year, 1, 4)
    day_of_week = Date.day_of_week(jan4)
    week1_monday = Date.add(jan4, 1 - day_of_week)
    Date.add(week1_monday, (week - 1) * 7)
  end
end

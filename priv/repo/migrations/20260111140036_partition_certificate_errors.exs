defmodule AlterneraProxy.Repo.Migrations.PartitionCertificateErrors do
  @moduledoc """
  Converts certificate_errors to a partitioned table using composite (tenant_id, week) strategy.

  Partition structure:
  - Parent table: certificate_errors (LIST partitioned by tenant_id)
  - Tenant partition: cert_errors_tenant_{short_id} (RANGE partitioned by occurred_at)
  - Week partition: cert_errors_tenant_{short_id}_{year}w{week}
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
        WHERE c.relname = 'certificate_errors'
      ) INTO is_partitioned;

      IF is_partitioned THEN
        DROP TABLE IF EXISTS certificate_errors CASCADE;
        IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'certificate_errors_legacy') THEN
          ALTER TABLE certificate_errors_legacy RENAME TO certificate_errors;
        END IF;
      END IF;

      IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'certificate_errors_partitioned') THEN
        DROP TABLE certificate_errors_partitioned CASCADE;
      END IF;

      IF NOT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'certificate_errors')
         AND EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'certificate_errors_legacy') THEN
        ALTER TABLE certificate_errors_legacy RENAME TO certificate_errors;
      END IF;
    END $$
    """

    # Step 1: Create new partitioned table
    execute """
    CREATE TABLE certificate_errors_partitioned (
      id uuid NOT NULL DEFAULT gen_random_uuid(),
      tenant_id uuid NOT NULL,
      host text NOT NULL,
      port bigint NOT NULL,
      error_type text NOT NULL,
      error_message text NOT NULL,
      error_direction text NOT NULL,
      server_certificate_pem text,
      server_certificate_chain text[] NOT NULL DEFAULT '{}',
      http_exchange_id uuid,
      occurred_at timestamp without time zone NOT NULL,
      inserted_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      updated_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      PRIMARY KEY (id, tenant_id, occurred_at)
    ) PARTITION BY LIST (tenant_id)
    """

    # Step 2: Create default partition
    execute """
    CREATE TABLE cert_errors_default PARTITION OF certificate_errors_partitioned
    DEFAULT
    """

    # Step 3: Create tenant partitions
    flush()

    {:ok, %{rows: tenant_rows}} =
      repo().query(
        "SELECT DISTINCT tenant_id FROM certificate_errors WHERE tenant_id IS NOT NULL"
      )

    for [tenant_id_binary] <- tenant_rows do
      {:ok, tenant_id} = Ecto.UUID.load(tenant_id_binary)
      short_id = String.slice(String.replace(tenant_id, "-", ""), 0, 8)
      tenant_partition = "cert_errors_tenant_#{short_id}"

      execute """
      CREATE TABLE IF NOT EXISTS #{tenant_partition}
      PARTITION OF certificate_errors_partitioned
      FOR VALUES IN ('#{tenant_id}')
      PARTITION BY RANGE (occurred_at)
      """

      {:ok, %{rows: week_rows}} =
        repo().query(
          """
          SELECT DISTINCT
            EXTRACT(isoyear FROM occurred_at)::int as year,
            EXTRACT(week FROM occurred_at)::int as week
          FROM certificate_errors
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
      WHERE c.table_name = 'certificate_errors'
        AND c.column_name IN (
          'id', 'tenant_id', 'host', 'port', 'error_type', 'error_message',
          'error_direction', 'server_certificate_pem', 'server_certificate_chain',
          'http_exchange_id', 'occurred_at', 'inserted_at', 'updated_at'
        );

      IF col_list IS NOT NULL AND col_list != '' THEN
        insert_sql := format(
          'INSERT INTO certificate_errors_partitioned (%s) SELECT %s FROM certificate_errors',
          col_list, col_list
        );
        EXECUTE insert_sql;
      END IF;
    END $$
    """

    # Step 5: Create indexes
    execute "CREATE INDEX cert_errors_part_tenant_id_idx ON certificate_errors_partitioned (tenant_id)"

    execute "CREATE INDEX cert_errors_part_occurred_at_idx ON certificate_errors_partitioned (occurred_at)"

    execute "CREATE INDEX cert_errors_part_host_idx ON certificate_errors_partitioned (host)"

    execute "CREATE INDEX cert_errors_part_error_type_idx ON certificate_errors_partitioned (error_type)"

    # Step 6: Swap tables
    execute "ALTER TABLE certificate_errors RENAME TO certificate_errors_legacy"
    execute "ALTER TABLE certificate_errors_partitioned RENAME TO certificate_errors"
  end

  def down do
    {:ok, %{rows: [[legacy_exists]]}} =
      repo().query(
        "SELECT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'certificate_errors_legacy')"
      )

    if legacy_exists do
      execute "DROP TABLE IF EXISTS certificate_errors CASCADE"
      execute "ALTER TABLE certificate_errors_legacy RENAME TO certificate_errors"
    end
  end

  defp week_start_date(year, week) do
    jan4 = Date.new!(year, 1, 4)
    day_of_week = Date.day_of_week(jan4)
    week1_monday = Date.add(jan4, 1 - day_of_week)
    Date.add(week1_monday, (week - 1) * 7)
  end
end

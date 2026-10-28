defmodule AlterneraProxy.Repo.Migrations.SwitchTrafficTablesToNativeUuidv7 do
  @moduledoc """
  Switches all partitioned traffic tables from gen_random_uuid() to native PG18 uuidv7().

  Also replaces the custom uuid_generate_v7() and timestamp_from_uuid_v7() functions
  with PG18's built-in uuidv7() and uuid_extract_timestamp().
  """

  use Ecto.Migration

  @traffic_tables [
    "http_exchanges",
    "websocket_sessions",
    "websocket_messages",
    "rule_executions",
    "test_executions",
    "passthrough_stats",
    "certificate_errors",
    "performance_metric_snapshots",
    "inbound_connections",
    "outbound_connections"
  ]

  def up do
    # Switch all traffic parent tables from gen_random_uuid() to native uuidv7()
    # Child partitions inherit the default from the parent.
    for table <- @traffic_tables do
      execute "ALTER TABLE #{table} ALTER COLUMN id SET DEFAULT uuidv7()"
    end

    # Drop the custom PL/pgSQL functions — native PG18 equivalents are built-in:
    #   uuid_generate_v7()       -> uuidv7()
    #   timestamp_from_uuid_v7() -> uuid_extract_timestamp()
    execute "DROP FUNCTION IF EXISTS uuid_generate_v7()"
    execute "DROP FUNCTION IF EXISTS timestamp_from_uuid_v7(uuid)"
  end

  def down do
    # Restore gen_random_uuid() defaults
    for table <- @traffic_tables do
      execute "ALTER TABLE #{table} ALTER COLUMN id SET DEFAULT gen_random_uuid()"
    end

    # Recreate the custom functions
    execute """
    CREATE OR REPLACE FUNCTION uuid_generate_v7()
    RETURNS UUID
    AS $$
    DECLARE
      timestamp    TIMESTAMPTZ;
      microseconds INT;
    BEGIN
      timestamp    = clock_timestamp();
      microseconds = (cast(extract(microseconds FROM timestamp)::INT - (floor(extract(milliseconds FROM timestamp))::INT * 1000) AS DOUBLE PRECISION) * 4.096)::INT;

      RETURN encode(
        set_byte(
          set_byte(
            overlay(uuid_send(gen_random_uuid()) placing substring(int8send(floor(extract(epoch FROM timestamp) * 1000)::BIGINT) FROM 3) FROM 1 FOR 6
          ),
          6, (b'0111' || (microseconds >> 8)::bit(4))::bit(8)::int
        ),
        7, microseconds::bit(8)::int
      ),
      'hex')::UUID;
    END
    $$
    LANGUAGE PLPGSQL
    SET search_path = ''
    VOLATILE;
    """

    execute """
    CREATE OR REPLACE FUNCTION timestamp_from_uuid_v7(_uuid uuid)
    RETURNS TIMESTAMP WITHOUT TIME ZONE
    AS $$
      SELECT to_timestamp(('x0000' || substr(_uuid::TEXT, 1, 8) || substr(_uuid::TEXT, 10, 4))::BIT(64)::BIGINT::NUMERIC / 1000);
    $$
    LANGUAGE SQL
    SET search_path = ''
    IMMUTABLE PARALLEL SAFE STRICT;
    """
  end
end

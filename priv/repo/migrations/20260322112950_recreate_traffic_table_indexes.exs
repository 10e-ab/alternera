defmodule AlterneraProxy.Repo.Migrations.RecreateTrafficTableIndexes do
  @moduledoc """
  Recreates indexes on traffic tables that were dropped by the
  DROP TABLE CASCADE in the UUIDv7 repartition migration.
  """

  use Ecto.Migration

  def up do
    # websocket_sessions
    create_if_not_exists index(:websocket_sessions, [:inbound_connection_id])

    # Non-unique: partitioned tables require the partition key (id) in unique indexes,
    # but session_id lookups don't need uniqueness enforcement — just fast lookup.
    create_if_not_exists index(:websocket_sessions, [:tenant_id, :session_id])

    # websocket_messages
    create_if_not_exists index(:websocket_messages, [:session_id])
    create_if_not_exists index(:websocket_messages, [:tenant_id])

    # rule_executions
    create_if_not_exists index(:rule_executions, [:exchange_id])
    create_if_not_exists index(:rule_executions, [:request_id])

    # test_executions
    create_if_not_exists index(:test_executions, [:test_id])
    create_if_not_exists index(:test_executions, [:http_exchange_id])
    create_if_not_exists index(:test_executions, [:tenant_id])

    execute """
    CREATE INDEX IF NOT EXISTS test_executions_assertion_results_idx
    ON test_executions USING GIN (assertion_results)
    """

    execute """
    CREATE INDEX IF NOT EXISTS test_executions_matched_conditions_idx
    ON test_executions USING GIN (matched_conditions)
    """

    # certificate_errors
    create_if_not_exists index(:certificate_errors, [:http_exchange_id])
    create_if_not_exists index(:certificate_errors, [:tenant_id])
    create_if_not_exists index(:certificate_errors, [:inbound_connection_id])

    # inbound_connections
    create_if_not_exists index(:inbound_connections, [:connection_id])

    # outbound_connections
    create_if_not_exists index(:outbound_connections, [:host, :port])
  end

  def down do
    # These indexes are supporting indexes — dropping them is safe
    drop_if_exists index(:websocket_sessions, [:inbound_connection_id])

    drop_if_exists index(:websocket_sessions, [:tenant_id, :session_id])

    drop_if_exists index(:websocket_messages, [:session_id])
    drop_if_exists index(:websocket_messages, [:tenant_id])
    drop_if_exists index(:rule_executions, [:exchange_id])
    drop_if_exists index(:rule_executions, [:request_id])
    drop_if_exists index(:test_executions, [:test_id])
    drop_if_exists index(:test_executions, [:http_exchange_id])
    drop_if_exists index(:test_executions, [:tenant_id])

    execute "DROP INDEX IF EXISTS test_executions_assertion_results_idx"
    execute "DROP INDEX IF EXISTS test_executions_matched_conditions_idx"

    drop_if_exists index(:certificate_errors, [:http_exchange_id])
    drop_if_exists index(:certificate_errors, [:tenant_id])
    drop_if_exists index(:certificate_errors, [:inbound_connection_id])
    drop_if_exists index(:inbound_connections, [:connection_id])
    drop_if_exists index(:outbound_connections, [:host, :port])
  end
end

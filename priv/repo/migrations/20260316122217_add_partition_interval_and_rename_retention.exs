defmodule AlterneraProxy.Repo.Migrations.AddPartitionIntervalAndRenameRetention do
  @moduledoc """
  Adds partition_interval column and renames *_retention_weeks to *_retention.

  The retention columns are renamed because their unit now depends on the
  partition_interval: :day = days, :week = weeks, :month = months.
  Values are preserved as-is (existing tenants default to :week, so the
  numeric values remain correct).
  """

  use Ecto.Migration

  def up do
    # Add partition_interval column
    alter table(:tenants) do
      add :partition_interval, :text, null: false, default: "week"
    end

    # Rename retention columns (preserves existing data)
    rename table(:tenants), :http_exchanges_retention_weeks, to: :http_exchanges_retention
    rename table(:tenants), :websocket_sessions_retention_weeks, to: :websocket_sessions_retention
    rename table(:tenants), :rule_executions_retention_weeks, to: :rule_executions_retention
    rename table(:tenants), :test_executions_retention_weeks, to: :test_executions_retention
    rename table(:tenants), :passthrough_stats_retention_weeks, to: :passthrough_stats_retention
    rename table(:tenants), :certificate_errors_retention_weeks, to: :certificate_errors_retention

    rename table(:tenants), :performance_metrics_retention_weeks,
      to: :performance_metrics_retention

    rename table(:tenants), :inbound_connections_retention_weeks,
      to: :inbound_connections_retention

    rename table(:tenants), :outbound_connections_retention_weeks,
      to: :outbound_connections_retention
  end

  def down do
    # Reverse renames
    rename table(:tenants), :http_exchanges_retention, to: :http_exchanges_retention_weeks
    rename table(:tenants), :websocket_sessions_retention, to: :websocket_sessions_retention_weeks
    rename table(:tenants), :rule_executions_retention, to: :rule_executions_retention_weeks
    rename table(:tenants), :test_executions_retention, to: :test_executions_retention_weeks
    rename table(:tenants), :passthrough_stats_retention, to: :passthrough_stats_retention_weeks
    rename table(:tenants), :certificate_errors_retention, to: :certificate_errors_retention_weeks

    rename table(:tenants), :performance_metrics_retention,
      to: :performance_metrics_retention_weeks

    rename table(:tenants), :inbound_connections_retention,
      to: :inbound_connections_retention_weeks

    rename table(:tenants), :outbound_connections_retention,
      to: :outbound_connections_retention_weeks

    # Remove partition_interval
    alter table(:tenants) do
      remove :partition_interval
    end
  end
end

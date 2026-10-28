defmodule AlterneraProxy.Repo.Migrations.AddTestExecutionsRetentionWeeks do
  @moduledoc """
  Adds test_executions_retention_weeks column to tenants table.

  This enables partition-based retention for test_executions, consistent with
  http_exchanges, websocket_sessions, and rule_executions.
  """

  use Ecto.Migration

  def up do
    alter table(:tenants) do
      add :test_executions_retention_weeks, :integer, null: false, default: 4
    end
  end

  def down do
    alter table(:tenants) do
      remove :test_executions_retention_weeks
    end
  end
end

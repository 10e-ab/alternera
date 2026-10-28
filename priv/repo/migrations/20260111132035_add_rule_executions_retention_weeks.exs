defmodule AlterneraProxy.Repo.Migrations.AddRuleExecutionsRetentionWeeks do
  @moduledoc """
  Adds rule_executions_retention_weeks column to tenants table
  and sets default values for existing rows.
  """

  use Ecto.Migration

  def up do
    # Add the column with a default
    alter table(:tenants) do
      add :rule_executions_retention_weeks, :bigint, null: true, default: nil
    end

    # Set default value for existing rows (use http_exchanges_retention_weeks if set, else 4)
    execute """
    UPDATE tenants
    SET rule_executions_retention_weeks = COALESCE(http_exchanges_retention_weeks, 4)
    WHERE rule_executions_retention_weeks IS NULL
    """

    # Add NOT NULL constraint with default
    alter table(:tenants) do
      modify :rule_executions_retention_weeks, :bigint, null: false, default: 4
    end
  end

  def down do
    alter table(:tenants) do
      remove :rule_executions_retention_weeks
    end
  end
end

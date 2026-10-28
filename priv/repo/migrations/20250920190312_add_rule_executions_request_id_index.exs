defmodule AlterneraProxy.Repo.Migrations.AddRuleExecutionsRequestIdIndex do
  use Ecto.Migration

  def change do
    # Index for fast request_id lookups (used in response transformations)
    create index(:rule_executions, [:request_id])

    # Composite index for tenant + time range queries (for analytics)
    create index(:rule_executions, [:tenant_id, :inserted_at])

    # Index for success rate analytics
    create index(:rule_executions, [:routing_rule_id, :success])
  end
end

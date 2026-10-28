defmodule AlterneraProxy.Repo.Migrations.CreateRoutingRules do
  use Ecto.Migration

  def change do
    create table(:routing_rules, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :tenant_id, :binary_id, null: false
      add :name, :string, null: false
      add :description, :text
      add :host_pattern, :string, null: false
      add :priority, :integer, null: false, default: 100
      add :enabled, :boolean, default: true, null: false

      # Conditions stored as JSONB
      add :conditions, :map, default: %{}

      # Transformations stored as JSONB
      add :request_transformations, :map, default: %{}
      add :response_transformations, :map, default: %{}

      # Statistics
      add :hit_count, :bigint, default: 0
      add :last_used_at, :utc_datetime_usec

      # Metadata
      add :metadata, :map, default: %{}

      timestamps(type: :utc_datetime_usec)
    end

    # Index for fast tenant queries
    create index(:routing_rules, [:tenant_id])

    # Index for pattern matching
    create index(:routing_rules, [:host_pattern])

    # Composite index for tenant + enabled + priority sorting
    create index(:routing_rules, [:tenant_id, :enabled, :priority])

    # Unique constraint on tenant + name
    create unique_index(:routing_rules, [:tenant_id, :name])

    create table(:rule_executions, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :routing_rule_id, references(:routing_rules, type: :binary_id, on_delete: :delete_all),
        null: false

      add :tenant_id, :binary_id, null: false

      # Request details
      add :request_id, :string
      add :method, :string
      add :original_url, :text
      add :transformed_url, :text

      # Execution details
      add :conditions_matched, :boolean
      add :transformations_applied, :map
      add :execution_time_ms, :float

      # Result
      add :success, :boolean
      add :error_message, :text

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    # Index for querying executions by rule
    create index(:rule_executions, [:routing_rule_id])

    # Index for querying by tenant
    create index(:rule_executions, [:tenant_id])

    # Index for time-based queries
    create index(:rule_executions, [:inserted_at])

    # Composite index for rule + time queries
    create index(:rule_executions, [:routing_rule_id, :inserted_at])
  end
end

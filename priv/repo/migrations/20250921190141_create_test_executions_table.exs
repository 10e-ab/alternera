defmodule AlterneraProxy.Repo.Migrations.CreateTestExecutionsTable do
  use Ecto.Migration

  def up do
    create table(:test_executions, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("gen_random_uuid()")

      # Relationships
      add :test_id, references(:tests, type: :uuid, on_delete: :delete_all), null: false
      add :http_exchange_id, references(:http_exchanges, type: :uuid, on_delete: :nilify_all)
      add :tenant_id, references(:tenants, type: :uuid, on_delete: :delete_all), null: false

      # Match information
      # 'header' or 'conditions'
      add :match_type, :string
      # Which conditions actually matched
      add :matched_conditions, :jsonb

      # Execution details
      # 'mock' or 'assert'
      add :execution_type, :string
      # 'success', 'failure', 'error'
      add :execution_result, :string

      # For assertions
      # Array of individual assertion results
      add :assertion_results, :jsonb
      # Human-readable failure explanation
      add :failure_reason, :text

      # Performance metrics
      # Time to match test
      add :matching_duration_ms, :integer
      # Time to execute test
      add :execution_duration_ms, :integer
      # For assert type - actual response time
      add :response_time_ms, :integer

      # Request snapshot (for debugging)
      # Snapshot of key request details
      add :request_snapshot, :jsonb

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    # Indexes for performance
    create index(:test_executions, [:test_id])
    create index(:test_executions, [:http_exchange_id])
    create index(:test_executions, [:tenant_id])
    create index(:test_executions, [:execution_result])
    create index(:test_executions, [:inserted_at])

    # Composite indexes for common queries
    create index(:test_executions, [:test_id, :inserted_at])
    create index(:test_executions, [:tenant_id, :execution_result, :inserted_at])

    # GIN index for JSONB queries
    execute "CREATE INDEX test_executions_assertion_results_idx ON test_executions USING GIN (assertion_results)"

    execute "CREATE INDEX test_executions_matched_conditions_idx ON test_executions USING GIN (matched_conditions)"
  end

  def down do
    drop table(:test_executions)
  end
end

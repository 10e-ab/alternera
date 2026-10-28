defmodule AlterneraProxy.Repo.Migrations.PipelineTestRuns do
  @moduledoc """
  Stored runs of pipeline tests and their per-test results (spec 067 S4).

  Hand-written, as `pipeline_executions` and `test_executions` are:
  partitioned by list on `tenant_id` with a default partition, no foreign
  keys. `PartitionMaintenanceWorker` creates each tenant's partition (range
  on the UUIDv7 id) from `Partition.Naming`, and `PartitionCleanupWorker`
  drops old ones by `test_executions_retention`.
  """

  use Ecto.Migration

  def up do
    execute """
    CREATE TABLE pipeline_test_runs (
      id uuid DEFAULT uuidv7() NOT NULL,
      tenant_id uuid NOT NULL,
      trigger text NOT NULL,
      actor_user_id uuid,
      api_key_name text,
      schedule_id uuid,
      scope jsonb NOT NULL,
      counts jsonb DEFAULT '{}'::jsonb NOT NULL,
      started_at timestamp without time zone,
      finished_at timestamp without time zone,
      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      PRIMARY KEY (tenant_id, id)
    ) PARTITION BY LIST (tenant_id)
    """

    execute "CREATE TABLE pt_runs_default PARTITION OF pipeline_test_runs DEFAULT"

    execute """
    CREATE TABLE pipeline_test_results (
      id uuid DEFAULT uuidv7() NOT NULL,
      tenant_id uuid NOT NULL,
      run_id uuid NOT NULL,
      pipeline_test_id uuid NOT NULL,
      pipeline_id uuid NOT NULL,
      pipeline_version_id uuid,
      outcome text NOT NULL,
      detail jsonb,
      assertion_results jsonb,
      observed jsonb,
      duration_us bigint,
      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      PRIMARY KEY (tenant_id, id)
    ) PARTITION BY LIST (tenant_id)
    """

    execute "CREATE TABLE pt_results_default PARTITION OF pipeline_test_results DEFAULT"

    execute """
    CREATE INDEX pipeline_test_results_test_index
      ON pipeline_test_results (tenant_id, pipeline_test_id, id DESC)
    """

    execute """
    CREATE INDEX pipeline_test_results_pipeline_index
      ON pipeline_test_results (tenant_id, pipeline_id, id DESC)
    """

    execute """
    CREATE INDEX pipeline_test_results_run_index
      ON pipeline_test_results (tenant_id, run_id)
    """
  end

  def down do
    execute "DROP TABLE IF EXISTS pipeline_test_results CASCADE"
    execute "DROP TABLE IF EXISTS pipeline_test_runs CASCADE"
  end
end

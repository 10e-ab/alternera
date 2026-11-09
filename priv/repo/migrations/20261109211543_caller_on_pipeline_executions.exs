defmodule AlterneraProxy.Repo.Migrations.CallerOnPipelineExecutions do
  @moduledoc """
  Copies each exchange's caller onto its pipeline executions
  (`caller_key`, `caller_name`, `usage_plan_id`, as on `http_exchanges`), so
  Search can split a pipeline's executions by caller without a join. Added on
  the partitioned parent: nullable, no default, a catalogue-only change with
  no table rewrite; rows written before read NULL. No index, like the
  exchange columns.

  Written by `mix ash.codegen caller_on_pipeline_executions` for
  `Pipelines.PipelineExecution`.
  """

  use Ecto.Migration

  def up do
    alter table(:pipeline_executions) do
      add :caller_key, :text
      add :caller_name, :text
      add :usage_plan_id, :uuid
    end
  end

  def down do
    alter table(:pipeline_executions) do
      remove :usage_plan_id
      remove :caller_name
      remove :caller_key
    end
  end
end

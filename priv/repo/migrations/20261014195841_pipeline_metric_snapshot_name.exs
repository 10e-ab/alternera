defmodule AlterneraProxy.Repo.Migrations.PipelineMetricSnapshotName do
  @moduledoc """
  The pipeline's name on each `pipeline_metric_snapshots` row, as it was
  when the row was written, so the Metrics tab names a pipeline that has
  since been deleted. Nullable: rows written before this column, and rows
  of a pipeline already gone at the flush, have none.

  Generated with `mix ash.codegen pipeline_metric_snapshot_name`.
  """

  use Ecto.Migration

  def up do
    alter table(:pipeline_metric_snapshots) do
      add :pipeline_name, :text
    end
  end

  def down do
    alter table(:pipeline_metric_snapshots) do
      remove :pipeline_name
    end
  end
end

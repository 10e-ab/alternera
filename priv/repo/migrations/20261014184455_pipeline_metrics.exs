defmodule AlterneraProxy.Repo.Migrations.PipelineMetrics do
  @moduledoc """
  Pipeline metrics: what the pipelines cost each tenant per minute (eight
  defaulted columns on the partitioned `performance_metric_snapshots`, which
  the partitions inherit), and per pipeline in a plain table of its own,
  `pipeline_metric_snapshots` (`Telemetry.PipelineMetricSnapshot`).

  Generated with `mix ash.codegen pipeline_metrics`.
  """

  use Ecto.Migration

  def up do
    alter table(:performance_metric_snapshots) do
      add :pipeline_exchanges, :bigint, default: 0
      add :pipeline_match_avg, :float, default: 0.0
      add :pipeline_match_p95, :float, default: 0.0
      add :pipeline_request_avg, :float, default: 0.0
      add :pipeline_request_p95, :float, default: 0.0
      add :pipeline_response_avg, :float, default: 0.0
      add :pipeline_response_p95, :float, default: 0.0
      add :pipeline_executions_written, :bigint, default: 0
    end

    create table(:pipeline_metric_snapshots, primary_key: false) do
      add :id, :uuid, null: false, default: fragment("uuidv7()"), primary_key: true
      add :tenant_id, :uuid, null: false
      add :pipeline_id, :uuid, null: false
      add :node, :text, null: false
      add :snapshot_at, :utc_datetime_usec, null: false
      add :interval_seconds, :bigint, null: false, default: 60
      add :matched, :bigint, null: false, default: 0
      add :failed, :bigint, null: false, default: 0
      add :executions_written, :bigint, null: false, default: 0
      add :request_avg, :float, null: false, default: 0.0
      add :request_p95, :float, null: false, default: 0.0
      add :response_avg, :float, null: false, default: 0.0
      add :response_p95, :float, null: false, default: 0.0

      add :inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")

      add :updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end

    create index(:pipeline_metric_snapshots, [:tenant_id, :id])
  end

  def down do
    drop_if_exists index(:pipeline_metric_snapshots, [:tenant_id, :id])

    drop table(:pipeline_metric_snapshots)

    alter table(:performance_metric_snapshots) do
      remove :pipeline_executions_written
      remove :pipeline_response_p95
      remove :pipeline_response_avg
      remove :pipeline_request_p95
      remove :pipeline_request_avg
      remove :pipeline_match_p95
      remove :pipeline_match_avg
      remove :pipeline_exchanges
    end
  end
end

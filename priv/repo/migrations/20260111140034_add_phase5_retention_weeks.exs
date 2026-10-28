defmodule AlterneraProxy.Repo.Migrations.AddPhase5RetentionWeeks do
  @moduledoc """
  Adds retention_weeks columns for passthrough_stats, certificate_errors, and performance_metrics.
  """

  use Ecto.Migration

  def up do
    alter table(:tenants) do
      add :passthrough_stats_retention_weeks, :integer, null: false, default: 4
      add :certificate_errors_retention_weeks, :integer, null: false, default: 4
      add :performance_metrics_retention_weeks, :integer, null: false, default: 4
    end
  end

  def down do
    alter table(:tenants) do
      remove :passthrough_stats_retention_weeks
      remove :certificate_errors_retention_weeks
      remove :performance_metrics_retention_weeks
    end
  end
end

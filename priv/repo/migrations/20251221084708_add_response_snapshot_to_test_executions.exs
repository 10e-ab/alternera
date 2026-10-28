defmodule AlterneraProxy.Repo.Migrations.AddResponseSnapshotToTestExecutions do
  use Ecto.Migration

  def change do
    alter table(:test_executions) do
      add :response_snapshot, :map, default: %{}
    end
  end
end

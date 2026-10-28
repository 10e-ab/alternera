defmodule AlterneraProxy.Repo.Migrations.AddResponseTimeMsToTests do
  use Ecto.Migration

  def change do
    alter table(:tests) do
      add :response_time_ms, :integer
    end
  end
end

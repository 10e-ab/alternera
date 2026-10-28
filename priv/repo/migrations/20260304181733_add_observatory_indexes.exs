defmodule AlterneraProxy.Repo.Migrations.AddObservatoryIndexes do
  use Ecto.Migration

  def change do
    # has_active_run?(type) queries: WHERE type = ? AND status IN (pending, running)
    create index(:observatory_test_runs, [:type, :status])

    # Pagination: ORDER BY inserted_at DESC LIMIT 25
    create index(:observatory_test_runs, desc: :inserted_at)
  end
end

defmodule AlterneraProxy.Repo.Migrations.AddCompositeIndexesToTests do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    # Composite indexes for common query patterns on tests table
    # Using CONCURRENTLY to avoid locking the table during creation

    # For loading tests by tenant, sorted by priority
    create index(:tests, [:tenant_id, :priority], concurrently: true)

    # For loading enabled tests by tenant, sorted by priority
    create index(:tests, [:tenant_id, :enabled, :priority], concurrently: true)
  end
end

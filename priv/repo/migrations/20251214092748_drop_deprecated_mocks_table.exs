defmodule AlterneraProxy.Repo.Migrations.DropDeprecatedMocksTable do
  use Ecto.Migration

  def up do
    drop table(:mocks)
  end

  def down do
    # The mocks table has been replaced by the tests table.
    # This migration is not reversible as the data model has changed.
    raise "This migration cannot be reversed. The mocks table has been replaced by tests."
  end
end

defmodule AlterneraProxy.Repo.Migrations.RenameTenantsNameIndex do
  @moduledoc """
  The tenants name index was created by hand as `tenants_name_index`, while
  the resource snapshot — and AshPostgres, when it maps a unique violation
  back to the `:unique_name` identity — expect `tenants_unique_name_index`.
  A duplicate name therefore surfaced as an unknown error instead of
  "has already been taken". Renaming the index closes the gap; nothing
  else about it changes.
  """

  use Ecto.Migration

  def up do
    execute "ALTER INDEX IF EXISTS tenants_name_index RENAME TO tenants_unique_name_index"
  end

  def down do
    execute "ALTER INDEX IF EXISTS tenants_unique_name_index RENAME TO tenants_name_index"
  end
end

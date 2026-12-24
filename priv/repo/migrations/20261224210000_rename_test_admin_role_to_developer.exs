defmodule Alternera.Repo.Migrations.RenameTestAdminRoleToDeveloper do
  @moduledoc """
  The tenant role `test_admin` is called `developer`. The role is stored
  as text in two columns, a membership's (`user_tenant_memberships.role`)
  and an API key's (`api_keys.role`), and the allowed set is checked by
  the resources, not by the database, so the rows are rewritten here.

  A data change only, written by hand: no resource changes. Running it
  again changes nothing. `down` puts the old name back, for a rollback to
  code that knows only that one.
  """

  use Ecto.Migration

  @tables ["user_tenant_memberships", "api_keys"]

  def up do
    for table <- @tables do
      execute("UPDATE #{table} SET role = 'developer' WHERE role = 'test_admin'")
    end
  end

  def down do
    for table <- @tables do
      execute("UPDATE #{table} SET role = 'test_admin' WHERE role = 'developer'")
    end
  end
end

defmodule AlterneraProxy.Resources.OrphansTest do
  @moduledoc "Orphaned resource packages (spec 069, FR-016, T038)."

  # async: false — creates and drops a resources_* schema, DDL on the shared catalog.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.LogLevelHelpers
  import AlterneraProxy.TenantDeletionFixtures
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.Repo
  alias AlterneraProxy.Resources.Orphans

  # A package that left the build: its schema stays, inside the sandbox.
  setup do
    Repo.query!("CREATE SCHEMA resources_gone")
    Repo.query!("CREATE TABLE resources_gone.things (id uuid PRIMARY KEY, tenant_id uuid)")
    Repo.query!("CREATE TABLE resources_gone.schema_migrations (version bigint)")

    for _ <- 1..3 do
      Repo.query!("INSERT INTO resources_gone.things VALUES ($1, $2)", [
        Ecto.UUID.dump!(Ecto.UUID.generate()),
        Ecto.UUID.dump!(Ecto.UUID.generate())
      ])
    end

    enable_super_admin_bypass!()
    %{admin: create_user(%{is_super_admin: true})}
  end

  test "lists a resources_* schema with no registered package, with its tables and rows" do
    assert {:ok, orphans} = Orphans.list()

    assert %{schema: "resources_gone", tables: [%{name: "things", rows: 3}]} =
             Enum.find(orphans, &(&1.package_id == "gone"))

    # The registered finance package is not an orphan.
    refute Enum.any?(orphans, &(&1.package_id == "finance"))
  end

  test "a drop needs the typed package id and a super admin, and is logged", %{admin: admin} do
    assert {:error, :not_confirmed} = Orphans.drop("gone", "gon", admin)
    assert {:error, :forbidden} = Orphans.drop("gone", "gone", create_user(%{}))
    assert {:error, :not_orphaned} = Orphans.drop("finance", "finance", admin)

    raise_module_level(Orphans, :warning)

    log =
      capture_log([level: :warning], fn -> assert :ok = Orphans.drop("gone", "gone", admin) end)

    assert log =~ "Dropped the orphaned resource package gone"
    assert log =~ admin.id

    assert {:ok, orphans} = Orphans.list()
    refute Enum.any?(orphans, &(&1.package_id == "gone"))

    # The registered package is untouched.
    assert %{rows: [[_]]} = Repo.query!("SELECT count(*) FROM resources_finance.currencies")
  end
end

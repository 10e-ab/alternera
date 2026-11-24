defmodule AlterneraProxyWeb.AdminResourcePackagesTabTest do
  @moduledoc """
  The Admin page's **Resource packages** page (spec 069, T039): an orphaned
  package, its tables and rows, and the drop that needs the typed id.
  `async: false`: the orphan is a schema the test creates (DDL), as in
  `AlterneraProxy.Resources.OrphansTest`.
  """

  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TenantDeletionFixtures
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Repo

  @path "/admin?admin_tab=resource_packages"

  setup %{conn: conn} do
    enable_super_admin_bypass!()
    admin = create_user(%{is_super_admin: true})
    %{conn: log_in_user(conn, admin)}
  end

  test "says when there is no orphaned package", %{conn: conn} do
    {:ok, view, _html} = live(conn, @path)

    assert has_element?(view, "#resource-packages-empty")
    refute has_element?(view, "#orphan-finance")
  end

  test "lists an orphaned package and drops it after the typed id", %{conn: conn} do
    Repo.query!("CREATE SCHEMA resources_gone")
    Repo.query!("CREATE TABLE resources_gone.things (id uuid PRIMARY KEY, tenant_id uuid)")

    Repo.query!("INSERT INTO resources_gone.things VALUES ($1, $2)", [
      Ecto.UUID.dump!(Ecto.UUID.generate()),
      Ecto.UUID.dump!(Ecto.UUID.generate())
    ])

    {:ok, view, _html} = live(conn, @path)
    assert has_element?(view, "#orphan-gone", "things: 1 row")

    view |> element("#orphan-drop-gone") |> render_click()
    assert has_element?(view, "#resource-package-drop-modal")

    view |> form("#resource-package-drop-form", confirm: %{typed: "gon"}) |> render_submit()
    assert has_element?(view, "#resource-packages-result", "Type gone exactly")
    assert has_element?(view, "#orphan-gone")

    view |> form("#resource-package-drop-form", confirm: %{typed: "gone"}) |> render_submit()
    assert has_element?(view, "#resource-packages-result", "Dropped gone")
    refute has_element?(view, "#orphan-gone")
    assert has_element?(view, "#resource-packages-empty")

    assert %{rows: []} =
             Repo.query!(
               "SELECT 1 FROM information_schema.schemata WHERE schema_name = 'resources_gone'"
             )
  end
end

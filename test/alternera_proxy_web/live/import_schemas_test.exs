defmodule AlterneraProxyWeb.ImportSchemasTest do
  @moduledoc """
  The import page with an archive that carries registry schemas (format
  version 13): a Schemas tick on the Include row, which follows the
  pipelines' role (a schema's write needs the tenant admin role), and a
  pick list that leaves one out; Apply lands them and Results counts them.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.Archive
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Schema

  setup do
    source = create_tenant()

    {:ok, schema} =
      Schema.create(
        %{tenant_id: source.id, name: "orders/Order", body: %{"type" => "object"}},
        tenant: source.id,
        authorize?: false
      )

    {:ok, zip} = Archive.create_archive([], [], source, schemas: [schema])
    {:ok, tenant: create_tenant(), zip: zip}
  end

  defp preview(conn, tenant, role, zip) do
    conn = log_in_user(conn, MaskingFixtures.member(tenant, role))
    {:ok, view, _html} = live(conn, "/import")

    view
    |> file_input("#import-upload-form", :import_file, [
      %{name: "export.zip", content: zip, type: "application/zip"}
    ])
    |> render_upload("export.zip")

    view |> element("#import-upload-form") |> render_submit()
    view
  end

  defp names(tenant) do
    {:ok, rows} = Schema.list_for_tenant(tenant.id, authorize?: false, tenant: tenant.id)
    Enum.map(rows, & &1.name)
  end

  test "a tenant admin imports the schemas and reads the results",
       %{conn: conn, tenant: tenant, zip: zip} do
    view = preview(conn, tenant, "tenant_admin", zip)

    assert has_element?(view, "#import-include-schemas[checked]")

    view |> element("button[phx-click='apply_import']") |> render_click()

    assert has_element?(view, "#import-results-schemas", "Created: 1")
    assert names(tenant) == ["orders/Order"]
  end

  test "unticking Schemas imports none", %{conn: conn, tenant: tenant, zip: zip} do
    view = preview(conn, tenant, "tenant_admin", zip)

    render_click(view, "toggle_include", %{"group" => "schemas"})
    refute has_element?(view, "#import-include-schemas[checked]")

    view |> element("button[phx-click='apply_import']") |> render_click()

    assert names(tenant) == []
  end

  test "a test admin gets Schemas unticked and disabled", %{conn: conn, tenant: tenant, zip: zip} do
    view = preview(conn, tenant, "test_admin", zip)

    assert has_element?(view, "#import-include-schemas[disabled]")
    refute has_element?(view, "#import-include-schemas[checked]")
    assert has_element?(view, "#import-schemas-read-only-note")

    view |> element("button[phx-click='apply_import']") |> render_click()
    assert names(tenant) == []
  end

  test "a schema unticked in its pick list is left out", %{conn: conn, tenant: tenant, zip: zip} do
    view = preview(conn, tenant, "tenant_admin", zip)

    pick = "#import-schemas-pick input[phx-value-key='orders/Order']"
    assert has_element?(view, "#{pick}[checked]")

    view |> element(pick) |> render_click()

    refute has_element?(view, "#{pick}[checked]")
    assert has_element?(view, "#import-schemas-left-out", "1 schema(s) left out.")

    view |> element("button[phx-click='apply_import']") |> render_click()

    assert names(tenant) == []
  end
end

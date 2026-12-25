defmodule AlterneraWeb.ImportRecipesTest do
  @moduledoc """
  The import page with an archive that carries pipeline recipes (format
  version 8): the preview lists them with a Recipes tick on the Include
  row, which follows the pipelines' role (a recipe's write needs the
  tenant admin role); Apply lands them, and Results counts them and lists
  the ones that landed stale.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import ExUnit.CaptureLog

  alias Alternera.ExportImport.Archive
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Recipe
  alias Alternera.Pipelines.Recipes

  setup do
    source = create_tenant()

    # Past its check: on the target its test runs and fails, so it lands
    # stale, which Results lists.
    recipe =
      Recipe
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: source.id,
          title: "Archived recipe",
          description: "Travels with Export All.",
          pipeline_text: "name: archived recipe\n",
          tests_text: "- name: a test\n"
        },
        tenant: source.id,
        authorize?: false,
        private_arguments: %{checked: true}
      )
      |> Ash.create!()

    {:ok, zip} = Archive.create_archive([], [], source, recipes: [recipe])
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

  test "a tenant admin sees the recipes, imports them, and reads the results",
       %{conn: conn, tenant: tenant, zip: zip} do
    view = preview(conn, tenant, "tenant_admin", zip)

    assert has_element?(view, "#import-include-recipes[checked]")
    assert has_element?(view, "#import-recipes-pick", "Archived recipe")

    capture_log(fn -> view |> element("button[phx-click='apply_import']") |> render_click() end)

    assert has_element?(view, "#import-results-recipes", "Created: 1")
    assert has_element?(view, "#import-results-recipes-stale", "Archived recipe")
    assert {:ok, [%{slug: "archived_recipe", stale: true}]} = Recipes.list(tenant.id)
  end

  test "unticking Recipes imports none", %{conn: conn, tenant: tenant, zip: zip} do
    view = preview(conn, tenant, "tenant_admin", zip)

    render_click(view, "toggle_include", %{"group" => "recipes"})
    refute has_element?(view, "#import-include-recipes[checked]")
    refute has_element?(view, "#import-recipes-pick")

    view |> element("button[phx-click='apply_import']") |> render_click()

    assert has_element?(view, "#import-results-recipes", "Created: 0")
    assert Recipes.list(tenant.id) == {:ok, []}
  end

  test "a developer imports the recipes as a tenant admin does",
       %{conn: conn, tenant: tenant, zip: zip} do
    view = preview(conn, tenant, "developer", zip)

    assert has_element?(view, "#import-include-recipes[checked]")
    refute has_element?(view, "#import-recipes-read-only-note")

    capture_log(fn -> view |> element("button[phx-click='apply_import']") |> render_click() end)

    assert has_element?(view, "#import-results-recipes", "Created: 1")
  end

  test "a log viewer gets Recipes unticked and disabled", %{conn: conn, tenant: tenant, zip: zip} do
    view = preview(conn, tenant, "log_viewer", zip)

    assert has_element?(view, "#import-include-recipes[disabled]")
    refute has_element?(view, "#import-include-recipes[checked]")
    assert has_element?(view, "#import-recipes-read-only-note")

    view |> element("button[phx-click='apply_import']") |> render_click()
    assert Recipes.list(tenant.id) == {:ok, []}
  end
end

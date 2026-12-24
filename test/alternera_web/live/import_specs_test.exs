defmodule AlterneraWeb.ImportSpecsTest do
  @moduledoc """
  The import page with an archive that carries specs: an Include tick of
  their own, their counts in the preview and a Results card; what a spec
  links to that the tenant lacks is a warning; unticking Specs leaves
  them out of the preview and of the import.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.ExportImport.{Archive, SpecRecords}
  alias Alternera.Landscape.Systems
  alias Alternera.MaskingFixtures
  alias Alternera.Specs.Library

  setup do
    source = create_tenant()
    target = create_tenant()
    admin = MaskingFixtures.member(source, "tenant_admin")

    {:ok, spec} =
      Library.create(source.id, admin, %{name: "Sales quotations", headings: ["Accepting"]})

    {:ok, _} =
      Library.add_scenario(source.id, admin, spec.id, %{
        heading: "Accepting",
        text: "An accepted quotation becomes a sales order"
      })

    {:ok, erp} = Systems.create(source.id, admin, %{key: "erp", name: "ERP"})
    {:ok, _} = Library.link(source.id, admin, spec.id, :system, erp.id, role: "receives")

    {:ok, records} = SpecRecords.export(source.id)

    {:ok, zip} =
      Archive.create_archive([], [], source, include_settings: false, intake_records: records)

    {:ok, zip: zip, target: target, target_admin: MaskingFixtures.member(target, "tenant_admin")}
  end

  defp preview(conn, user, zip) do
    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/import")

    view
    |> file_input("#import-upload-form", :import_file, [
      %{name: "export.zip", content: zip, type: "application/zip"}
    ])
    |> render_upload("export.zip")

    view |> element("#import-upload-form") |> render_submit()
    view
  end

  defp specs(ctx) do
    {:ok, specs} = Library.list(ctx.target.id, ctx.target_admin)
    specs
  end

  test "the specs have a tick, a count, a warning for a missing link and a Results card",
       %{conn: conn} = ctx do
    view = preview(conn, ctx.target_admin, ctx.zip)

    assert has_element?(view, "#import-include-specs[checked]")
    assert has_element?(view, "#import-work-specs td[data-count='create']", "1")
    assert has_element?(view, "#import-preview-warnings", ~s(its link to the system "erp"))

    view |> element("button[phx-click='apply_import']") |> render_click()

    assert has_element?(view, "#import-results-specs", "Created: 1")
    assert has_element?(view, "#import-results-specs-warnings", ~s(its link to the system "erp"))
    refute has_element?(view, "#import-results-specs[data-failed]")

    assert [%{spec: %{name: "Sales quotations"}, participants: []}] = specs(ctx)
  end

  test "unticking Specs leaves them out of the preview and the import", %{conn: conn} = ctx do
    view = preview(conn, ctx.target_admin, ctx.zip)

    view |> element("#import-include-specs") |> render_click()
    refute has_element?(view, "#import-include-specs[checked]")
    refute has_element?(view, "#import-work-specs")
    refute has_element?(view, "#import-preview-warnings", "its link to the system")

    view |> element("button[phx-click='apply_import']") |> render_click()
    refute has_element?(view, "#import-results-specs")
    assert specs(ctx) == []
  end

  test "a member below test admin is told that the specs are left out", %{conn: conn} = ctx do
    viewer = MaskingFixtures.member(ctx.target, "log_viewer")
    view = preview(conn, viewer, ctx.zip)

    assert has_element?(view, "#import-work-specs td[data-count='create']", "0")
    assert has_element?(view, "#import-work-specs td[data-count='skip']", "1")
    assert has_element?(view, "#import-preview-warnings", "the specs are left out")
  end
end

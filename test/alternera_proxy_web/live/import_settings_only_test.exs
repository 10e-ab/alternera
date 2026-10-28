defmodule AlterneraProxyWeb.ImportSettingsOnlyTest do
  @moduledoc """
  A settings-only file previewed as "Everything is up to date" with no
  Settings checkbox, was applied on Apply anyway, and the Results view had no
  card for it: the preview totals counted tests and pipelines only.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.Exporter

  test "a settings-only file previews, offers a toggle and reports its result", %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    yaml = tenant |> Exporter.export_settings() |> Exporter.to_yaml()

    {:ok, view, _html} = live(log_in_user(conn, admin), "/import")

    upload =
      file_input(view, "#import-upload-form", :import_file, [
        %{name: "settings.yaml", content: yaml, type: "application/x-yaml"}
      ])

    render_upload(upload, "settings.yaml")
    view |> form("#import-upload-form") |> render_submit()

    html = render(view)
    refute html =~ "Everything is up to date"
    assert view |> element("#import-preview-settings") |> render() =~ ~r/>\s*1\s*</
    assert has_element?(view, "input[phx-click='toggle_include'][phx-value-group='settings']")

    view |> element("button[phx-click='apply_import']") |> render_click()

    assert view |> element("#import-results-settings") |> render() =~ ~r/Updated: [1-9]/
    assert render(view) =~ "Failed: 0"
  end
end

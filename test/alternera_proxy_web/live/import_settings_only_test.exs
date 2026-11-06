defmodule AlterneraProxyWeb.ImportSettingsOnlyTest do
  @moduledoc """
  A settings-only file previewed as "Everything is up to date" with no
  Settings checkbox, was applied on Apply anyway, and the Results view had no
  card for it: the preview totals counted tests and pipelines only.

  The Settings tile now counts the settings whose value changes, so a file
  holding the tenant's own settings reads 0 and the settings list says so;
  the toggle and the Results card stay, and Apply writes no group that
  changes nothing (Results count them as unchanged).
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

    assert view |> element("#import-preview-settings") |> render() =~ ~r/>\s*0\s*</
    assert has_element?(view, "#import-settings-same")
    assert has_element?(view, "input[phx-click='toggle_include'][phx-value-group='settings']")

    view |> element("button[phx-click='apply_import']") |> render_click()

    # The tenant's own settings change nothing: no group is written.
    assert view |> element("#import-results-settings") |> render() =~ "Updated: 0"

    assert view |> element("#import-results-settings-unchanged") |> render() =~
             ~r/Unchanged: [1-9]/

    assert render(view) =~ "Failed: 0"
  end
end

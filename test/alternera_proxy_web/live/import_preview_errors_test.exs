defmodule AlterneraProxyWeb.ImportPreviewErrorsTest do
  @moduledoc """
  The preview computed validation errors but never rendered them, so a file
  whose test had no name previewed as "Everything is up to date" and applied
  to nothing. The errors are now listed and Apply stays disabled until the
  file is fixed.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.Exporter

  test "validation errors are listed and block Apply", %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})

    yaml =
      Exporter.to_yaml(%{
        "format_version" => 1,
        "resource_type" => "test",
        "type" => "mock",
        "response" => %{"status_code" => 200}
      })

    {:ok, view, _html} = live(log_in_user(conn, admin), "/import")

    upload =
      file_input(view, "#import-upload-form", :import_file, [
        %{name: "nameless.yaml", content: yaml, type: "application/x-yaml"}
      ])

    render_upload(upload, "nameless.yaml")
    view |> form("#import-upload-form") |> render_submit()

    assert has_element?(view, "#import-preview-errors", "Test missing required field: name")
    refute render(view) =~ "Everything is up to date"
    assert has_element?(view, "button[phx-click='apply_import'][disabled]")
  end
end

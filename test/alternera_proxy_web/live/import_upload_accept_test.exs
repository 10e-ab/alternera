defmodule AlterneraProxyWeb.ImportUploadAcceptTest do
  @moduledoc """
  The upload accepted any file while the page said YAML or ZIP; the message
  for a refused type already existed but could never show. MIME does not know
  the yaml extensions, so the check runs on the file name once it is read.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  test "a file that is not YAML or ZIP is refused", %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})

    {:ok, view, _html} = live(log_in_user(conn, admin), "/import")

    upload =
      file_input(view, "#import-upload-form", :import_file, [
        %{name: "notes.txt", content: "hello", type: "text/plain"}
      ])

    render_upload(upload, "notes.txt")
    view |> form("#import-upload-form") |> render_submit()

    assert render(view) =~ "Invalid file type. Use .yaml, .yml, or .zip"
    assert has_element?(view, "#import-upload-form")
  end
end

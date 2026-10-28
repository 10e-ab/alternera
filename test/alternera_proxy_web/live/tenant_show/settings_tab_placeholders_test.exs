defmodule AlterneraProxyWeb.TenantShow.SettingsTabPlaceholdersTest do
  @moduledoc """
  The host-list placeholders were plain HTML attributes containing a literal
  backslash-n; they now carry a real line break.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "the ignored-hosts and file-storage placeholders break lines", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    view
    |> element("button[phx-click='edit_section'][phx-value-section='proxy']")
    |> render_click()

    html = render(view)
    assert html =~ "internal-api.com\n*.trusted-service.com"
    refute html =~ "internal-api.com\\n*.trusted-service.com"

    view
    |> element("button[phx-click='edit_section'][phx-value-section='file_storage']")
    |> render_click()

    html = render(view)
    assert html =~ "googleapis.com\n*.googleapis.com"
    refute html =~ "googleapis.com\\n*.googleapis.com"
  end
end

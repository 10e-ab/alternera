defmodule AlterneraProxyWeb.UserApiKeyCreateRolesTest do
  @moduledoc """
  The Generate API Key dialog offered every tenant role until the tenant
  select fired its first change event, although the browser had already
  picked the first membership. The role list now matches that tenant from
  the moment the dialog opens.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  test "a log viewer is offered only the Log Viewer role", %{conn: conn} do
    tenant = create_tenant()
    user = create_user()
    create_membership(user, tenant, "log_viewer")

    {:ok, view, _html} = live(log_in_user(conn, user), "/settings?settings_tab=api")

    view
    |> element("button[phx-click='show_create_modal']")
    |> render_click()

    assert has_element?(view, "select[name='create_api_key[role]'] option[value='log_viewer']")
    refute has_element?(view, "select[name='create_api_key[role]'] option[value='test_admin']")
    refute has_element?(view, "select[name='create_api_key[role]'] option[value='tenant_admin']")

    assert has_element?(
             view,
             "select[name='create_api_key[tenant_id]'] option[selected]",
             tenant.name
           )
  end
end

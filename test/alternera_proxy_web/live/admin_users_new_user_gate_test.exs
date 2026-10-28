defmodule AlterneraProxyWeb.AdminUsersNewUserGateTest do
  @moduledoc """
  New User was offered on a free-mode installation, where the create policy
  refuses it and the failure read as a permissions problem. The button now
  follows the multi_user feature.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    AlterneraProxy.Licensing.put_test_override(:pro, true)
    home = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: home.id})
    %{conn: log_in_user(conn, admin)}
  end

  test "the button is hidden without multi_user", %{conn: conn} do
    AlterneraProxy.Licensing.put_test_override(:features, %{
      super_admin_bypass: true,
      multi_user: false
    })

    {:ok, view, _html} = live(conn, "/admin?admin_tab=users")

    refute has_element?(view, "button[phx-click='show_create_user_modal']")
  end

  test "the button is offered with multi_user", %{conn: conn} do
    AlterneraProxy.Licensing.put_test_override(:features, %{
      super_admin_bypass: true,
      multi_user: true
    })

    {:ok, view, _html} = live(conn, "/admin?admin_tab=users")

    assert has_element?(view, "button[phx-click='show_create_user_modal']")
  end
end

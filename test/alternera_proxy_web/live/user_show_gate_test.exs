defmodule AlterneraProxyWeb.UserShowGateTest do
  @moduledoc """
  A user's page had no gate of its own: the read policy let a tenant admin
  who shares a tenant open it and then fail on every button. It now admits
  the same people as the Admin Panel, which also makes the Back to Users
  link valid unconditionally (it used to hide behind the multi_tenant
  feature).
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup do
    home = create_tenant()
    other = create_user(%{current_tenant_id: home.id})
    %{home: home, other: other}
  end

  test "a tenant admin sharing a tenant is sent away", %{conn: conn, home: home, other: other} do
    AlterneraProxy.Licensing.put_test_override(:pro, true)
    AlterneraProxy.Licensing.put_test_override(:features, %{super_admin_bypass: true})
    peer = create_user(%{current_tenant_id: home.id})

    assert {:error, {:redirect, %{to: "/", flash: flash}}} =
             live(log_in_user(conn, peer), "/users/#{other.id}")

    assert flash["error"] =~ "You must be a super admin"
  end

  test "a super admin sees Back to Users without the multi_tenant feature", %{
    conn: conn,
    home: home,
    other: other
  } do
    AlterneraProxy.Licensing.put_test_override(:pro, true)
    AlterneraProxy.Licensing.put_test_override(:features, %{super_admin_bypass: true})
    admin = create_user(%{is_super_admin: true, current_tenant_id: home.id})

    {:ok, view, _html} = live(log_in_user(conn, admin), "/users/#{other.id}")

    assert has_element?(view, "#back-to-admin", "Back to Users")
  end
end

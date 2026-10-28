defmodule AlterneraProxyWeb.UserShowRoleLabelTest do
  @moduledoc """
  The Tenant Memberships card on a user's page rendered the role atom through
  `String.capitalize`, so it read `Tenant_admin` where every other page says
  Administrator.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantDeletionFixtures, only: [enable_super_admin_bypass!: 0]

  test "membership roles use the shared labels", %{conn: conn} do
    enable_super_admin_bypass!()
    home = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: home.id})
    member = create_user(%{current_tenant_id: home.id})
    create_membership(member, create_tenant(), "log_viewer")

    {:ok, _view, html} = live(log_in_user(conn, admin), "/users/#{member.id}")

    assert html =~ "Administrator"
    assert html =~ "Log Viewer"
    refute html =~ "Tenant_admin"
    refute html =~ "Log_viewer"
  end
end

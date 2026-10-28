defmodule AlterneraProxyWeb.TenantShow.DeleteTenantTest do
  @moduledoc "The admin 'Delete Tenant' button surfaces the blocker list and deletes when clear."
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantDeletionFixtures

  alias AlterneraProxy.Accounts.Tenant

  @button "button[phx-click='delete_tenant']"

  setup %{conn: conn} do
    enable_super_admin_bypass!()
    home = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: home.id})
    %{conn: log_in_user(conn, admin), admin: admin}
  end

  test "shows what still blocks the delete", %{conn: conn} do
    tenant = create_tenant()
    seed_blocker!(:variables, tenant.id)

    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}")
    view |> element(@button) |> render_click()

    assert_push_event(view, "notification", %{type: "error", message: message})
    assert message =~ "Tenant cannot be deleted"
    assert message =~ "still enabled"
    assert message =~ "1 variable"
    refute message =~ "Bread Crumbs"
    assert {:ok, _} = Ash.get(Tenant, tenant.id, authorize?: false)
  end

  test "deletes a disabled, emptied tenant (the admin's own membership does not block) and returns to /admin",
       %{conn: conn, admin: admin} do
    tenant = create_tenant() |> disable!()
    create_membership(admin, tenant)

    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}")
    assert {:error, {:redirect, %{to: "/admin"}}} = view |> element(@button) |> render_click()
    assert {:error, _} = Ash.get(Tenant, tenant.id, authorize?: false)
  end
end

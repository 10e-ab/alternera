defmodule AlterneraProxyWeb.TenantShow.DisableTenantTest do
  @moduledoc """
  Disable Tenant flips only the tenant flag. The proxy authenticator and the
  MCP tenant plug refuse a disabled tenant on every lookup, so the tenant's
  API keys and proxy users keep their own enabled state and Enable Tenant
  restores exactly what was there before.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantDeletionFixtures, only: [enable_super_admin_bypass!: 0]

  alias AlterneraProxy.Accounts.{ApiKey, ProxyUser, Tenant}

  @button "button[phx-click='toggle_tenant_disabled']"

  setup %{conn: conn} do
    enable_super_admin_bypass!()
    home = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: home.id})
    %{conn: log_in_user(conn, admin), admin: admin}
  end

  test "disabling and re-enabling a tenant leaves its proxy users and API keys as they were",
       %{conn: conn, admin: admin} do
    tenant = create_tenant()
    active_user = create_proxy_user(tenant)
    parked_user = create_proxy_user(tenant, %{active: false})
    api_key = create_api_key(admin, tenant)

    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}")

    view |> element(@button) |> render_click()
    assert %{disabled: true} = Ash.get!(Tenant, tenant.id, authorize?: false)
    assert_state(active_user, parked_user, api_key)

    view |> element(@button) |> render_click()
    assert %{disabled: false} = Ash.get!(Tenant, tenant.id, authorize?: false)
    assert_state(active_user, parked_user, api_key)
  end

  defp assert_state(active_user, parked_user, api_key) do
    assert %{active: true} = Ash.get!(ProxyUser, active_user.id, authorize?: false)
    assert %{active: false} = Ash.get!(ProxyUser, parked_user.id, authorize?: false)
    assert %{disabled: false} = Ash.get!(ApiKey, api_key.id, authorize?: false)
  end
end

defmodule AlterneraProxyWeb.TenantShow.StorageTabCopyTest do
  @moduledoc """
  The Retention Policies intro said the cleanup worker checks all tenants
  hourly; the cron runs every three hours.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "the retention intro names the three-hour cadence", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=storage")
    html = render(view)

    assert html =~ ~r/checks all tenants every\s+three hours/
    refute html =~ "checks all tenants hourly"
  end
end

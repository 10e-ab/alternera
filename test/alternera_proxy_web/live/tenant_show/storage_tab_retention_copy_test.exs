defmodule AlterneraProxyWeb.TenantShow.StorageTabRetentionCopyTest do
  @moduledoc """
  The retention intro used to say "leave empty" to disable cleanup, but the
  tenant's retention attributes reject an empty value; 0 is the only way.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "the retention intro names 0 as the keep-forever value", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=storage")
    html = render_async(view)

    assert html =~ "Set retention to 0 to keep that data type forever"
    refute html =~ "leave empty"
  end
end

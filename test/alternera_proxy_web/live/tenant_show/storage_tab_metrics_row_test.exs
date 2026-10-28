defmodule AlterneraProxyWeb.TenantShow.StorageTabMetricsRowTest do
  @moduledoc """
  Performance metrics is partitioned per tenant and expired by retention,
  but the Database Storage table listed only the other nine tables.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp render_until(view, needle, attempts \\ 40) do
    html = render(view)

    cond do
      html =~ needle ->
        html

      attempts == 0 ->
        html

      true ->
        Process.sleep(50)
        render_until(view, needle, attempts - 1)
    end
  end

  test "the table has a Performance Metrics row", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=storage")
    render_until(view, "Rows (est.)")

    assert has_element?(view, "td", "Performance Metrics")
    assert has_element?(view, "td", "Outbound Connections")
  end
end

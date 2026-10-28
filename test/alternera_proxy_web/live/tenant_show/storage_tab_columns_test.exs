defmodule AlterneraProxyWeb.TenantShow.StorageTabColumnsTest do
  @moduledoc """
  The Storage tab's data table used to carry a "Beyond Retention" column
  whose value was hard-coded to 0; the column is gone.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # The table renders once the tab's Task has reported its pg_class
  # estimates back to the LiveView, which render_async does not track.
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

  test "the data table has no Beyond Retention column", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=storage")
    html = render_until(view, "Rows (est.)")

    assert html =~ "Rows (est.)"
    assert html =~ "Disk Size"
    refute html =~ "Beyond Retention"
  end
end

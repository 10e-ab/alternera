defmodule AlterneraProxyWeb.TenantShow.SettingsTabCopyTest do
  @moduledoc """
  Three section texts promised things the code does not do: buffer settings
  on the Storage page, a flat test tree for an empty Tests tree key, and a
  graceful pool recreation on save.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "the section texts describe what a save does", %{conn: conn, tenant: tenant} do
    {:ok, _view, html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=storage")

    assert html =~ "Body size limits"
    refute html =~ "exchange buffer settings"

    {:ok, _view, html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=display")
    assert html =~ "Label keys of the test tree; empty groups by host."
    refute html =~ "Leave empty for no grouping"

    {:ok, _view, html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=performance")
    assert html =~ "Saving recreates this tenant"
    refute html =~ "graceful pool recreation"
  end
end

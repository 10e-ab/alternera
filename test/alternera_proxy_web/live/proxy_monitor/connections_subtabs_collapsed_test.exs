defmodule AlterneraProxyWeb.ProxyMonitor.ConnectionsSubtabsCollapsedTest do
  @moduledoc """
  The Inbound / Outbound sub-tab buttons of the Connections tab used to live
  inside the filter panel's expanded branch, so collapsing the panel (a state
  the URL remembers) left the command palette as the only way to switch.
  They now render in the header whether the panel is collapsed or not.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  @tab "/monitor?monitor_tab=connections"

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})
    {:ok, conn: log_in_user(conn, user)}
  end

  test "sub-tab buttons render with the filter panel collapsed and switch", %{conn: conn} do
    {:ok, view, _html} = live(conn, @tab <> "&monitor_filters_collapsed=true")
    render_async(view, 5_000)

    assert has_element?(view, "button[phx-value-subtab='inbound']")
    assert has_element?(view, "button[phx-value-subtab='outbound']")

    view |> element("button[phx-value-subtab='outbound']") |> render_click()
    assert_patch(view)
    assert has_element?(view, "button[phx-value-subtab='outbound'].alternera-tab-active")
  end

  test "sub-tab buttons render with the filter panel expanded too", %{conn: conn} do
    {:ok, view, _html} = live(conn, @tab <> "&monitor_filters_collapsed=false")
    render_async(view, 5_000)

    assert has_element?(view, "button[phx-value-subtab='inbound']")
    assert has_element?(view, "button[phx-value-subtab='outbound']")
  end
end

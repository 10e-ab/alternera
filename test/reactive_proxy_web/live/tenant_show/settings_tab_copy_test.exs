defmodule ReactiveProxyWeb.TenantShow.SettingsTabCopyTest do
  @moduledoc """
  Three card texts promised things the code does not do: buffer settings on
  the Storage card, a flat test tree for an empty Default Organize By, and a
  graceful pool recreation on save.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "the card texts describe what a save does", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")
    html = render(view)

    assert html =~ "Configure body storage thresholds."
    refute html =~ "exchange buffer settings"

    view
    |> element("button[phx-click='edit_section'][phx-value-section='testing']")
    |> render_click()

    html = render(view)
    assert html =~ "Leave empty to group by host."
    refute html =~ "Leave empty for no grouping"

    view
    |> element("button[phx-click='edit_section'][phx-value-section='pool_tuning']")
    |> render_click()

    html = render(view)
    assert html =~ "Existing pools keep their settings"
    refute html =~ "graceful pool recreation"
  end
end

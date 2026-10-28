defmodule AlterneraProxyWeb.TenantShow.SettingsTabInputBoundsTest do
  @moduledoc """
  The rate-limit boxes and the HTTP/1.1 idle timeout advertised `min="0"`
  while the attributes refuse anything below 1 and 1000 respectively, so a 0
  passed the browser and failed on save.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "rate-limit inputs start at 1", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    view
    |> element("button[phx-click='edit_section'][phx-value-section='rate_limits']")
    |> render_click()

    for window <- ~w(second minute hour day week month), kind <- ~w(http websocket) do
      assert has_element?(
               view,
               "#edit-rate-limits-form input[name='form[rate_limit_#{kind}_per_#{window}]'][min='1']"
             )
    end
  end

  test "the HTTP/1.1 idle timeout input carries the attribute's bounds", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    view
    |> element("button[phx-click='edit_section'][phx-value-section='pool_tuning']")
    |> render_click()

    assert has_element?(
             view,
             "#edit-pool-tuning-form input[name='form[http1_idle_timeout_ms]'][min='1000'][max='300000']"
           )
  end
end

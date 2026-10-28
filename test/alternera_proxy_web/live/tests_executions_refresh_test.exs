defmodule AlterneraProxyWeb.TestsExecutionsRefreshTest do
  @moduledoc """
  Coverage for the Refresh button on the Tests -> Executions tab.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Test Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "executions tab renders a Refresh button", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tests?tests_tab=executions")

    assert has_element?(view, "#test-executions-refresh")
  end

  test "clicking Refresh reloads the executions list", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tests?tests_tab=executions")

    view
    |> element("#test-executions-refresh")
    |> render_click()

    assert has_element?(view, "#test-executions-table")
  end
end

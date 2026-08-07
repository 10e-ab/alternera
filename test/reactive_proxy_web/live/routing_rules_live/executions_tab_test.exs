defmodule ReactiveProxyWeb.RoutingRulesLive.ExecutionsTabTest do
  @moduledoc """
  Coverage for the Executions tab on the Routing Rules page:

    * Tab bar renders with Rules | Executions, Rules is the default tab.
    * `?rules_tab=executions` shows the executions view and hides the rules view.
    * Clicking the Executions tab patches `rules_tab=executions` into the URL.
    * `rules_exchange_id` deep links pre-fill the exchange filter.
    * The Refresh button (#rule-executions-refresh) reloads without crashing.
    * Old `monitor_tab=applied_rules` deep links redirect here.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ReactiveProxy.RoutingRuleFactory

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    insert_routing_rule(%{
      tenant_id: tenant.id,
      name: "R1",
      host_pattern: "a.example.com",
      priority: 10
    })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "default view shows the Rules tab with tab navigation", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/routing-rules")

    assert has_element?(view, "#rules-tabs")
    assert has_element?(view, "#rules-filter-form")
    refute has_element?(view, "#rule-executions-tab")
  end

  test "rules_tab=executions shows the executions view and hides the rules view", %{conn: conn} do
    {:ok, view, html} = live(conn, "/routing-rules?rules_tab=executions")

    assert has_element?(view, "#rule-executions-tab")
    assert has_element?(view, "#rule-executions-filter-form")
    assert has_element?(view, "#rule-executions-refresh")
    refute has_element?(view, "#rules-filter-form")
    assert html =~ "No routing rule executions to display"
  end

  test "switching to the Executions tab patches rules_tab into the URL", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/routing-rules")

    view
    |> element("#rules-tabs button[phx-value-tab='executions']")
    |> render_click()

    path = assert_patch(view)
    assert path =~ "rules_tab=executions"
    assert has_element?(view, "#rule-executions-tab")
  end

  test "switching back to the Rules tab drops rules_tab from the URL", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/routing-rules?rules_tab=executions")

    view
    |> element("#rules-tabs button[phx-value-tab='rules']")
    |> render_click()

    path = assert_patch(view)
    refute path =~ "rules_tab"
    assert has_element?(view, "#rules-filter-form")
    refute has_element?(view, "#rule-executions-tab")
  end

  test "rules_exchange_id deep link pre-fills the exchange filter", %{conn: conn} do
    exchange_id = Ecto.UUID.generate()

    {:ok, view, _html} =
      live(conn, "/routing-rules?rules_tab=executions&rules_exchange_id=#{exchange_id}")

    assert has_element?(
             view,
             "#rule-executions-filter-form input[name='rules_filters[exchange_id]'][value='#{exchange_id}']"
           )
  end

  test "Refresh button reloads the executions list", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/routing-rules?rules_tab=executions")

    view
    |> element("#rule-executions-refresh")
    |> render_click()

    assert has_element?(view, "#rule-executions-tab")
  end

  test "old monitor applied_rules deep links redirect to the executions tab", %{conn: conn} do
    exchange_id = Ecto.UUID.generate()

    assert {:error, {:live_redirect, %{to: to}}} =
             live(conn, "/monitor?monitor_tab=applied_rules&rules_exchange_id=#{exchange_id}")

    assert to =~ "/routing-rules?"
    assert to =~ "rules_tab=executions"
    assert to =~ "rules_exchange_id=#{exchange_id}"
  end

  test "the monitor no longer offers an Applied Rules tab", %{conn: conn} do
    {:ok, view, html} = live(conn, "/monitor")

    assert has_element?(view, "#monitor-tabs")
    refute html =~ "Applied Rules"
  end
end

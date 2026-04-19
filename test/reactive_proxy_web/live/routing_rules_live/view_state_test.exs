defmodule ReactiveProxyWeb.RoutingRulesLive.ViewStateTest do
  @moduledoc """
  Coverage for the Rules tree-view URL persistence:

    * Removing the last grouping pill writes `?rules_group_by=none` to the URL
      so the "no grouping" choice is distinguishable from the param being absent.

    * A bare `/routing-rules` visit applies the default grouping (host).

    * `/routing-rules?rules_group_by=none` honors the explicit choice without
      letting `maybe_set_default_group_keys` overwrite it.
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

  test "removing last group key writes rules_group_by=none to the URL", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/routing-rules")
    assert has_element?(view, "button[phx-click='remove_group_key'][phx-value-key='host']")

    view
    |> element("button[phx-click='remove_group_key'][phx-value-key='host']")
    |> render_click()

    path = assert_patch(view)
    assert path =~ "rules_group_by=none"
  end

  test "bare /routing-rules applies the default host grouping", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/routing-rules")
    assert has_element?(view, "button[phx-click='remove_group_key'][phx-value-key='host']")
  end

  test "/routing-rules?rules_group_by=none honors the no-grouping choice", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/routing-rules?rules_group_by=none")

    refute has_element?(view, "button[phx-click='remove_group_key'][phx-value-key='host']"),
           "default host grouping must not be re-applied when URL explicitly opts out"
  end

  test "/routing-rules?rules_group_by=name applies the specified grouping", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/routing-rules?rules_group_by=name")

    assert has_element?(view, "button[phx-click='remove_group_key'][phx-value-key='name']")
    refute has_element?(view, "button[phx-click='remove_group_key'][phx-value-key='host']")
  end
end

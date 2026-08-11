defmodule ReactiveProxyWeb.RoutingRulesLive.RowExpansionUrlTest do
  @moduledoc """
  Table-view row expansion on the Rules page is round-tripped through the URL
  (`rules_row_expanded`), so an expanded rule survives modals, navigation away
  and back, and reloads — the same contract the tree view already had via
  `rules_expanded`.

  The param carries only rows on the current page, so ids cannot accumulate
  from result sets the user has left behind.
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

    rule =
      insert_routing_rule(%{
        tenant_id: tenant.id,
        name: "Expandable Rule",
        host_pattern: "expand.example.com",
        priority: 10
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, rule: rule}
  end

  test "expanding a row writes its id to the URL and collapsing removes it", %{
    conn: conn,
    rule: rule
  } do
    {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

    render_click(view, "toggle_expand", %{"id" => rule.id})
    assert assert_patch(view) =~ "rules_row_expanded=#{rule.id}"

    render_click(view, "toggle_expand", %{"id" => rule.id})
    refute assert_patch(view) =~ "rules_row_expanded"
  end

  test "a reload of the patched URL brings the row back expanded", %{conn: conn, rule: rule} do
    {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

    render_click(view, "toggle_expand", %{"id" => rule.id})
    path = assert_patch(view)

    {:ok, view2, _html} = live(conn, path)

    assert has_element?(view2, "[data-row-id='#{rule.id}'][data-expanded]"),
           "expected the rule row to be expanded after a reload"
  end

  test "an id that is not in the result set is pruned", %{conn: conn, rule: rule} do
    stale_id = Ecto.UUID.generate()

    {:ok, view, _html} =
      live(conn, "/routing-rules?rules_view=table&rules_row_expanded=#{stale_id}")

    assert has_element?(view, "[data-row-id='#{rule.id}']")

    refute has_element?(view, "[data-expanded]"),
           "a stale id must not leave a row rendered as expanded"
  end
end

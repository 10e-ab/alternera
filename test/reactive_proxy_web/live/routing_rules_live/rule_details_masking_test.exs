defmodule ReactiveProxyWeb.RoutingRulesLive.RuleDetailsMaskingTest do
  @moduledoc """
  Credential-looking condition values must be masked in the expanded
  rule-details panel — for query-param conditions just like header ones.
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
        name: "Masked rule",
        host_pattern: "mask.example.com",
        priority: 10,
        conditions: [
          %{
            "type" => "query_param",
            "name" => "api_key",
            "operator" => "=",
            "value" => "querysecret123"
          },
          %{
            "type" => "header",
            "field" => "authorization",
            "operator" => "=",
            "value" => "headersecret456"
          },
          %{"type" => "query_param", "name" => "page", "operator" => "=", "value" => "2"}
        ]
      })

    {:ok, conn: log_in_user(conn, user), rule: rule}
  end

  test "sensitive query-param and header condition values are masked", %{conn: conn, rule: rule} do
    {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

    render_click(view, "toggle_expand", %{"id" => rule.id})
    html = render(view)

    assert html =~ "api_key"
    assert html =~ "•••"
    refute html =~ "querysecret123"
    refute html =~ "headersecret456"

    # Non-sensitive query params stay readable
    assert html =~ "page = 2"
  end
end

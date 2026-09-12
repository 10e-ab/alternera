defmodule ReactiveProxyWeb.RoutingRulesLive.OverrideBadgesTest do
  @moduledoc """
  The configuration-override badges on the rules list: one per stored
  override, muted with the reason when the `rule_overrides` feature is
  not licensed, and an "invalid" badge for a value the parser cannot read.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ReactiveProxy.RoutingRuleFactory

  alias ReactiveProxy.Licensing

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
        name: "Badged rule",
        host_pattern: "badges.example.com",
        priority: 10,
        metadata: %{
          "retry_policy" => "safe",
          "timeout_ms" => 3000,
          "protocol_preference" => "http2"
        }
      })

    {:ok, conn: log_in_user(conn, user), rule: rule}
  end

  test "licensed: the overrides render as coloured badges", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/routing-rules?rules_view=table")

    assert html =~ "retry: safe"
    assert html =~ "3000ms"
    assert html =~ ~s(title="Retry policy override: safe")
    assert html =~ ~s(title="Protocol override: http2")
    assert html =~ "bg-orange-100"
    refute html =~ "line-through"
    refute html =~ "not licensed"
  end

  test "unlicensed: the badges are muted with the reason", %{conn: conn} do
    Licensing.put_test_override(:features, %{rule_overrides: false})

    try do
      {:ok, _view, html} = live(conn, "/routing-rules?rules_view=table")

      assert html =~ "retry: safe"
      assert html =~ "line-through"

      assert html =~
               ~s|title="Retry policy override: safe (not applied: the rule_overrides feature is not licensed)"|

      refute html =~ "bg-orange-100"
    after
      Licensing.delete_test_override(:features)
    end
  end
end

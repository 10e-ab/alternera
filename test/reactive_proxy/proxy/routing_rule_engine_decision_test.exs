defmodule ReactiveProxy.Proxy.RoutingRuleEngineDecisionTest do
  @moduledoc """
  `RoutingRuleEngine.apply_with_decision/2` tells the forwarders whether rules
  left a request byte-for-byte forwardable (`:unchanged`) or rewrote it
  (`:transformed`). A matching rule that changes nothing must still read as
  `:unchanged` — the engine's bookkeeping fields on the result are not a
  change — yet report the rule, which the recorder turns into
  `applied_rule_ids`.

  Interpreted evaluation throughout (no compiled version is activated).
  `async: false`: the rule list and evaluation mode are cached in the
  process-wide `:routing_rules_cache` table.
  """
  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.TestHelpers
  import ReactiveProxy.RoutingRuleFactory

  alias ReactiveProxy.Proxy.RoutingRuleEngine
  alias ReactiveProxy.RoutingRules.RuleEvaluator

  setup do
    tenant = create_tenant(%{name: "Decision #{System.unique_integer([:positive])}"})

    reset = fn ->
      :ets.delete(:routing_rules_cache, {tenant.id, :rules})
      RuleEvaluator.invalidate_eval_mode_cache(tenant.id)
    end

    reset.()
    on_exit(reset)

    {:ok, tenant: tenant}
  end

  defp rule(tenant, path, transformations) do
    insert_routing_rule(%{
      tenant_id: tenant.id,
      name: "rule #{path}",
      host_pattern: "api.decision.test",
      enabled: true,
      priority: 100,
      conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => path}],
      request_transformations: transformations
    })
  end

  defp request(tenant, path) do
    %{
      method: "POST",
      path: path,
      host: "api.decision.test",
      headers: %{"host" => "api.decision.test"},
      query_string: "",
      scheme: "https",
      port: 443,
      body: "original",
      request_id: Ecto.UUID.generate(),
      tenant_id: tenant.id
    }
  end

  test "no matching rule is :unchanged with no applied rules", %{tenant: tenant} do
    rule(tenant, "/elsewhere", [])

    assert {:unchanged, tracked, []} =
             RoutingRuleEngine.apply_with_decision(request(tenant, "/orders"), tenant.id)

    assert tracked.body == "original"
    assert tracked.rule_evaluation_mode == :interpreted
  end

  test "a matching rule that transforms nothing is :unchanged but reported", %{tenant: tenant} do
    %{id: rule_id} = rule(tenant, "/orders", [])

    assert {:unchanged, tracked, [applied]} =
             RoutingRuleEngine.apply_with_decision(request(tenant, "/orders"), tenant.id)

    assert applied.id == rule_id
    assert tracked.body == "original"
  end

  test "a rule that rewrites the host is :transformed", %{tenant: tenant} do
    %{id: rule_id} =
      rule(tenant, "/orders", [
        %{"type" => "rewrite_host", "target_host" => "backend.decision.test"}
      ])

    assert {:transformed, transformed, [applied]} =
             RoutingRuleEngine.apply_with_decision(request(tenant, "/orders"), tenant.id)

    assert applied.id == rule_id
    assert transformed.host == "backend.decision.test"
  end
end

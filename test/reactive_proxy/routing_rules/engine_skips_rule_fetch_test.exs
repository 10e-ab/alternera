defmodule ReactiveProxy.RoutingRules.EngineSkipsRuleFetchTest do
  @moduledoc """
  Compiled evaluation matches against rules baked into the module, so the
  engine must not fetch the tenant's rule list for compiled requests — that
  fetch is an ETS read plus, on a miss, a DB read and a compile_rule/1 pass
  over every rule, all on the request path.

  The rule list lives in `:routing_rules_cache` under {tenant_id, :rules};
  these tests assert on whether the engine populates it.
  """

  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.TestHelpers
  import ReactiveProxy.RoutingRuleFactory

  alias ReactiveProxy.Proxy.RoutingRuleEngine
  alias ReactiveProxy.RoutingRules.{RuleEvaluator, RulesCompiler, Storage}

  setup do
    tenant = create_tenant(%{name: "Engine Fetch #{System.unique_integer([:positive])}"})

    rule =
      insert_routing_rule(%{
        tenant_id: tenant.id,
        name: "ping rule",
        host_pattern: "mule.local",
        enabled: true,
        priority: 100,
        conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/ping"}]
      })

    # Start from a clean cache so the assertions below are about this request
    :ets.delete(:routing_rules_cache, {tenant.id, :rules})
    RuleEvaluator.invalidate_eval_mode_cache(tenant.id)

    on_exit(fn ->
      :ets.delete(:routing_rules_cache, {tenant.id, :rules})
      RuleEvaluator.invalidate_eval_mode_cache(tenant.id)
    end)

    {:ok, tenant: tenant, rule: rule}
  end

  defp request(tenant_id) do
    %{
      method: "GET",
      path: "/ping",
      host: "mule.local",
      headers: %{"host" => "mule.local"},
      query_string: "",
      scheme: "https",
      port: 443,
      body: nil,
      request_id: Ecto.UUID.generate(),
      tenant_id: tenant_id
    }
  end

  defp rules_cached?(tenant_id) do
    :ets.lookup(:routing_rules_cache, {tenant_id, :rules}) != []
  end

  defp activate_compiled_version(tenant_id, rule_id) do
    rules = [
      %{
        "id" => rule_id,
        "name" => "ping rule",
        "enabled" => true,
        "priority" => 100,
        "continue" => false,
        "host_pattern" => "mule.local",
        "conditions" => [%{"type" => "path", "operator" => "starts_with", "pattern" => "/ping"}],
        "request_transformations" => [],
        "response_transformations" => []
      }
    ]

    {:ok, _} = RulesCompiler.compile_rules(tenant_id, rules, version: 1)
    {:ok, status} = Storage.record_successful_compilation(tenant_id, 1, 1_000)

    {:ok, _} =
      ReactiveProxy.RoutingRules.update_compilation_status(
        status,
        %{active_version: 1},
        actor: ReactiveProxy.SystemActor.new(),
        tenant: tenant_id
      )

    assert {:compiled, _module, 1} = RuleEvaluator.get_evaluation_mode(tenant_id)
    :ok
  end

  test "compiled evaluation does not fetch the tenant rule list", %{tenant: tenant, rule: rule} do
    activate_compiled_version(tenant.id, rule.id)
    :ets.delete(:routing_rules_cache, {tenant.id, :rules})

    {:ok, transformed, applied} = RoutingRuleEngine.apply_rules(request(tenant.id), tenant.id)

    assert transformed.rule_evaluation_mode == :compiled
    assert length(applied) == 1

    refute rules_cached?(tenant.id),
           "compiled evaluation populated the rule-list cache — it fetched rules " <>
             "it cannot use, on the request path"
  end

  test "interpreted evaluation still fetches the tenant rule list", %{tenant: tenant} do
    # No active compiled version => interpreted
    assert RuleEvaluator.get_evaluation_mode(tenant.id) == :interpreted

    {:ok, transformed, applied} = RoutingRuleEngine.apply_rules(request(tenant.id), tenant.id)

    assert transformed.rule_evaluation_mode == :interpreted
    assert length(applied) == 1

    assert rules_cached?(tenant.id),
           "interpreted evaluation needs the rule list — it must still be fetched"
  end

  describe "reported timings" do
    # The monitor's Rules badge shows the exchange's rule_evaluation_time_us,
    # so it must be the TOTAL engine cost — not the narrower window
    # RuleEvaluator measures, which used to make the badge disagree with the
    # executions view for no visible reason.

    test "the exchange carries the whole engine window", %{tenant: tenant} do
      {:ok, transformed, [applied]} =
        RoutingRuleEngine.apply_rules(request(tenant.id), tenant.id)

      total = transformed.rule_evaluation_time_us
      assert is_integer(total) and total > 0

      # Same quantity on the execution row, so the two views agree
      assert applied.execution_data.execution_time_us == total
    end

    test "the evaluation-only slice is recorded and is part of the total", %{tenant: tenant} do
      {:ok, transformed, [applied]} =
        RoutingRuleEngine.apply_rules(request(tenant.id), tenant.id)

      applied_map = applied.execution_data.transformations_applied
      evaluation = applied_map.evaluation_time_us

      assert is_integer(evaluation)
      assert evaluation <= transformed.rule_evaluation_time_us
      assert applied_map.engine_time_us == transformed.rule_evaluation_time_us
    end

    test "the evaluation mode is recorded on the execution", %{tenant: tenant, rule: rule} do
      {:ok, _t, [interpreted]} = RoutingRuleEngine.apply_rules(request(tenant.id), tenant.id)
      assert interpreted.execution_data.transformations_applied.evaluation_mode == :interpreted

      activate_compiled_version(tenant.id, rule.id)

      {:ok, _t2, [compiled]} = RoutingRuleEngine.apply_rules(request(tenant.id), tenant.id)
      applied = compiled.execution_data.transformations_applied

      assert applied.evaluation_mode == :compiled
      assert applied.compiled_rules_version == 1
    end

    test "a cascade reports the full engine time on every row, not a fraction", %{tenant: tenant} do
      insert_routing_rule(%{
        tenant_id: tenant.id,
        name: "second ping rule",
        host_pattern: "mule.local",
        enabled: true,
        priority: 50,
        continue: true,
        conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/ping"}]
      })

      :ets.delete(:routing_rules_cache, {tenant.id, :rules})

      {:ok, transformed, applied} = RoutingRuleEngine.apply_rules(request(tenant.id), tenant.id)

      assert length(applied) == 2

      # Previously each row got total/rule_count, a number matching nothing
      for rule <- applied do
        assert rule.execution_data.execution_time_us == transformed.rule_evaluation_time_us
      end
    end
  end

  test "compiled and interpreted match the same rule", %{tenant: tenant, rule: rule} do
    {:ok, _t1, interpreted_applied} = RoutingRuleEngine.apply_rules(request(tenant.id), tenant.id)

    activate_compiled_version(tenant.id, rule.id)

    {:ok, _t2, compiled_applied} = RoutingRuleEngine.apply_rules(request(tenant.id), tenant.id)

    assert Enum.map(interpreted_applied, & &1.id) == Enum.map(compiled_applied, & &1.id)
  end
end

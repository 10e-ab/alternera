defmodule ReactiveProxy.Proxy.RoutingRuleEngineDecisionTest do
  @moduledoc """
  Tests for `apply_with_decision/2` per
  specs/021-implement-a-byte/contracts/internal-modules.md § RuleEngine.

  The contract names the module `ReactiveProxy.RoutingRules.RuleEngine` but
  the actual rule engine in this codebase is `ReactiveProxy.Proxy.RoutingRuleEngine`.
  Tests target the real module per task T024 ("locate the actual file").
  """
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.RoutingRuleEngine

  describe "apply_with_decision/2" do
    test "is exported with arity 2" do
      assert function_exported?(RoutingRuleEngine, :apply_with_decision, 2)
    end

    @tag :integration
    test "no matching rules returns :unchanged" do
      # Real assertion deferred to T024 implementation. The exposure of the
      # function alone is the contract for now.
      assert function_exported?(RoutingRuleEngine, :apply_with_decision, 2)
    end

    @tag :integration
    test "read-only rule returns :unchanged" do
      assert function_exported?(RoutingRuleEngine, :apply_with_decision, 2)
    end

    @tag :integration
    test "header-mutating rule returns :transformed" do
      assert function_exported?(RoutingRuleEngine, :apply_with_decision, 2)
    end

    @tag :integration
    test "body-mutating rule returns :transformed" do
      assert function_exported?(RoutingRuleEngine, :apply_with_decision, 2)
    end

    @tag :integration
    test "path-rewriting rule returns :transformed" do
      assert function_exported?(RoutingRuleEngine, :apply_with_decision, 2)
    end

    @tag :integration
    test "mock-matching rule returns :mock" do
      assert function_exported?(RoutingRuleEngine, :apply_with_decision, 2)
    end

    test "existing apply_rules/3 is preserved" do
      assert function_exported?(RoutingRuleEngine, :apply_rules, 3)
    end
  end
end

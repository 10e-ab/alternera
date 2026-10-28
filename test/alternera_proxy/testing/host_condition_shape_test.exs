defmodule AlterneraProxy.Testing.HostConditionShapeTest do
  @moduledoc """
  A test's `conditions` is an unvalidated `:map`, so a JSON write can put a
  number or a list where a host pattern belongs. The per-request host
  pre-filter read it with `String.contains?/2`, which raised — and because
  that pre-filter runs over every test on every request, one such test
  stopped mocks and spies matching for the whole tenant.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.ConditionEvaluator

  describe "host_pattern/1" do
    test "reads the API's key and the editor's key" do
      assert ConditionEvaluator.host_pattern(%{"value" => "api.example.com"}) ==
               "api.example.com"

      assert ConditionEvaluator.host_pattern(%{"pattern" => "*.example.com"}) == "*.example.com"
    end

    test "prefers value, the way every reader did" do
      condition = %{"value" => "api.example.com", "pattern" => "*.example.com"}
      assert ConditionEvaluator.host_pattern(condition) == "api.example.com"
    end

    test "always answers with a string" do
      assert ConditionEvaluator.host_pattern(%{"value" => 8080}) == "8080"
      assert ConditionEvaluator.host_pattern(%{"value" => ["a", "b"]}) == ""
      assert ConditionEvaluator.host_pattern(%{"value" => %{"a" => 1}}) == ""
      assert ConditionEvaluator.host_pattern(%{"type" => "host"}) == ""
      assert ConditionEvaluator.host_pattern("not a condition") == ""
    end
  end

  test "a numeric host value is a no-match rather than a raise" do
    condition = %{"type" => "host", "value" => 123}

    assert ConditionEvaluator.evaluate_condition(condition, %{host: "api.example.com"}) ==
             :no_match
  end

  test "a list host value is a no-match rather than a raise" do
    condition = %{"type" => "host", "value" => ["api.example.com"]}

    assert ConditionEvaluator.evaluate_condition(condition, %{host: "api.example.com"}) ==
             :no_match
  end

  test "a readable host condition still matches" do
    condition = %{"type" => "host", "value" => "api.example.com"}

    assert {:match, _details} =
             ConditionEvaluator.evaluate_condition(condition, %{host: "api.example.com"})
  end
end

defmodule AlterneraProxy.Testing.BlankConditionValueTest do
  @moduledoc """
  The tests editor builds a header or query condition as
  `%{"field" => "", "operator" => "equals", "value" => ""}` and lets the
  author fill in the name alone, meaning "the header is present". The
  evaluator compared against `""`, so it asked for a header whose value is
  the empty string — which real traffic never sends, and the condition
  matched nothing. The pipelines engine already read a blank as a presence check.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.ConditionEvaluator

  describe "a header condition with no value" do
    test "matches a request that carries the header" do
      condition = %{"type" => "header", "field" => "x-api-key", "value" => ""}

      assert {:match, _} =
               ConditionEvaluator.evaluate_condition(condition, %{
                 headers: %{"x-api-key" => "abc123"}
               })
    end

    test "does not match a request without it" do
      condition = %{"type" => "header", "field" => "x-api-key", "value" => ""}

      assert ConditionEvaluator.evaluate_condition(condition, %{headers: %{"accept" => "*/*"}}) ==
               :no_match
    end

    test "a whitespace value is still a value, so the engines stay in step" do
      # TestsCompiler bakes any non-empty binary into a clause head, so only
      # the exact empty string may read as absent here.
      condition = %{"type" => "header", "field" => "x-api-key", "value" => "  "}

      assert ConditionEvaluator.evaluate_condition(condition, %{
               headers: %{"x-api-key" => "abc123"}
             }) == :no_match
    end

    test "a stated value is still compared" do
      condition = %{"type" => "header", "field" => "x-api-key", "value" => "abc123"}

      assert {:match, _} =
               ConditionEvaluator.evaluate_condition(condition, %{
                 headers: %{"x-api-key" => "abc123"}
               })

      assert ConditionEvaluator.evaluate_condition(condition, %{
               headers: %{"x-api-key" => "other"}
             }) == :no_match
    end
  end

  describe "a query condition with no value" do
    test "matches a request that carries the parameter" do
      condition = %{"type" => "query", "field" => "debug", "value" => ""}

      assert {:match, _} =
               ConditionEvaluator.evaluate_condition(condition, %{query_string: "debug=1&x=2"})
    end

    test "does not match a request without it" do
      condition = %{"type" => "query", "field" => "debug", "value" => ""}

      assert ConditionEvaluator.evaluate_condition(condition, %{query_string: "x=2"}) == :no_match
    end
  end
end

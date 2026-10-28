defmodule AlterneraProxy.Testing.BodyMatchTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.{BodyMatch, ConditionEvaluator}

  @body_conditions [
    %{"type" => "request_body", "operator" => "contains", "value" => ""},
    %{"type" => "request_body_json", "json_path" => "$.kind", "expected_value" => "needle"},
    %{"type" => "request_body_xml", "xpath" => "//kind", "expected_value" => "needle"}
  ]

  describe "a request whose body was not read" do
    test "fails every body condition, whatever the placeholder body holds" do
      request = BodyMatch.unavailable(%{body: ~s({"kind":"needle"})})

      for condition <- @body_conditions do
        assert ConditionEvaluator.evaluate_condition(condition, request) == :no_match
      end
    end

    test "is matched on its other conditions as usual" do
      request = BodyMatch.unavailable(%{method: "POST", body: <<>>})

      assert {:match, _} =
               ConditionEvaluator.evaluate_condition(
                 %{"type" => "method", "value" => "POST"},
                 request
               )
    end
  end

  describe "a request matched with its body assumed" do
    test "passes every body condition, and only those" do
      request = %{method: "POST", body: <<>>, body_match: :assumed}

      for condition <- @body_conditions do
        assert {:match, _} = ConditionEvaluator.evaluate_condition(condition, request)
      end

      assert ConditionEvaluator.evaluate_condition(
               %{"type" => "method", "value" => "GET"},
               request
             ) == :no_match
    end
  end

  test "a request without a marker is matched against its body" do
    [contains_empty | _] = @body_conditions

    assert {:match, _} = ConditionEvaluator.evaluate_condition(contains_empty, %{body: <<>>})

    assert ConditionEvaluator.evaluate_condition(
             %{"type" => "request_body", "operator" => "contains", "value" => "needle"},
             %{body: "haystack"}
           ) == :no_match
  end
end

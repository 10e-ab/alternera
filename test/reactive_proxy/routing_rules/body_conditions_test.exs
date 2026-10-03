defmodule ReactiveProxy.RoutingRules.BodyConditionsTest do
  @moduledoc """
  Body conditions on routing rules: how the matcher answers them with the
  body in hand, and how it answers them under the two markers a codec puts
  on a request whose body it has not read (`body_match: :assumed` /
  `:unavailable`, see `ReactiveProxy.RoutingRules.BodyMatch`).
  """

  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.RoutingRuleMatcher
  alias ReactiveProxy.RoutingRules.BodyMatch

  @contains %{"type" => "request_body", "operator" => "contains", "value" => "needle"}
  @json %{"type" => "request_body_json", "json_path" => "$.kind", "expected_value" => "needle"}
  @xml %{"type" => "request_body_xml", "xpath" => "//kind", "expected_value" => "needle"}

  defp rule(conditions), do: %{host_pattern: "*", conditions: conditions}

  defp request(attrs) do
    Map.merge(%{method: "POST", host: "api.example.com", path: "/", headers: %{}}, attrs)
  end

  describe "with the body in hand" do
    test "a text condition reads the body" do
      assert RoutingRuleMatcher.matches?(rule([@contains]), request(%{body: "a needle here"}))
      refute RoutingRuleMatcher.matches?(rule([@contains]), request(%{body: "hay"}))
    end

    test "a JSON condition reads the body" do
      assert RoutingRuleMatcher.matches?(rule([@json]), request(%{body: ~s({"kind":"needle"})}))
      refute RoutingRuleMatcher.matches?(rule([@json]), request(%{body: ~s({"kind":"hay"})}))
      refute RoutingRuleMatcher.matches?(rule([@json]), request(%{body: "not json"}))
    end

    test "an XML condition reads the body" do
      assert RoutingRuleMatcher.matches?(
               rule([@xml]),
               request(%{body: "<r><kind>needle</kind></r>"})
             )

      refute RoutingRuleMatcher.matches?(
               rule([@xml]),
               request(%{body: "<r><kind>hay</kind></r>"})
             )
    end

    test "a body regex that backtracks catastrophically does not match" do
      redos = %{"type" => "request_body", "operator" => "regex", "value" => "(a+)+$"}
      body = String.duplicate("a", 40) <> "!"

      refute RoutingRuleMatcher.matches?(rule([redos]), request(%{body: body}))

      plain = %{"type" => "request_body", "operator" => "regex", "value" => "ne+dle"}
      assert RoutingRuleMatcher.matches?(rule([plain]), request(%{body: "a needle"}))
    end

    test "negate inverts a body condition" do
      negated = Map.put(@contains, "negate", true)

      refute RoutingRuleMatcher.matches?(rule([negated]), request(%{body: "a needle"}))
      assert RoutingRuleMatcher.matches?(rule([negated]), request(%{body: "hay"}))
    end

    test "an empty body is matched as the empty string" do
      empty = %{"type" => "request_body", "operator" => "equals", "value" => ""}

      assert RoutingRuleMatcher.matches?(rule([empty]), request(%{body: <<>>}))
    end
  end

  describe "with the body assumed" do
    test "every body condition passes, negated or not" do
      request = request(%{body: <<>>, body_match: :assumed})

      for condition <- [@contains, @json, @xml] do
        assert RoutingRuleMatcher.matches?(rule([condition]), request)

        assert RoutingRuleMatcher.matches?(
                 rule([Map.put(condition, "negate", true)]),
                 request
               )
      end
    end

    test "a plain and a negated body condition can match together" do
      both = [@contains, Map.put(@json, "negate", "true")]

      assert RoutingRuleMatcher.matches?(rule(both), request(%{body: <<>>, body_match: :assumed}))
    end

    test "other conditions are still evaluated" do
      method = %{"type" => "method", "value" => "GET"}

      refute RoutingRuleMatcher.matches?(
               rule([method, @contains]),
               request(%{body: <<>>, body_match: :assumed})
             )
    end
  end

  describe "with the body unavailable" do
    test "every body condition fails, negated or not" do
      request = request(%{body: "a needle", body_match: :unavailable})

      for condition <- [@contains, @json, @xml] do
        refute RoutingRuleMatcher.matches?(rule([condition]), request)

        refute RoutingRuleMatcher.matches?(
                 rule([Map.put(condition, "negate", true)]),
                 request
               )
      end
    end

    test "a rule without body conditions is unaffected" do
      method = %{"type" => "method", "value" => "POST"}

      assert RoutingRuleMatcher.matches?(
               rule([method]),
               request(%{body: <<>>, body_match: :unavailable})
             )
    end
  end

  describe "BodyMatch.body_conditions?/1" do
    test "answers for a rule as the interpreter holds it" do
      assert BodyMatch.body_conditions?(%{conditions: [@contains]})
      refute BodyMatch.body_conditions?(%{conditions: [%{"type" => "method", "value" => "GET"}]})
      refute BodyMatch.body_conditions?(%{conditions: nil})
    end

    test "answers for a compiled rule from its payload" do
      assert BodyMatch.body_conditions?(%{id: "r", body_conditions: true})
      refute BodyMatch.body_conditions?(%{id: "r", body_conditions: false})
    end

    test "cannot answer for a rule from a module compiled before the payload carried it" do
      assert BodyMatch.body_conditions?(%{id: "r", request_transformations: []}) == :unknown
    end
  end

  describe "BodyMatch.body_needed?/2" do
    test "no fired rule reads the body: the head result stands" do
      refute BodyMatch.body_needed?([%{id: "a", body_conditions: false}], fn -> flunk() end)
      refute BodyMatch.body_needed?([], fn -> flunk() end)
    end

    test "a fired rule reads the body: the body decides" do
      assert BodyMatch.body_needed?([%{id: "a", body_conditions: true}], fn -> flunk() end)
    end

    test "an old compiled rule is settled by matching again with the body failing" do
      fired = [%{id: "a"}, %{id: "b", body_conditions: false}]

      refute BodyMatch.body_needed?(fired, fn -> ["a", "b"] end)
      assert BodyMatch.body_needed?(fired, fn -> ["b"] end)
    end
  end
end

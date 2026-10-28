defmodule AlterneraProxy.Pipelines.BodyConditionsTest do
  @moduledoc """
  Body conditions on pipelines: how the matcher answers them with the
  body in hand, and how it answers them under the two markers a codec puts
  on a request whose body it has not read (`body_match: :assumed` /
  `:unavailable`, see `AlterneraProxy.Pipelines.BodyMatch`).
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.BodyMatch

  @contains %{"type" => "request_body", "operator" => "contains", "value" => "needle"}
  @json %{"type" => "request_body_json", "json_path" => "$.kind", "expected_value" => "needle"}
  @xml %{"type" => "request_body_xml", "xpath" => "//kind", "expected_value" => "needle"}

  defp pipeline(conditions), do: %{host_pattern: "*", conditions: conditions}

  defp request(attrs) do
    Map.merge(%{method: "POST", host: "api.example.com", path: "/", headers: %{}}, attrs)
  end

  describe "with the body in hand" do
    test "a text condition reads the body" do
      assert Pipelines.Matcher.matches?(pipeline([@contains]), request(%{body: "a needle here"}))
      refute Pipelines.Matcher.matches?(pipeline([@contains]), request(%{body: "hay"}))
    end

    test "a JSON condition reads the body" do
      assert Pipelines.Matcher.matches?(
               pipeline([@json]),
               request(%{body: ~s({"kind":"needle"})})
             )

      refute Pipelines.Matcher.matches?(pipeline([@json]), request(%{body: ~s({"kind":"hay"})}))
      refute Pipelines.Matcher.matches?(pipeline([@json]), request(%{body: "not json"}))
    end

    test "an XML condition reads the body" do
      assert Pipelines.Matcher.matches?(
               pipeline([@xml]),
               request(%{body: "<r><kind>needle</kind></r>"})
             )

      refute Pipelines.Matcher.matches?(
               pipeline([@xml]),
               request(%{body: "<r><kind>hay</kind></r>"})
             )
    end

    test "a body regex that backtracks catastrophically does not match" do
      redos = %{"type" => "request_body", "operator" => "regex", "value" => "(a+)+$"}
      body = String.duplicate("a", 40) <> "!"

      refute Pipelines.Matcher.matches?(pipeline([redos]), request(%{body: body}))

      plain = %{"type" => "request_body", "operator" => "regex", "value" => "ne+dle"}
      assert Pipelines.Matcher.matches?(pipeline([plain]), request(%{body: "a needle"}))
    end

    test "negate inverts a body condition" do
      negated = Map.put(@contains, "negate", true)

      refute Pipelines.Matcher.matches?(pipeline([negated]), request(%{body: "a needle"}))
      assert Pipelines.Matcher.matches?(pipeline([negated]), request(%{body: "hay"}))
    end

    test "an empty body is matched as the empty string" do
      empty = %{"type" => "request_body", "operator" => "equals", "value" => ""}

      assert Pipelines.Matcher.matches?(pipeline([empty]), request(%{body: <<>>}))
    end
  end

  describe "with the body assumed" do
    test "every body condition passes, negated or not" do
      request = request(%{body: <<>>, body_match: :assumed})

      for condition <- [@contains, @json, @xml] do
        assert Pipelines.Matcher.matches?(pipeline([condition]), request)

        assert Pipelines.Matcher.matches?(
                 pipeline([Map.put(condition, "negate", true)]),
                 request
               )
      end
    end

    test "a plain and a negated body condition can match together" do
      both = [@contains, Map.put(@json, "negate", "true")]

      assert Pipelines.Matcher.matches?(
               pipeline(both),
               request(%{body: <<>>, body_match: :assumed})
             )
    end

    test "other conditions are still evaluated" do
      method = %{"type" => "method", "value" => "GET"}

      refute Pipelines.Matcher.matches?(
               pipeline([method, @contains]),
               request(%{body: <<>>, body_match: :assumed})
             )
    end
  end

  describe "with the body unavailable" do
    test "every body condition fails, negated or not" do
      request = request(%{body: "a needle", body_match: :unavailable})

      for condition <- [@contains, @json, @xml] do
        refute Pipelines.Matcher.matches?(pipeline([condition]), request)

        refute Pipelines.Matcher.matches?(
                 pipeline([Map.put(condition, "negate", true)]),
                 request
               )
      end
    end

    test "a pipeline without body conditions is unaffected" do
      method = %{"type" => "method", "value" => "POST"}

      assert Pipelines.Matcher.matches?(
               pipeline([method]),
               request(%{body: <<>>, body_match: :unavailable})
             )
    end
  end

  describe "BodyMatch.body_conditions?/1" do
    test "answers for a pipeline as the interpreter holds it" do
      assert BodyMatch.body_conditions?(%{conditions: [@contains]})
      refute BodyMatch.body_conditions?(%{conditions: [%{"type" => "method", "value" => "GET"}]})
      refute BodyMatch.body_conditions?(%{conditions: nil})
    end

    test "answers for a compiled pipeline from its payload" do
      assert BodyMatch.body_conditions?(%{id: "r", body_conditions: true})
      refute BodyMatch.body_conditions?(%{id: "r", body_conditions: false})
    end
  end

  describe "BodyMatch.body_needed?/1" do
    test "no fired pipeline reads the body: the head result stands" do
      refute BodyMatch.body_needed?([%{id: "a", body_conditions: false}])
      refute BodyMatch.body_needed?([])
    end

    test "a fired pipeline reads the body: the body decides" do
      assert BodyMatch.body_needed?([%{id: "a", body_conditions: true}])
    end
  end
end

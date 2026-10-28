defmodule AlterneraProxy.Testing.ConditionEvaluatorXmlSafetyTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.ConditionEvaluator
  alias AlterneraProxy.Testing.TestMatcher

  @condition %{
    "type" => "request_body_xml",
    "operator" => "xpath",
    "xpath" => "//user/@role",
    "expected_value" => "admin"
  }

  defp matches?(body),
    do: TestMatcher.matches?(%{conditions: %{"1" => @condition}}, %{method: "POST", body: body})

  test "a request body with a DOCTYPE is not parsed and does not match" do
    body = ~s(<!DOCTYPE user [<!ELEMENT user ANY>]><user role="admin"/>)

    assert {:error, _} = ConditionEvaluator.parse_xml_body(body)
    refute matches?(body)
  end

  test "a request body of unique tag names is not parsed and leaves no atoms behind" do
    names = for n <- 1..3_000, do: "cond#{System.unique_integer([:positive])}x#{n}"
    body = ~s(<user role="admin">) <> Enum.map_join(names, &"<#{&1}/>") <> "</user>"

    assert {:error, _} = ConditionEvaluator.parse_xml_body(body)
    refute matches?(body)

    for name <- [hd(names), List.last(names)] do
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end
  end

  test "an ordinary request body still matches" do
    assert matches?(~s(<user role="admin"><name>John</name></user>))
  end
end

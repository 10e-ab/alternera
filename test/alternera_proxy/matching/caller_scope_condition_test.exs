defmodule AlterneraProxy.Matching.CallerScopeConditionTest do
  @moduledoc """
  The `caller_scope` condition: holds when the token a request signed in
  with at a reverse site carries the scope (`auth_info.scopes`, from
  `Proxy.JwtSignIn`), and the stored form it must take.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Matching
  alias AlterneraProxy.Matching.Conditions
  alias AlterneraProxy.Pipelines.Condition

  defp request(scopes), do: %{auth_info: %{method: :jwt, subject: "svc", scopes: scopes}}

  test "the caller's scopes are auth_info's, none without them" do
    assert Matching.request_caller_scopes(request(["a", "b"])) == ["a", "b"]
    assert Matching.request_caller_scopes(%{auth_info: %{proxy_user_id: "u"}}) == []
    assert Matching.request_caller_scopes(%{}) == []
  end

  test "holds when the caller carries the scope, case included" do
    condition = %{"type" => "caller_scope", "value" => "orders:write"}

    assert {:match, %{caller_scope: %{expected: "orders:write", actual: ["x", "orders:write"]}}} =
             Conditions.evaluate(condition, request(["x", "orders:write"]))

    assert :no_match = Conditions.evaluate(condition, request(["orders:read"]))
    assert :no_match = Conditions.evaluate(condition, request(["Orders:Write"]))
    assert :no_match = Conditions.evaluate(condition, %{auth_info: %{proxy_user_id: "u"}})
    assert :no_match = Conditions.evaluate(condition, %{})
  end

  test "negated, holds when the caller does not carry the scope" do
    condition = %{"type" => "caller_scope", "value" => "orders:write", "negate" => true}

    assert :no_match = Conditions.evaluate(condition, request(["orders:write"]))
    assert {:match, _} = Conditions.evaluate(condition, request([]))
    assert {:match, _} = Conditions.evaluate(condition, %{})
  end

  test "a blank value matches nothing" do
    assert :no_match =
             Conditions.evaluate(%{"type" => "caller_scope", "value" => ""}, request([""]))
  end

  test "a stored condition must name one scope" do
    for good <- ["orders:write", "https://api.example.com/read", "A.b-c_d", "!#[]~"] do
      changeset = Condition.changeset(%Condition{}, %{"type" => "caller_scope", "value" => good})
      assert changeset.valid?, "expected #{inspect(good)} to be accepted"
    end

    for bad <- ["", "a b", ~s(a"b), "a\\b", String.duplicate("a", 129)] do
      changeset = Condition.changeset(%Condition{}, %{"type" => "caller_scope", "value" => bad})
      refute changeset.valid?, "expected #{inspect(bad)} to be refused"
    end

    refused =
      Condition.changeset(%Condition{}, %{
        "type" => "caller_scope",
        "value" => "a",
        "operator" => "contains"
      })

    refute refused.valid?
  end
end

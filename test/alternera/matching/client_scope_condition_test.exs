defmodule Alternera.Matching.ClientScopeConditionTest do
  @moduledoc """
  The `client_scope` condition: holds when the token a request signed in
  with at a reverse site carries the scope (`auth_info.scopes`, from
  `Proxy.JwtSignIn`), and the stored form it must take.
  """
  use ExUnit.Case, async: true

  alias Alternera.Matching
  alias Alternera.Matching.Conditions
  alias Alternera.Pipelines.Condition

  defp request(scopes), do: %{auth_info: %{method: :jwt, subject: "svc", scopes: scopes}}

  test "the client's scopes are auth_info's, none without them" do
    assert Matching.request_client_scopes(request(["a", "b"])) == ["a", "b"]
    assert Matching.request_client_scopes(%{auth_info: %{client_id: "u"}}) == []
    assert Matching.request_client_scopes(%{}) == []
  end

  test "holds when the client carries the scope, case included" do
    condition = %{"type" => "client_scope", "value" => "orders:write"}

    assert {:match, %{client_scope: %{expected: "orders:write", actual: ["x", "orders:write"]}}} =
             Conditions.evaluate(condition, request(["x", "orders:write"]))

    assert :no_match = Conditions.evaluate(condition, request(["orders:read"]))
    assert :no_match = Conditions.evaluate(condition, request(["Orders:Write"]))
    assert :no_match = Conditions.evaluate(condition, %{auth_info: %{client_id: "u"}})
    assert :no_match = Conditions.evaluate(condition, %{})
  end

  test "negated, holds when the client does not carry the scope" do
    condition = %{"type" => "client_scope", "value" => "orders:write", "negate" => true}

    assert :no_match = Conditions.evaluate(condition, request(["orders:write"]))
    assert {:match, _} = Conditions.evaluate(condition, request([]))
    assert {:match, _} = Conditions.evaluate(condition, %{})
  end

  test "a blank value matches nothing" do
    assert :no_match =
             Conditions.evaluate(%{"type" => "client_scope", "value" => ""}, request([""]))
  end

  test "a stored condition must name one scope" do
    for good <- ["orders:write", "https://api.example.com/read", "A.b-c_d", "!#[]~"] do
      changeset = Condition.changeset(%Condition{}, %{"type" => "client_scope", "value" => good})
      assert changeset.valid?, "expected #{inspect(good)} to be accepted"
    end

    for bad <- ["", "a b", ~s(a"b), "a\\b", String.duplicate("a", 129)] do
      changeset = Condition.changeset(%Condition{}, %{"type" => "client_scope", "value" => bad})
      refute changeset.valid?, "expected #{inspect(bad)} to be refused"
    end

    refused =
      Condition.changeset(%Condition{}, %{
        "type" => "client_scope",
        "value" => "a",
        "operator" => "contains"
      })

    refute refused.valid?
  end
end

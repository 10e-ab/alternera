defmodule Alternera.Matching.SecretConditionDetailsTest do
  @moduledoc """
  What a matched condition compared is kept with the test's execution
  (`matched_conditions`). A condition that compares with a secret variable
  matches as before and records the reference in place of the value.
  """
  use ExUnit.Case, async: true

  alias Alternera.Matching

  @secret "erp-t0ken-9f3a7c21"
  @variables %{"ERP_TOKEN" => @secret, "REGION" => "eu-north"}

  defp request(headers \\ %{}) do
    %{
      method: "GET",
      host: "api.example.com",
      path: "/orders",
      scheme: "https",
      port: 443,
      query_string: "token=#{@secret}",
      headers: Map.merge(%{"host" => "api.example.com", "x-region" => "eu-north"}, headers)
    }
  end

  defp dump(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  defp header(operator, name, value),
    do: %{"type" => "header", "name" => name, "operator" => operator, "value" => value}

  test "an `exists` condition does not record the secret its value names" do
    # The value is not compared: the condition matches every request with
    # the header, and what it "expected" was recorded as it was substituted.
    conditions = [header("exists", "host", "{{ERP_TOKEN}}")]

    assert {:match, details} =
             Matching.evaluate_with_details(conditions, request(), @variables, ["ERP_TOKEN"])

    refute dump(details) =~ @secret
    assert details.header.expected == "{{ERP_TOKEN}}"
    assert details.header.name == "host"
  end

  test "a condition that equals the secret matches, and records neither side" do
    conditions = [
      header("equals", "authorization", "Bearer {{ERP_TOKEN}}"),
      %{"type" => "query", "name" => "token", "operator" => "equals", "value" => "{{ERP_TOKEN}}"}
    ]

    assert {:match, details} =
             Matching.evaluate_with_details(
               conditions,
               request(%{"authorization" => "Bearer " <> @secret}),
               @variables,
               ["ERP_TOKEN"]
             )

    refute dump(details) =~ @secret
    assert details.header.expected == "Bearer {{ERP_TOKEN}}"
    assert details.query.expected == "{{ERP_TOKEN}}"
  end

  test "it still does not match a request without the secret" do
    conditions = [header("equals", "authorization", "{{ERP_TOKEN}}")]

    assert {:no_match, _details} =
             Matching.evaluate_with_details(conditions, request(), @variables, ["ERP_TOKEN"])
  end

  test "a plain variable's value is recorded as before" do
    conditions = [header("equals", "x-region", "{{REGION}}")]

    assert {:match, %{header: %{expected: "eu-north", actual: "eu-north"}}} =
             Matching.evaluate_with_details(conditions, request(), @variables, ["ERP_TOKEN"])

    assert {:match, %{header: %{expected: "eu-north"}}} =
             Matching.evaluate_with_details(conditions, request(), @variables)
  end
end

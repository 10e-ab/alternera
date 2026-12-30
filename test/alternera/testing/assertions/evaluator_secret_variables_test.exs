defmodule Alternera.Testing.Assertions.EvaluatorSecretVariablesTest do
  @moduledoc """
  An assertion may compare with a secret variable (`{{NAME}}`). Its result
  goes to the client (`alternera-test-failure-reason`), the execution row,
  the Tests pages and the log, so it says the reference and never the
  value, whether the assertion passed or failed.
  """
  use ExUnit.Case, async: true

  alias Alternera.Testing.Assertions.Evaluator

  @secret "erp-t0ken-9f3a7c21"
  @variables %{"ERP_TOKEN" => @secret, "REGION" => "eu-north"}
  @opts [variables: @variables, secret_keys: ["ERP_TOKEN"]]

  defp structure(assertions, groups \\ []) do
    %{
      "combinator" => "and",
      "enabled" => true,
      "not" => false,
      "assertions" => assertions,
      "groups" => groups
    }
  end

  defp response(headers \\ %{"content-type" => "application/json"}) do
    %{status: 200, headers: headers, response_text_body: "{}", response_time_us: 1}
  end

  defp dump(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  defp status_equals(value),
    do: %{"id" => "s", "type" => "status_code", "operator" => "equals", "value" => value}

  defp header(operator, name, value) do
    %{
      "id" => "h",
      "type" => "response_header",
      "operator" => operator,
      "header_name" => name,
      "value" => value
    }
  end

  test "a failed assertion names the reference, not the secret's value" do
    {:failure, results} =
      Evaluator.evaluate(
        structure([
          status_equals("{{ERP_TOKEN}}"),
          header("equals", "content-type", "Bearer {{ERP_TOKEN}}"),
          header("contains", "content-type", "{{ERP_TOKEN}}")
        ]),
        %{},
        response(),
        @opts
      )

    refute dump(results) =~ @secret

    [status, equals, contains] = results.assertions
    assert status.reason =~ "secret variable"
    assert status.expected == "{{ERP_TOKEN}}"
    assert status.actual == nil
    assert equals.expected == "Bearer {{ERP_TOKEN}}"
    assert contains.reason =~ "secret variable"
  end

  test "a passed assertion keeps no details: they would hold the value it equals" do
    {:success, results} =
      Evaluator.evaluate(
        structure([header("equals", "x-token", "{{ERP_TOKEN}}")]),
        %{},
        response(%{"x-token" => @secret}),
        @opts
      )

    refute dump(results) =~ @secret
    assert [%{passed: true}] = results.assertions
  end

  test "a secret in the header's name is withheld as well" do
    {:failure, results} =
      Evaluator.evaluate(
        structure([header("equals", "{{ERP_TOKEN}}", "x")]),
        %{},
        response(),
        @opts
      )

    refute dump(results) =~ @secret
  end

  test "inside a nested group too" do
    {:failure, results} =
      Evaluator.evaluate(
        structure([], [structure([status_equals("{{ERP_TOKEN}}")])]),
        %{},
        response(),
        @opts
      )

    refute dump(results) =~ @secret
  end

  test "a plain variable's value is still shown, beside a secret one too" do
    {:failure, results} =
      Evaluator.evaluate(
        structure([
          header("equals", "content-type", "{{REGION}}"),
          header("equals", "content-type", "{{REGION}}/{{ERP_TOKEN}}")
        ]),
        %{},
        response(),
        @opts
      )

    [plain, mixed] = results.assertions
    assert plain.expected == "eu-north"
    assert plain.reason =~ "eu-north"
    assert plain.actual == "application/json"
    assert mixed.expected == "eu-north/{{ERP_TOKEN}}"
    refute dump(results) =~ @secret
  end

  test "without secret keys nothing changes" do
    {:failure, results} =
      Evaluator.evaluate(structure([status_equals("{{REGION}}")]), %{}, response(),
        variables: @variables
      )

    assert [%{expected: "eu-north"}] = results.assertions
  end
end

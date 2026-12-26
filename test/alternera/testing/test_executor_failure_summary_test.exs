defmodule Alternera.Testing.TestExecutorFailureSummaryTest do
  use ExUnit.Case, async: true

  alias Alternera.Testing.TestExecutor

  describe "summarize_assertion_failures/1" do
    test "names the failing leaves with type, operator and id, not the values compared" do
      results = %{
        assertions: [
          %{assertion_type: "status_code", passed: true},
          %{
            assertion_type: "response_body",
            operator: "equals",
            assertion_id: "a1",
            passed: false,
            reason: "Response body does not contain 'a-secret'"
          },
          %{
            assertion_type: "status_code",
            operator: "equals",
            passed: false,
            reason: "Expected 200, got 500"
          }
        ],
        groups: []
      }

      assert TestExecutor.summarize_assertion_failures(results) ==
               "2 failed: response_body equals (assertion a1); " <>
                 "status_code equals Expected 200, got 500"
    end

    test "a negated group that failed with all-passing leaves is reported as the failure" do
      results = %{
        passed: false,
        assertions: [],
        groups: [
          %{
            type: "group",
            not: true,
            combinator: "and",
            passed: false,
            assertions: [%{assertion_type: "response_body", operator: "contains", passed: true}]
          }
        ]
      }

      assert TestExecutor.summarize_assertion_failures(results) ==
               "1 failed: group not and negated group failed: every inner assertion passed"
    end

    test "string-keyed results are walked the same way" do
      results = %{
        "passed" => false,
        "assertions" => [],
        "groups" => [
          %{"not" => true, "combinator" => "or", "passed" => false, "assertions" => []}
        ]
      }

      assert TestExecutor.summarize_assertion_failures(results) =~ "group not or"
    end

    test "nothing failing says so" do
      assert TestExecutor.summarize_assertion_failures(%{assertions: [], groups: []}) ==
               "no failing assertion reported"
    end
  end
end

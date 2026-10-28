defmodule AlterneraProxy.Testing.TestExecutorFailureSummaryTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.TestExecutor

  describe "summarize_assertion_failures/1" do
    test "names the failing leaves with type, operator and reason" do
      results = %{
        assertions: [
          %{assertion_type: "status_code", passed: true},
          %{
            assertion_type: "response_body",
            operator: "equals",
            passed: false,
            reason: "Response body JSON does not match expected JSON"
          }
        ],
        groups: []
      }

      assert TestExecutor.summarize_assertion_failures(results) ==
               "1 failed: response_body equals Response body JSON does not match expected JSON"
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

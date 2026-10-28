defmodule AlterneraProxy.Testing.AssertionHelpersTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.AssertionHelpers

  describe "flatten_assertion_results/1" do
    # The shape that made a failure invisible: two passing assertions at the
    # top level and the failing one parked in a nested group, with the header
    # counting all three.
    @nested %{
      "type" => "group",
      "passed_count" => 2,
      "failed_count" => 1,
      "assertions" => [
        %{"assertion_type" => "status_code", "passed" => true},
        %{"assertion_type" => "response_body", "passed" => true}
      ],
      "groups" => [
        %{
          "type" => "group",
          "passed" => false,
          "assertions" => [
            %{"assertion_type" => "request_body", "passed" => false},
            %{"assertion_type" => "request_header", "passed" => true}
          ],
          "groups" => []
        }
      ]
    }

    test "returns grouped assertions alongside top-level ones" do
      flat = AssertionHelpers.flatten_assertion_results(@nested)

      assert Enum.map(flat, & &1["assertion_type"]) == [
               "status_code",
               "response_body",
               "request_body",
               "request_header"
             ]
    end

    test "the flattened count matches the header counts" do
      flat = AssertionHelpers.flatten_assertion_results(@nested)

      assert length(flat) == @nested["passed_count"] + @nested["failed_count"] + 1
      assert Enum.count(flat, &(&1["passed"] == false)) == 1
    end

    test "recurses through more than one level" do
      deep = %{
        "assertions" => [%{"assertion_type" => "a"}],
        "groups" => [
          %{
            "assertions" => [%{"assertion_type" => "b"}],
            "groups" => [%{"assertions" => [%{"assertion_type" => "c"}], "groups" => []}]
          }
        ]
      }

      assert AssertionHelpers.flatten_assertion_results(deep)
             |> Enum.map(& &1["assertion_type"]) == ["a", "b", "c"]
    end

    test "handles atom keys" do
      atomic = %{assertions: [%{assertion_type: "a"}], groups: [%{assertions: [%{}]}]}

      assert length(AssertionHelpers.flatten_assertion_results(atomic)) == 1
    end

    test "handles the shapes the old inline cond accepted" do
      assert AssertionHelpers.flatten_assertion_results(nil) == []
      assert AssertionHelpers.flatten_assertion_results(%{}) == []
      assert AssertionHelpers.flatten_assertion_results("nonsense") == []

      bare = [%{"assertion_type" => "a"}]
      assert AssertionHelpers.flatten_assertion_results(bare) == bare
    end

    test "a group with no nested groups behaves as before" do
      flat = %{"assertions" => [%{"assertion_type" => "a"}], "groups" => []}

      assert AssertionHelpers.flatten_assertion_results(flat) == [%{"assertion_type" => "a"}]
    end
  end
end

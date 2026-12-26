defmodule AlterneraWeb.Live.Shared.TestExecutionViewTest do
  @moduledoc """
  What the execution details do with an observed value that was redacted
  before it was stored: it is neither re-checked nor accepted.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.LogLevelHelpers
  alias Alternera.Testing.ExecutionRedaction
  alias Alternera.Testing.Test
  alias AlterneraWeb.Live.Shared.TestExecutionView

  defp execution(actual, assertion \\ %{}) do
    assertion =
      Map.merge(
        %{"id" => "a1", "type" => "response_body", "operator" => "equals", "value" => "seen"},
        assertion
      )

    %{
      test: %Test{assertions: %{"assertions" => [assertion], "groups" => []}},
      assertion_results: [%{"assertion_id" => "a1", "passed" => false, "actual" => actual}]
    }
  end

  describe "assertion_states/2" do
    test "re-checks an observed value" do
      assert TestExecutionView.assertion_states(execution("seen")) == %{"a1" => :passing}
      assert TestExecutionView.assertion_states(execution("other")) == %{"a1" => :failing}
    end

    test "is unknown for a redacted value, even one equal to the expected value" do
      for actual <- [
            "[REDACTED]",
            ~s({"card": "[REDACTED]"}),
            %{"card" => "[REDACTED]"},
            ExecutionRedaction.marker()
          ] do
        assert TestExecutionView.assertion_states(execution(actual, %{"value" => actual})) ==
                 %{"a1" => :unknown}
      end
    end
  end

  describe "accept_value/5" do
    test "refuses a redacted value and logs no value" do
      LogLevelHelpers.raise_module_level(TestExecutionView, :warning)

      log =
        capture_log(fn ->
          assert TestExecutionView.accept_value(
                   execution(~s({"card": "[REDACTED]", "note": "lunch"})),
                   "a1",
                   "posted",
                   [],
                   "Test"
                 ) ==
                   {:error,
                    "The observed value was redacted before it was stored. " <>
                      "Edit the assertion by hand."}
        end)

      assert log =~ "the observed value was redacted"
      refute log =~ "lunch"
    end
  end
end

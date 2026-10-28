defmodule AlterneraProxy.Observatory.TestWorkerLoadStatusTest do
  @moduledoc """
  Tests for `TestWorker.determine_load_test_status/3` — a load run is only
  `:passed` when the runner exited cleanly AND the nominal (non-overload)
  scenarios all had a 100% proxy success rate. `load_test.exs` reports a failing
  pass rate in its output but still exits 0, so exit code alone is not enough.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Observatory.TestWorker

  defp success_rate(scenario_number, value) do
    %{
      metric_name: "success_rate",
      value: value,
      unit: "%",
      scenario_number: scenario_number,
      scenario_name: "Scenario #{scenario_number}"
    }
  end

  defp all_good_metrics do
    Enum.map(1..5, &success_rate(&1, 100.0))
  end

  describe "pass rate" do
    test "100% across all scenarios passes" do
      assert TestWorker.determine_load_test_status(0, "", all_good_metrics()) == :passed
    end

    test "0% nominal pass rate fails even though the script exited 0" do
      metrics = Enum.map(1..5, &success_rate(&1, 0.0))

      assert TestWorker.determine_load_test_status(0, "", metrics) == :failed
    end

    test "a single nominal scenario below 100% fails the run" do
      metrics = [
        success_rate(1, 100.0),
        success_rate(2, 100.0),
        success_rate(3, 99.4),
        success_rate(4, 100.0)
      ]

      assert TestWorker.determine_load_test_status(0, "", metrics) == :failed
    end

    test "a failing overload scenario alone does not fail the run" do
      metrics = Enum.map(1..4, &success_rate(&1, 100.0)) ++ [success_rate(5, 42.0)]

      assert TestWorker.determine_load_test_status(0, "", metrics) == :passed
    end

    test "overload-only metrics leave the run on exit-code semantics" do
      assert TestWorker.determine_load_test_status(0, "", [success_rate(5, 0.0)]) == :passed
    end

    test "no metrics at all leaves the run on exit-code semantics" do
      assert TestWorker.determine_load_test_status(0, "", []) == :passed
    end

    test "direct-side success rates are ignored" do
      metrics =
        all_good_metrics() ++
          [%{success_rate(1, 0.0) | metric_name: "direct_success_rate"}]

      assert TestWorker.determine_load_test_status(0, "", metrics) == :passed
    end
  end

  describe "exit code and setup failures still win" do
    test "non-zero exit fails regardless of metrics" do
      assert TestWorker.determine_load_test_status(1, "", all_good_metrics()) == :failed
    end

    test "setup failure output is classified as :error" do
      assert TestWorker.determine_load_test_status(0, "Test mode not enabled", all_good_metrics()) ==
               :error
    end

    test "setup failure wins over a failing pass rate" do
      metrics = Enum.map(1..4, &success_rate(&1, 0.0))

      assert TestWorker.determine_load_test_status(0, "Failed to enable metrics", metrics) ==
               :error
    end
  end
end

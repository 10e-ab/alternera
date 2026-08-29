defmodule ReactiveProxy.Observatory.MetricsParserTest do
  @moduledoc """
  Covers the parsing modes that are actually reachable.

  This file used to test `parse_metrics_report/3`, which read the proxy's own
  metrics report as raw sample lists (`:total_request`, `:request_complete`,
  `:connect_setup`, …). Feature 033 stopped producing that shape and three of
  those events had lost their emitters in 024, so the function was removed —
  it had no callers outside this test. `TestWorker` reaches the parser through
  `parse_json_results/1` and `parse_raw_output/1`, and those had no coverage
  at all, which is how the dead mode survived.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Observatory.MetricsParser

  describe "parse_json_map/1" do
    test "returns an empty list for a non-map" do
      assert MetricsParser.parse_json_map(nil) == []
      assert MetricsParser.parse_json_map("nope") == []
    end

    test "returns an empty list when the scenarios key is missing" do
      assert MetricsParser.parse_json_map(%{"something_else" => []}) == []
    end

    test "maps a known scenario name to its number" do
      results =
        MetricsParser.parse_json_map(%{
          "scenarios" => [
            %{
              "name" => "Medium load",
              "proxy" => %{
                "requests_per_sec" => 120.5,
                "error_count" => 2,
                "duration_ms" => 30_000
              }
            }
          ]
        })

      assert results != []
      assert Enum.all?(results, &(&1.scenario_number == 2))
      assert Enum.all?(results, &(&1.scenario_name == "Medium load"))

      throughput = find_metric(results, "throughput")
      assert throughput.value == 120.5
      assert throughput.unit == "req/s"
    end

    test "falls back to the positional index for an unknown scenario name" do
      results =
        MetricsParser.parse_json_map(%{
          "scenarios" => [
            %{"name" => "Bespoke run", "proxy" => %{"requests_per_sec" => 10}}
          ]
        })

      assert Enum.all?(results, &(&1.scenario_number == 1))
      assert Enum.all?(results, &(&1.scenario_name == "Bespoke run"))
    end

    test "skips a malformed scenario without taking the rest of the run with it" do
      results =
        MetricsParser.parse_json_map(%{
          "scenarios" => [
            %{"no_name" => true},
            %{"name" => "Light load", "proxy" => %{"requests_per_sec" => 7}}
          ]
        })

      assert find_metric(results, "throughput").value == 7.0
    end

    test "overhead is the THROUGHPUT shortfall against the direct run, not a latency ratio" do
      results =
        MetricsParser.parse_json_map(%{
          "scenarios" => [
            %{
              "name" => "Light load",
              # Latency deliberately identical on both sides: if the metric
              # were latency-derived this would read 0%.
              "proxy" => %{"requests_per_sec" => 45, "avg_response_ms" => 10.0},
              "direct" => %{"requests_per_sec" => 60, "avg_response_ms" => 10.0}
            }
          ]
        })

      overhead = find_metric(results, "proxy_overhead_pct")
      assert overhead.unit == "%"
      assert_in_delta overhead.value, 25.0, 0.01
    end

    test "omits overhead when there is no direct run to compare against" do
      results =
        MetricsParser.parse_json_map(%{
          "scenarios" => [
            %{"name" => "Light load", "proxy" => %{"requests_per_sec" => 50}}
          ]
        })

      assert find_metric(results, "proxy_overhead_pct") == nil
    end

    test "omits overhead when the direct run recorded no throughput" do
      results =
        MetricsParser.parse_json_map(%{
          "scenarios" => [
            %{
              "name" => "Light load",
              "proxy" => %{"requests_per_sec" => 50},
              "direct" => %{"requests_per_sec" => 0}
            }
          ]
        })

      assert find_metric(results, "proxy_overhead_pct") == nil
    end
  end

  describe "parse_json_results/1" do
    test "returns an empty list when the file is missing" do
      assert MetricsParser.parse_json_results("/nonexistent/load_test_results.json") == []
    end

    test "returns an empty list when the file is not JSON", %{} do
      path = Path.join(System.tmp_dir!(), "metrics_parser_test_#{System.unique_integer()}.json")
      File.write!(path, "not json at all")
      on_exit(fn -> File.rm(path) end)

      assert MetricsParser.parse_json_results(path) == []
    end

    test "reads scenarios off disk" do
      path = Path.join(System.tmp_dir!(), "metrics_parser_test_#{System.unique_integer()}.json")

      File.write!(
        path,
        Jason.encode!(%{
          "scenarios" => [
            %{"name" => "Heavy load", "proxy" => %{"requests_per_sec" => 999}}
          ]
        })
      )

      on_exit(fn -> File.rm(path) end)

      results = MetricsParser.parse_json_results(path)
      assert find_metric(results, "throughput").value == 999.0
      assert Enum.all?(results, &(&1.scenario_number == 3))
    end
  end

  describe "parse_raw_output/1" do
    test "returns an empty list for output with no scenario tables" do
      assert MetricsParser.parse_raw_output("nothing to see here") == []
    end
  end

  defp find_metric(results, name) do
    Enum.find(results, fn m -> m.metric_name == name end)
  end
end

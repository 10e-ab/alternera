defmodule AlterneraProxy.Observatory.MetricsParserTest do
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

  alias AlterneraProxy.Observatory.MetricsParser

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

    # A run filtered to one large scenario (`-P large -s 3`) reports a single
    # scenario; its number must be the scenario's, not its position (FR-068).
    for {name, number} <- [
          {"1MB files", 1},
          {"10MB files", 2},
          {"50MB files", 3},
          {"100MB single", 4},
          {"10MB concurrent", 5},
          {"50MB messages", 3}
        ] do
      test "the large scenario #{name} is always number #{number}" do
        results =
          MetricsParser.parse_json_map(%{
            "scenarios" => [%{"name" => unquote(name), "proxy" => %{"requests_per_sec" => 1.0}}]
          })

        assert results != []
        assert Enum.all?(results, &(&1.scenario_number == unquote(number)))
      end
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

  describe "proxy-node sampler metrics" do
    defp scenario_with_node(node) do
      %{
        "scenarios" => [
          %{
            "name" => "Heavy load",
            "proxy" => %{"requests_per_sec" => 8_000, "proxy_node" => node}
          }
        ]
      }
    end

    test "CPU per request, memory growth and the queue peaks become metrics of the proxy side" do
      results =
        MetricsParser.parse_json_map(
          scenario_with_node(%{
            "cpu_us_per_request" => 1202.2,
            "cpu_us_per_request_settled" => 1207.4,
            "cpu_reductions_per_request" => 17_938,
            "cpu_reductions_per_request_settled" => 17_972,
            "cpu_cores_busy" => 9.61,
            "peak_growth_mb" => 17.0,
            "peak_binary_growth_mb" => 0.4,
            "settled_growth_mb" => -32.5,
            "peak_total_mb" => 513.7,
            "max_mailbox" => 2,
            "max_process_memory_mb" => 72.5,
            "peak_run_queue" => 1,
            "peak_connections" => 77,
            "peak_process_count" => 1776,
            "peak_buffer_queued" => %{
              "exchange_buffer" => 1705,
              "websocket_message_buffer" => 0,
              "websocket_session_buffer" => 0,
              "test_execution_buffer" => 0
            },
            # text, and a breakdown the Observatory has no row shape for
            "max_mailbox_process" => "AlterneraProxy.Proxy.ExchangeBuffer",
            "cpu_spread" => %{"cpu_us_per_request" => %{"mean" => 1202.2}}
          })
        )

      assert %{value: 1207.4, unit: "us"} =
               find_metric(results, "node_cpu_us_per_request_settled")

      assert %{value: 17_938.0, unit: "reductions"} =
               find_metric(results, "node_reductions_per_request")

      assert %{value: 9.61, unit: "cores"} = find_metric(results, "node_cores_busy")
      assert %{value: 17.0, unit: "MB"} = find_metric(results, "node_memory_peak_growth")
      # Negative is real: the node ended the run smaller than it started.
      assert %{value: -32.5} = find_metric(results, "node_memory_settled_growth")
      assert %{value: 2.0, unit: "messages"} = find_metric(results, "node_max_mailbox")
      assert %{value: 1705.0, unit: "rows"} = find_metric(results, "node_peak_exchange_queue")

      # A queue the run never reached is not stored as a zero.
      assert find_metric(results, "node_peak_ws_message_queue") == nil

      # None of them has a direct-run twin, and all carry the scenario.
      node_metrics = Enum.filter(results, &String.starts_with?(&1.metric_name, "node_"))
      assert length(node_metrics) == 15
      assert Enum.all?(node_metrics, &(&1.scenario_number == 3))
      refute Enum.any?(results, &String.starts_with?(&1.metric_name, "direct_node_"))
    end

    test "a WebSocket run's queues are stored once they were used" do
      results =
        MetricsParser.parse_json_map(
          scenario_with_node(%{
            "peak_buffer_queued" => %{"exchange_buffer" => 0, "websocket_message_buffer" => 412}
          })
        )

      # `==`, not a pattern: matching on the literal 0.0 is a compiler warning
      # (+0.0 vs -0.0), and CI runs the suite with --warnings-as-errors.
      assert find_metric(results, "node_peak_exchange_queue").value == 0.0
      assert %{value: 412.0} = find_metric(results, "node_peak_ws_message_queue")
    end

    # `--no-sampler`, or a server build without the probe: an absent figure
    # must stay absent. Stored as 0 it would read as "no CPU, no memory growth".
    test "a run without the sampler stores no node metrics at all" do
      results =
        MetricsParser.parse_json_map(%{
          "scenarios" => [%{"name" => "Heavy load", "proxy" => %{"requests_per_sec" => 8_000}}]
        })

      refute Enum.any?(results, &String.starts_with?(&1.metric_name, "node_"))
    end

    test "a sampler that wrote only some keys stores only those" do
      results = MetricsParser.parse_json_map(scenario_with_node(%{"peak_growth_mb" => 3.5}))

      assert [%{metric_name: "node_memory_peak_growth", value: 3.5}] =
               Enum.filter(results, &String.starts_with?(&1.metric_name, "node_"))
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

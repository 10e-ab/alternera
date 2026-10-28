defmodule AlterneraProxyWeb.ObservatoryLive.MetricLabelsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.ObservatoryLive.MetricLabels

  describe "format_metric_label/1" do
    test "known names take their label" do
      assert MetricLabels.format_metric_label("p95_response_time") == "P95 Response Time"

      assert MetricLabels.format_metric_label("node_cpu_us_per_request_settled") ==
               "CPU per request incl. clean-up"

      assert MetricLabels.format_metric_label("node_memory_settled_growth") ==
               "Memory left over after the run"

      assert MetricLabels.format_metric_label("node_max_mailbox") == "Deepest mailbox"

      assert MetricLabels.format_metric_label("node_peak_exchange_queue") ==
               "Peak recording queue"
    end

    test "a direct_ name takes its proxy twin's label, marked as direct" do
      assert MetricLabels.format_metric_label("direct_throughput") == "Throughput (direct)"
    end

    test "an unknown name is humanised" do
      assert MetricLabels.format_metric_label("some_new_metric") == "Some new metric"

      assert MetricLabels.format_metric_label("direct_some_new_metric") ==
               "Direct some new metric"
    end

    test "every metric that is classified or grouped has a label of its own" do
      for {_heading, metrics} <- MetricLabels.group_node_metrics(all_node_metrics()),
          %{metric_name: name} <- metrics do
        refute MetricLabels.format_metric_label(name) ==
                 name |> String.replace("_", " ") |> String.capitalize(),
               "#{name} has no label"
      end
    end
  end

  describe "direction/2" do
    test "a missing or zero delta is neutral" do
      assert MetricLabels.direction("throughput", nil) == :neutral
      assert MetricLabels.direction("throughput", 0.0) == :neutral
      assert MetricLabels.direction("node_max_mailbox", 0) == :neutral
    end

    test "higher is better for throughput-like metrics" do
      assert MetricLabels.direction("throughput", 10.0) == :improved
      assert MetricLabels.direction("throughput", -10.0) == :regressed
      assert MetricLabels.direction("success_rate", 1.0) == :improved
      assert MetricLabels.direction("direct_data_throughput_mbps", -1.0) == :regressed
    end

    test "lower is better for response times and errors, proxy and direct" do
      assert MetricLabels.direction("p95_response_time", 5.0) == :regressed
      assert MetricLabels.direction("direct_avg_response_time", -5.0) == :improved
      assert MetricLabels.direction("error_rate", 0.1) == :regressed
      assert MetricLabels.direction("error_count", -1.0) == :improved
    end

    test "lower is better for overhead and duration" do
      assert MetricLabels.direction("proxy_overhead_pct", 2.0) == :regressed
      assert MetricLabels.direction("proxy_overhead_pct", -2.0) == :improved
      assert MetricLabels.direction("duration", 1.0) == :regressed
      assert MetricLabels.direction("direct_duration", -1.0) == :improved
    end

    test "lower is better for every per-stage overhead metric" do
      for name <- ~w(overhead_auth overhead_routing overhead_connect overhead_broadcast
                     overhead_response overhead_total) do
        assert MetricLabels.direction(name, 1.0) == :regressed, name
        assert MetricLabels.direction(name, -1.0) == :improved, name
      end
    end

    test "lower is better for the proxy-node cost metrics" do
      for name <- ~w(node_cpu_us_per_request node_cpu_us_per_request_settled
                     node_reductions_per_request node_reductions_per_request_settled
                     node_memory_peak_growth node_binary_peak_growth node_memory_settled_growth
                     node_memory_peak_total node_max_mailbox node_max_process_memory
                     node_peak_run_queue node_peak_exchange_queue node_peak_ws_message_queue
                     node_peak_ws_session_queue node_peak_test_execution_queue) do
        assert MetricLabels.direction(name, 1.0) == :regressed, name
        assert MetricLabels.direction(name, -1.0) == :improved, name
      end
    end

    test "context metrics are neutral whichever way they move" do
      for name <- ~w(concurrency total_requests file_size bytes_transferred
                     direct_bytes_transferred node_cores_busy node_peak_connections
                     node_peak_process_count) do
        assert MetricLabels.direction(name, 1.0) == :neutral, name
        assert MetricLabels.direction(name, -1.0) == :neutral, name
      end
    end
  end

  describe "node_metric?/1" do
    test "is the node_ prefix" do
      assert MetricLabels.node_metric?("node_cores_busy")
      refute MetricLabels.node_metric?("throughput")
      refute MetricLabels.node_metric?("direct_throughput")
    end
  end

  describe "group_node_metrics/1" do
    test "groups under CPU, Memory, Queues and load, in display order" do
      grouped = MetricLabels.group_node_metrics(Enum.shuffle(all_node_metrics()))

      assert Enum.map(grouped, &elem(&1, 0)) == ["CPU", "Memory", "Queues and load"]

      assert [
               {"CPU", cpu},
               {"Memory", memory},
               {"Queues and load", queues}
             ] = grouped

      assert Enum.map(cpu, & &1.metric_name) ==
               ~w(node_cpu_us_per_request node_cpu_us_per_request_settled
                  node_reductions_per_request node_reductions_per_request_settled node_cores_busy)

      assert Enum.map(memory, & &1.metric_name) ==
               ~w(node_memory_peak_growth node_binary_peak_growth node_memory_settled_growth
                  node_memory_peak_total node_max_process_memory)

      assert Enum.map(queues, & &1.metric_name) ==
               ~w(node_max_mailbox node_peak_run_queue node_peak_connections
                  node_peak_process_count node_peak_exchange_queue node_peak_ws_message_queue
                  node_peak_ws_session_queue node_peak_test_execution_queue)
    end

    test "leaves out a group with no metrics" do
      assert [{"Memory", [%{metric_name: "node_memory_peak_total"}]}] =
               MetricLabels.group_node_metrics([%{metric_name: "node_memory_peak_total"}])

      assert MetricLabels.group_node_metrics([]) == []
    end

    test "an unknown node_ name goes last under Queues and load" do
      metrics = [
        %{metric_name: "node_something_new"},
        %{metric_name: "node_max_mailbox"},
        %{metric_name: "node_cores_busy"}
      ]

      assert [{"CPU", [_]}, {"Queues and load", queues}] =
               MetricLabels.group_node_metrics(metrics)

      assert Enum.map(queues, & &1.metric_name) == ~w(node_max_mailbox node_something_new)
    end
  end

  defp all_node_metrics do
    for name <- ~w(node_cpu_us_per_request node_cpu_us_per_request_settled
                   node_reductions_per_request node_reductions_per_request_settled
                   node_cores_busy node_memory_peak_growth node_binary_peak_growth
                   node_memory_settled_growth node_memory_peak_total node_max_process_memory
                   node_max_mailbox node_peak_run_queue node_peak_connections
                   node_peak_process_count node_peak_exchange_queue node_peak_ws_message_queue
                   node_peak_ws_session_queue node_peak_test_execution_queue) do
      %{metric_name: name}
    end
  end
end

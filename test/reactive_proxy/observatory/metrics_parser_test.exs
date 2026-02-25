defmodule ReactiveProxy.Observatory.MetricsParserTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Observatory.MetricsParser

  describe "parse_metrics_report/3" do
    test "returns empty list for nil input" do
      assert MetricsParser.parse_metrics_report(nil, "Light", 1) == []
    end

    test "returns empty list for empty map" do
      assert MetricsParser.parse_metrics_report(%{}, "Light", 1) == []
    end

    test "extracts response time metrics from total_request samples" do
      metrics = %{
        total_request: [100, 200, 300, 400, 500, 600, 700, 800, 900, 1000]
      }

      result = MetricsParser.parse_metrics_report(metrics, "Light", 1)

      assert find_metric(result, "p50_response_time") != nil
      assert find_metric(result, "p95_response_time") != nil
      assert find_metric(result, "p99_response_time") != nil
      assert find_metric(result, "max_response_time") != nil
      assert find_metric(result, "avg_response_time") != nil

      avg = find_metric(result, "avg_response_time")
      assert avg.value == 0.55
      assert avg.unit == "ms"

      max = find_metric(result, "max_response_time")
      assert max.value == 1.0
    end

    test "handles string keys in metrics map" do
      metrics = %{
        "total_request" => [100, 200, 300, 400, 500]
      }

      result = MetricsParser.parse_metrics_report(metrics, "Medium", 2)

      assert find_metric(result, "p50_response_time") != nil
      assert find_metric(result, "avg_response_time").value == 0.3
    end

    test "extracts overhead metrics" do
      metrics = %{
        authentication: [10, 20, 30],
        routing_rules: [5, 10, 15],
        connect_setup: [50, 100, 150],
        broadcast_total: [20, 30, 40],
        resp_proc_total: [15, 25, 35],
        total_request: [100, 200, 300]
      }

      result = MetricsParser.parse_metrics_report(metrics, "Heavy", 3)

      assert find_metric(result, "overhead_auth").value == 20.0
      assert find_metric(result, "overhead_auth").unit == "us"
      assert find_metric(result, "overhead_routing").value == 10.0
      assert find_metric(result, "overhead_connect").value == 100.0
      assert find_metric(result, "overhead_broadcast").value == 30.0
      assert find_metric(result, "overhead_response").value == 25.0
    end

    test "extracts db queue metrics" do
      metrics = %{
        db_queue_time: [10, 20, 30, 40, 50, 60, 70, 80, 90, 100]
      }

      result = MetricsParser.parse_metrics_report(metrics, "Peak", 4)

      db_avg = find_metric(result, "db_queue_avg")
      assert db_avg != nil
      assert db_avg.value == 55.0
      assert db_avg.unit == "us"

      db_p95 = find_metric(result, "db_queue_p95")
      assert db_p95 != nil
    end

    test "extracts pre-computed error rate" do
      metrics = %{
        error_rate: 2.5
      }

      result = MetricsParser.parse_metrics_report(metrics, "Overload", 5)

      error = find_metric(result, "error_rate")
      assert error != nil
      assert error.value == 2.5
      assert error.unit == "%"
    end

    test "computes error rate from error_count and total_request" do
      metrics = %{
        error_count: 5,
        total_request: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]
      }

      result = MetricsParser.parse_metrics_report(metrics, "Overload", 5)

      error = find_metric(result, "error_rate")
      assert error != nil
      assert error.value == 50.0
    end

    test "gracefully handles missing keys" do
      metrics = %{
        authentication: [10, 20]
      }

      result = MetricsParser.parse_metrics_report(metrics, "Light", 1)

      # Should have overhead_auth but no response time metrics (no total_request)
      assert find_metric(result, "overhead_auth") != nil
      assert find_metric(result, "p50_response_time") == nil
    end

    test "handles single-element sample lists" do
      metrics = %{
        total_request: [500]
      }

      result = MetricsParser.parse_metrics_report(metrics, "Light", 1)

      assert find_metric(result, "p50_response_time").value == 0.5
      assert find_metric(result, "avg_response_time").value == 0.5
      assert find_metric(result, "max_response_time").value == 0.5
    end

    test "all values are floats" do
      metrics = %{
        total_request: [100, 200, 300],
        authentication: [10, 20],
        db_queue_time: [50, 100]
      }

      result = MetricsParser.parse_metrics_report(metrics, "Light", 1)

      for metric <- result do
        assert is_float(metric.value),
               "Expected #{metric.metric_name} value to be float, got: #{inspect(metric.value)}"
      end
    end
  end

  defp find_metric(results, name) do
    Enum.find(results, fn m -> m.metric_name == name end)
  end
end

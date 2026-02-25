defmodule ReactiveProxy.Observatory.MetricsParser do
  @moduledoc """
  Parses performance metrics from load test output or API reports into structured
  PerformanceMetric records.

  Supports two parsing modes:
  - Raw output parsing: Extracts per-scenario metrics from the ASCII table output
    of load test scripts (preferred, as API metrics may be flushed before retrieval)
  - API report parsing: Computes metrics from raw sample lists (legacy fallback)
  """

  require Logger

  @scenario_names %{
    "Light load" => {1, "Light load"},
    "Medium load" => {2, "Medium load"},
    "Heavy load" => {3, "Heavy load"},
    "Peak load" => {4, "Peak load"},
    "Overload" => {5, "Overload"}
  }

  @doc """
  Parses the JSON results file produced by load test scripts.

  The JSON file contains per-scenario data with direct and proxy metrics
  including latency percentiles, throughput, success rates, etc.

  ## Returns
  List of `%{metric_name: string, value: float, unit: string, scenario_number: integer,
  scenario_name: string}` maps grouped by scenario.
  """
  @spec parse_json_results(String.t()) :: [map()]
  def parse_json_results(json_path) do
    case File.read(json_path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, data} ->
            extract_metrics_from_json(data)

          {:error, error} ->
            Logger.warning(
              "Observatory MetricsParser: failed to decode JSON from #{json_path}: #{inspect(error)}"
            )

            []
        end

      {:error, reason} ->
        Logger.warning(
          "Observatory MetricsParser: failed to read JSON file #{json_path}: #{inspect(reason)}"
        )

        []
    end
  end

  @doc """
  Parses a decoded JSON map (from load test output) into metric records.
  """
  @spec parse_json_map(map()) :: [map()]
  def parse_json_map(data) when is_map(data), do: extract_metrics_from_json(data)
  def parse_json_map(_), do: []

  defp extract_metrics_from_json(%{"scenarios" => scenarios}) when is_list(scenarios) do
    scenarios
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {scenario, index} -> parse_json_scenario(scenario, index) end)
  end

  defp extract_metrics_from_json(data) do
    Logger.warning(
      "Observatory MetricsParser: unexpected JSON structure, expected %{\"scenarios\" => [...]}, got: #{inspect(Map.keys(data))}"
    )

    []
  end

  defp parse_json_scenario(%{"name" => name} = scenario, fallback_index) do
    {scenario_number, scenario_name} =
      case Map.get(@scenario_names, name) do
        {num, sname} -> {num, sname}
        nil -> {fallback_index, name}
      end

    concurrency = scenario["concurrency"] || 0
    total_requests = scenario["total_requests"] || 0
    proxy = scenario["proxy"]
    direct = scenario["direct"]

    # Detect large payload mode: has ttfb metrics (mb_per_sec is now always present)
    large_payload? =
      (proxy && Map.has_key?(proxy, "ttfb_avg_ms")) or
        (direct && Map.has_key?(direct, "ttfb_avg_ms"))

    metrics =
      if proxy do
        # Throughput is always req/s; data throughput (MB/s) is a separate metric
        base = [
          metric("throughput", get_float(proxy, "requests_per_sec"), "req/s"),
          metric("error_count", get_float(proxy, "error_count"), "errors"),
          metric("duration", get_float(proxy, "duration_ms"), "ms")
        ]

        response_times =
          if large_payload? do
            # Large file metrics: time-to-first-byte
            [
              metric("avg_response_time", get_float(proxy, "ttfb_avg_ms"), "ms"),
              metric("p95_response_time", get_float(proxy, "ttfb_p95_ms"), "ms"),
              metric("max_response_time", get_float(proxy, "ttfb_max_ms"), "ms"),
              metric("min_response_time", get_float(proxy, "ttfb_min_ms"), "ms")
            ]
          else
            [
              metric("p50_response_time", get_float(proxy, "median_response_ms"), "ms"),
              metric("avg_response_time", get_float(proxy, "avg_response_ms"), "ms"),
              metric("p95_response_time", get_float(proxy, "p95_response_ms"), "ms"),
              metric("max_response_time", get_float(proxy, "max_response_ms"), "ms"),
              metric("min_response_time", get_float(proxy, "min_response_ms"), "ms")
            ]
          end

        # Only derive error_rate when success_rate is present in JSON
        base ++ response_times ++ derive_error_rate(proxy, "success_rate", "error_rate")
      else
        []
      end

    direct_metrics =
      if direct do
        base = [
          metric("direct_throughput", get_float(direct, "requests_per_sec"), "req/s"),
          metric("direct_error_count", get_float(direct, "error_count"), "errors"),
          metric("direct_duration", get_float(direct, "duration_ms"), "ms")
        ]

        response_times =
          if large_payload? do
            [
              metric("direct_avg_response_time", get_float(direct, "ttfb_avg_ms"), "ms"),
              metric("direct_p95_response_time", get_float(direct, "ttfb_p95_ms"), "ms"),
              metric("direct_max_response_time", get_float(direct, "ttfb_max_ms"), "ms"),
              metric("direct_min_response_time", get_float(direct, "ttfb_min_ms"), "ms")
            ]
          else
            [
              metric("direct_p50_response_time", get_float(direct, "median_response_ms"), "ms"),
              metric("direct_avg_response_time", get_float(direct, "avg_response_ms"), "ms"),
              metric("direct_p95_response_time", get_float(direct, "p95_response_ms"), "ms"),
              metric("direct_max_response_time", get_float(direct, "max_response_ms"), "ms"),
              metric("direct_min_response_time", get_float(direct, "min_response_ms"), "ms")
            ]
          end

        base ++
          response_times ++ derive_error_rate(direct, "direct_success_rate", "direct_error_rate")
      else
        []
      end

    overhead_metric =
      if proxy && direct do
        direct_rps = get_float(direct, "requests_per_sec")
        proxy_rps = get_float(proxy, "requests_per_sec")

        if direct_rps > 0 do
          pct = Float.round((1.0 - proxy_rps / direct_rps) * 100.0, 1)
          [metric("proxy_overhead_pct", pct, "%")]
        else
          []
        end
      else
        []
      end

    # Data throughput metrics (MB/s and total bytes transferred)
    data_throughput_metrics =
      if proxy && get_float(proxy, "mb_per_sec") > 0 do
        [
          metric("data_throughput_mbps", get_float(proxy, "mb_per_sec"), "MB/s"),
          metric("bytes_transferred", get_float(proxy, "bytes_transferred") / 1_048_576, "MB")
        ]
      else
        []
      end

    direct_data_throughput_metrics =
      if direct && get_float(direct, "mb_per_sec") > 0 do
        [
          metric("direct_data_throughput_mbps", get_float(direct, "mb_per_sec"), "MB/s"),
          metric(
            "direct_bytes_transferred",
            get_float(direct, "bytes_transferred") / 1_048_576,
            "MB"
          )
        ]
      else
        []
      end

    file_size_mb = scenario["file_size_mb"]

    context_metrics =
      [
        metric("concurrency", concurrency * 1.0, "connections"),
        metric("total_requests", total_requests * 1.0, "requests")
      ] ++
        if file_size_mb && file_size_mb > 0 do
          [metric("file_size", file_size_mb * 1.0, "MB")]
        else
          []
        end

    all =
      metrics ++
        direct_metrics ++
        overhead_metric ++
        data_throughput_metrics ++
        direct_data_throughput_metrics ++
        context_metrics

    Enum.map(all, fn m ->
      Map.merge(m, %{scenario_number: scenario_number, scenario_name: scenario_name})
    end)
  end

  defp parse_json_scenario(scenario, _fallback_index) do
    Logger.warning(
      "Observatory MetricsParser: skipping malformed scenario entry (missing 'name' key): #{inspect(Map.keys(scenario))}"
    )

    []
  end

  defp get_float(map, key) do
    case Map.get(map, key) do
      val when is_number(val) -> val * 1.0
      _ -> 0.0
    end
  end

  # Only derive error_rate from success_rate when the key is actually present in JSON
  defp derive_error_rate(data, success_name, error_name) do
    case Map.get(data, "success_rate") do
      val when is_number(val) ->
        [
          metric(success_name, val * 1.0, "%"),
          metric(error_name, 100.0 - val * 1.0, "%")
        ]

      _ ->
        []
    end
  end

  @doc """
  Parses load test raw output into per-scenario metric records.
  Fallback for when JSON file is not available.
  """
  @spec parse_raw_output(String.t() | nil) :: [map()]
  def parse_raw_output(nil), do: []
  def parse_raw_output(""), do: []

  def parse_raw_output(output) when is_binary(output) do
    output
    |> extract_scenario_blocks()
    |> Enum.flat_map(fn {scenario_number, scenario_name, table_text} ->
      parse_scenario_table(table_text, scenario_number, scenario_name)
    end)
  end

  defp extract_scenario_blocks(output) do
    ~r/###\s+(.+?):\s+(\d+)\s+concurrent,\s+(\d+)\s+requests.*?\n((?:[-|].*\n)+)/
    |> Regex.scan(output)
    |> Enum.with_index(1)
    |> Enum.map(fn {[_full, scenario_label, concurrency, requests, table], index} ->
      key = String.trim(scenario_label)

      {number, name} =
        case Map.get(@scenario_names, key) do
          {num, sname} -> {num, sname}
          nil -> {index, key}
        end

      {number, name, table <> "\nconcurrency: #{concurrency}\nrequests: #{requests}"}
    end)
  end

  defp parse_scenario_table(table_text, scenario_number, scenario_name) do
    rows = parse_table_rows(table_text)

    metrics =
      [
        # Proxy metrics
        extract_table_metric(rows, "Successful req/s", "throughput", "req/s", :proxy),
        extract_table_metric(rows, "Median response", "p50_response_time", "ms", :proxy),
        extract_table_metric(rows, "Avg response", "avg_response_time", "ms", :proxy),
        extract_table_metric(rows, "95th percentile", "p95_response_time", "ms", :proxy),
        extract_table_metric(rows, "Max response", "max_response_time", "ms", :proxy),
        extract_table_metric(rows, "Min response", "min_response_time", "ms", :proxy),
        extract_table_metric(rows, "Success rate", "success_rate", "%", :proxy),
        extract_table_metric(rows, "Total duration", "duration", "ms", :proxy),
        # Direct metrics (same rows, direct column)
        extract_table_metric(rows, "Successful req/s", "direct_throughput", "req/s", :direct),
        extract_table_metric(rows, "Median response", "direct_p50_response_time", "ms", :direct),
        extract_table_metric(rows, "Avg response", "direct_avg_response_time", "ms", :direct),
        extract_table_metric(rows, "95th percentile", "direct_p95_response_time", "ms", :direct),
        extract_table_metric(rows, "Max response", "direct_max_response_time", "ms", :direct),
        extract_table_metric(rows, "Min response", "direct_min_response_time", "ms", :direct),
        extract_table_metric(rows, "Success rate", "direct_success_rate", "%", :direct),
        extract_table_metric(rows, "Total duration", "direct_duration", "ms", :direct),
        # Data throughput metrics
        extract_table_metric(rows, "Data throughput", "data_throughput_mbps", "MB/s", :proxy),
        extract_table_metric(
          rows,
          "Data throughput",
          "direct_data_throughput_mbps",
          "MB/s",
          :direct
        ),
        extract_table_metric(rows, "Bytes transferred", "bytes_transferred", "MB", :proxy),
        extract_table_metric(
          rows,
          "Bytes transferred",
          "direct_bytes_transferred",
          "MB",
          :direct
        ),
        # Other
        extract_overhead(rows),
        extract_concurrency(table_text),
        extract_requests(table_text)
      ]
      |> Enum.reject(&is_nil/1)

    # Derive error rates from success rates
    derived =
      Enum.flat_map(
        [{"success_rate", "error_rate"}, {"direct_success_rate", "direct_error_rate"}],
        fn {src, dst} ->
          case Enum.find(metrics, &(&1.metric_name == src)) do
            %{value: success} -> [metric(dst, 100.0 - success, "%")]
            nil -> []
          end
        end
      )

    all_metrics = metrics ++ derived

    Enum.map(all_metrics, fn m ->
      Map.merge(m, %{scenario_number: scenario_number, scenario_name: scenario_name})
    end)
  end

  defp parse_table_rows(table_text) do
    table_text
    |> String.split("\n")
    |> Enum.filter(&String.contains?(&1, "|"))
    |> Enum.reject(&String.contains?(&1, "---"))
    |> Enum.map(fn line ->
      parts =
        line
        |> String.split("|")
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      case parts do
        [metric_name, direct, proxy, overhead] ->
          %{metric: metric_name, direct: direct, proxy: proxy, overhead: overhead}

        _ ->
          nil
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp extract_table_metric(rows, row_label, metric_name, unit, column) do
    case Enum.find(rows, &String.starts_with?(&1.metric, row_label)) do
      nil ->
        nil

      row ->
        raw = if column == :proxy, do: row.proxy, else: row.direct

        case parse_text_value(raw) do
          nil -> nil
          value -> metric(metric_name, value, unit)
        end
    end
  end

  defp extract_overhead(rows) do
    case Enum.find(rows, &String.starts_with?(&1.metric, "Successful req/s")) do
      nil ->
        nil

      row ->
        case Regex.run(~r/([\d.]+)%\s*slower/, row.overhead) do
          [_, pct] ->
            {val, _} = Float.parse(pct)
            metric("proxy_overhead_pct", val, "%")

          _ ->
            nil
        end
    end
  end

  defp extract_concurrency(table_text) do
    case Regex.run(~r/concurrency: (\d+)/, table_text) do
      [_, n] -> metric("concurrency", String.to_integer(n) * 1.0, "connections")
      _ -> nil
    end
  end

  defp extract_requests(table_text) do
    case Regex.run(~r/requests: (\d+)/, table_text) do
      [_, n] -> metric("total_requests", String.to_integer(n) * 1.0, "requests")
      _ -> nil
    end
  end

  defp parse_text_value(str) do
    str = String.trim(str)

    cond do
      String.ends_with?(str, " MB/s") ->
        case Float.parse(String.trim_trailing(str, " MB/s")) do
          {val, _} -> val
          :error -> nil
        end

      String.ends_with?(str, " MB") ->
        case Float.parse(String.trim_trailing(str, " MB")) do
          {val, _} -> val
          :error -> nil
        end

      String.ends_with?(str, " KB") ->
        case Float.parse(String.trim_trailing(str, " KB")) do
          {val, _} -> val / 1024
          :error -> nil
        end

      String.ends_with?(str, " B") ->
        case Float.parse(String.trim_trailing(str, " B")) do
          {val, _} -> val / 1_048_576
          :error -> nil
        end

      String.ends_with?(str, "%") ->
        case Float.parse(String.trim_trailing(str, "%")) do
          {val, _} -> val
          :error -> nil
        end

      String.ends_with?(str, "ms") ->
        case Float.parse(String.trim_trailing(str, "ms")) do
          {val, _} -> val
          :error -> nil
        end

      true ->
        case Float.parse(str) do
          {val, _} -> val
          :error -> nil
        end
    end
  end

  @doc """
  Parses a metrics report map into a list of structured metric records.
  Legacy fallback - prefer parse_raw_output/1 for load test output.

  ## Parameters
  - `metrics_map` - Raw metrics map from `/api/test/metrics/report` or RPC call
  - `scenario_name` - Name of the load test scenario (e.g., "Light load")
  - `scenario_number` - Number of the scenario (1-5)

  ## Returns
  List of `%{metric_name: string, value: float, unit: string}` maps.
  Returns empty list for nil or empty input.
  """
  @spec parse_metrics_report(map() | nil, String.t(), integer()) ::
          [%{metric_name: String.t(), value: float(), unit: String.t()}]
  def parse_metrics_report(nil, _scenario_name, _scenario_number), do: []

  def parse_metrics_report(metrics_map, _scenario_name, _scenario_number) when metrics_map == %{},
    do: []

  def parse_metrics_report(metrics_map, _scenario_name, _scenario_number)
      when is_map(metrics_map) do
    response_time_metrics(metrics_map) ++
      throughput_metrics(metrics_map) ++
      error_metrics(metrics_map) ++
      overhead_metrics(metrics_map) ++
      db_metrics(metrics_map)
  end

  # Response time metrics from total_request samples
  defp response_time_metrics(metrics) do
    samples = get_samples(metrics, :total_request) || get_samples(metrics, "total_request")

    case samples do
      nil ->
        []

      [] ->
        []

      samples when is_list(samples) ->
        sorted = Enum.sort(samples)
        count = length(sorted)

        # Convert from microseconds to milliseconds to match JSON parser units
        [
          metric("p50_response_time", percentile(sorted, count, 50) / 1000, "ms"),
          metric("p95_response_time", percentile(sorted, count, 95) / 1000, "ms"),
          metric("p99_response_time", percentile(sorted, count, 99) / 1000, "ms"),
          metric("max_response_time", Enum.max(sorted) / 1000, "ms"),
          metric("avg_response_time", Enum.sum(sorted) / count / 1000, "ms")
        ]
    end
  end

  # Throughput from request count and total time
  defp throughput_metrics(metrics) do
    request_count =
      (get_samples(metrics, :total_request) || get_samples(metrics, "total_request") || [])
      |> length()

    complete_samples =
      get_samples(metrics, :request_complete) || get_samples(metrics, "request_complete") || []

    compute_throughput(request_count, complete_samples) ||
      precomputed_throughput(metrics) ||
      []
  end

  defp compute_throughput(request_count, complete_samples)
       when request_count > 0 and complete_samples != [] do
    max_time_us = Enum.max(complete_samples)

    if max_time_us > 0 do
      rps = request_count / (max_time_us / 1_000_000)
      [metric("throughput_rps", rps, "req/s")]
    else
      nil
    end
  end

  defp compute_throughput(_request_count, _complete_samples), do: nil

  defp precomputed_throughput(metrics) do
    case get_value(metrics, :throughput_rps) || get_value(metrics, "throughput_rps") do
      nil -> nil
      val -> [metric("throughput_rps", val * 1.0, "req/s")]
    end
  end

  # Error rate
  defp error_metrics(metrics) do
    case get_value(metrics, :error_rate) || get_value(metrics, "error_rate") do
      nil ->
        # Compute from error_count and total_request count
        errors = get_value(metrics, :error_count) || get_value(metrics, "error_count") || 0

        total =
          (get_samples(metrics, :total_request) || get_samples(metrics, "total_request") || [])
          |> length()

        if total > 0 do
          rate = errors / total * 100
          [metric("error_rate", rate, "%")]
        else
          []
        end

      val ->
        [metric("error_rate", val * 1.0, "%")]
    end
  end

  # Overhead breakdown metrics
  defp overhead_metrics(metrics) do
    overhead_keys = [
      {:authentication, "overhead_auth"},
      {:routing_rules, "overhead_routing"},
      {:connect_setup, "overhead_connect"},
      {:broadcast_total, "overhead_broadcast"},
      {:resp_proc_total, "overhead_response"},
      {:total_request, "overhead_total"}
    ]

    Enum.flat_map(overhead_keys, fn {raw_key, metric_name} ->
      samples =
        get_samples(metrics, raw_key) || get_samples(metrics, Atom.to_string(raw_key)) || []

      case samples do
        [] ->
          []

        samples ->
          avg = Enum.sum(samples) / length(samples)
          [metric(metric_name, avg, "us")]
      end
    end)
  end

  # Database queue metrics
  defp db_metrics(metrics) do
    db_samples =
      get_samples(metrics, :db_queue_time) || get_samples(metrics, "db_queue_time") || []

    case db_samples do
      [] ->
        []

      samples ->
        sorted = Enum.sort(samples)
        count = length(sorted)
        avg = Enum.sum(sorted) / count

        [
          metric("db_queue_avg", avg, "us"),
          metric("db_queue_p95", percentile(sorted, count, 95), "us")
        ]
    end
  end

  defp get_samples(metrics, key) when is_atom(key) do
    case Map.get(metrics, key) do
      samples when is_list(samples) and samples != [] -> samples
      _ -> nil
    end
  end

  defp get_samples(metrics, key) when is_binary(key) do
    case Map.get(metrics, key) do
      samples when is_list(samples) and samples != [] -> samples
      _ -> nil
    end
  end

  defp get_value(metrics, key) do
    case Map.get(metrics, key) do
      val when is_number(val) -> val
      _ -> nil
    end
  end

  defp percentile(sorted_list, count, pct) do
    index = round(count * pct / 100) - 1
    index = max(index, 0) |> min(count - 1)
    Enum.at(sorted_list, index) * 1.0
  end

  defp metric(name, value, unit) do
    %{metric_name: name, value: value * 1.0, unit: unit}
  end
end

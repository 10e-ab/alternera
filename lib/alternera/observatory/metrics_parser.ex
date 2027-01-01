defmodule Alternera.Observatory.MetricsParser do
  @moduledoc """
  Parses performance metrics from load test output or API reports into structured
  PerformanceMetric records.

  Two parsing modes, both over load-test output:
  - `parse_json_results/1` — the JSON results file (preferred)
  - `parse_raw_output/1` — the ASCII table, when no JSON file was written

  There is no longer a mode that reads the proxy's own metrics report. It
  consumed raw sample lists keyed `:total_request`, `:request_complete`,
  `:connect_setup`, `:broadcast_total` and `:resp_proc_total`; the aggregator
  stopped producing that shape in feature 033 and three of those events lost
  their emitters back in 024. It had no callers outside its own test.
  """

  require Logger

  # A scenario's number comes from its name, never from its place in the
  # report: a run filtered with `-s 3` reports one scenario, which is still
  # scenario 3 (FR-068). The five load tiers, which the pipeline-profile
  # tables reuse, and the large-payload tables (`-P large`), whose WebSocket
  # variant says "messages" for "files". A name not listed falls back to its
  # position.
  @scenario_names %{
    "Light load" => {1, "Light load"},
    "Medium load" => {2, "Medium load"},
    "Heavy load" => {3, "Heavy load"},
    "Peak load" => {4, "Peak load"},
    "Overload" => {5, "Overload"},
    "1MB files" => {1, "1MB files"},
    "10MB files" => {2, "10MB files"},
    "50MB files" => {3, "50MB files"},
    "1MB messages" => {1, "1MB messages"},
    "10MB messages" => {2, "10MB messages"},
    "50MB messages" => {3, "50MB messages"},
    "100MB single" => {4, "100MB single"},
    "10MB concurrent" => {5, "10MB concurrent"}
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

    proxy = scenario["proxy"]
    direct = scenario["direct"]
    large_payload? = has_ttfb_metrics?(proxy) or has_ttfb_metrics?(direct)

    all =
      extract_side_metrics(proxy, large_payload?, "", "success_rate", "error_rate") ++
        extract_side_metrics(
          direct,
          large_payload?,
          "direct_",
          "direct_success_rate",
          "direct_error_rate"
        ) ++
        compute_overhead_metric(proxy, direct) ++
        extract_data_throughput(proxy, "") ++
        extract_data_throughput(direct, "direct_") ++
        extract_proxy_node(proxy) ++
        build_context_metrics(scenario)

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

  defp has_ttfb_metrics?(nil), do: false
  defp has_ttfb_metrics?(data), do: Map.has_key?(data, "ttfb_avg_ms")

  # Extract metrics for one side (proxy or direct) of a scenario.
  # prefix is "" for proxy, "direct_" for direct.
  defp extract_side_metrics(nil, _large_payload?, _prefix, _success_key, _error_key), do: []

  defp extract_side_metrics(data, large_payload?, prefix, success_key, error_key) do
    base = [
      metric("#{prefix}throughput", get_float(data, "requests_per_sec"), "req/s"),
      metric("#{prefix}error_count", get_float(data, "error_count"), "errors"),
      metric("#{prefix}duration", get_float(data, "duration_ms"), "ms")
    ]

    response_times = extract_response_times(data, large_payload?, prefix)
    base ++ response_times ++ derive_error_rate(data, success_key, error_key)
  end

  defp extract_response_times(data, true, prefix) do
    [
      metric("#{prefix}avg_response_time", get_float(data, "ttfb_avg_ms"), "ms"),
      metric("#{prefix}p95_response_time", get_float(data, "ttfb_p95_ms"), "ms"),
      metric("#{prefix}max_response_time", get_float(data, "ttfb_max_ms"), "ms"),
      metric("#{prefix}min_response_time", get_float(data, "ttfb_min_ms"), "ms")
    ]
  end

  defp extract_response_times(data, false, prefix) do
    [
      metric("#{prefix}p50_response_time", get_float(data, "median_response_ms"), "ms"),
      metric("#{prefix}avg_response_time", get_float(data, "avg_response_ms"), "ms"),
      metric("#{prefix}p95_response_time", get_float(data, "p95_response_ms"), "ms"),
      metric("#{prefix}max_response_time", get_float(data, "max_response_ms"), "ms"),
      metric("#{prefix}min_response_time", get_float(data, "min_response_ms"), "ms")
    ]
  end

  defp compute_overhead_metric(proxy, direct) when not is_nil(proxy) and not is_nil(direct) do
    direct_rps = get_float(direct, "requests_per_sec")
    proxy_rps = get_float(proxy, "requests_per_sec")

    if direct_rps > 0 do
      pct = Float.round((1.0 - proxy_rps / direct_rps) * 100.0, 1)
      [metric("proxy_overhead_pct", pct, "%")]
    else
      []
    end
  end

  defp compute_overhead_metric(_proxy, _direct), do: []

  defp extract_data_throughput(nil, _prefix), do: []

  defp extract_data_throughput(data, prefix) do
    if get_float(data, "mb_per_sec") > 0 do
      [
        metric("#{prefix}data_throughput_mbps", get_float(data, "mb_per_sec"), "MB/s"),
        metric(
          "#{prefix}bytes_transferred",
          get_float(data, "bytes_transferred") / 1_048_576,
          "MB"
        )
      ]
    else
      []
    end
  end

  # What the load test's proxy-node sampler saw DURING the proxy phase
  # (`load_test/support/proxy_sampler.exs`, written under `proxy.proxy_node`).
  # These describe the proxy, not the client's view of it, so there is no
  # `direct_` twin. A key the sampler did not write is skipped rather than
  # stored as 0 — a run made with `--no-sampler`, or against a server build
  # without the probe, must not read as "no memory growth" or "no CPU".
  #
  # `{json key, metric name, unit}`. The `_settled` CPU figures include the
  # work the proxy deferred past the end of the run (recording flush, socket
  # cleanup), which is the honest figure when a change moves work between
  # processes; both are stored because only the unsettled one is comparable
  # with runs recorded before the settled figure existed.
  @proxy_node_metrics [
    {"cpu_us_per_request", "node_cpu_us_per_request", "us"},
    {"cpu_us_per_request_settled", "node_cpu_us_per_request_settled", "us"},
    {"cpu_reductions_per_request", "node_reductions_per_request", "reductions"},
    {"cpu_reductions_per_request_settled", "node_reductions_per_request_settled", "reductions"},
    # Work the reductions leave out: pipeline steps' wall-clock time outside
    # the BEAM (WebAssembly guests, plugin hosts), how many steps per request
    # ran some, and the node's child processes' CPU. 0 is an answer here
    # (none ran); a run against a build without the counter has no key.
    {"cpu_outside_us_per_request", "node_outside_us_per_request", "us"},
    {"cpu_outside_us_per_request_settled", "node_outside_us_per_request_settled", "us"},
    {"cpu_outside_steps_per_request", "node_outside_steps_per_request", "steps"},
    {"outside_cpu_us_per_request", "node_outside_cpu_us_per_request", "us"},
    {"outside_cpu_us_per_request_settled", "node_outside_cpu_us_per_request_settled", "us"},
    {"cpu_cores_busy", "node_cores_busy", "cores"},
    {"peak_growth_mb", "node_memory_peak_growth", "MB"},
    {"peak_binary_growth_mb", "node_binary_peak_growth", "MB"},
    {"settled_growth_mb", "node_memory_settled_growth", "MB"},
    {"peak_total_mb", "node_memory_peak_total", "MB"},
    {"max_mailbox", "node_max_mailbox", "messages"},
    {"max_process_memory_mb", "node_max_process_memory", "MB"},
    {"peak_run_queue", "node_peak_run_queue", "processes"},
    {"peak_connections", "node_peak_connections", "connections"},
    {"peak_process_count", "node_peak_process_count", "processes"}
  ]

  defp extract_proxy_node(%{"proxy_node" => node}) when is_map(node) do
    sampled =
      for {json_key, name, unit} <- @proxy_node_metrics,
          value = Map.get(node, json_key),
          is_number(value) do
        metric(name, value * 1.0, unit)
      end

    sampled ++ extract_peak_recording_queue(node)
  end

  defp extract_proxy_node(_proxy), do: []

  # The deepest each recording queue got. The exchange queue is always
  # stored (0 is an answer: recording kept up); the others only when
  # the run reached them, so an HTTP run does not carry three WebSocket zeros.
  @recording_queues [
    {"exchange_buffer", "node_peak_exchange_queue", :always},
    {"connection_buffer", "node_peak_connection_queue", :when_used},
    {"websocket_message_buffer", "node_peak_ws_message_queue", :when_used},
    {"websocket_session_buffer", "node_peak_ws_session_queue", :when_used},
    {"test_execution_buffer", "node_peak_test_execution_queue", :when_used}
  ]

  defp extract_peak_recording_queue(%{"peak_buffer_queued" => queued}) when is_map(queued) do
    for {json_key, name, policy} <- @recording_queues,
        rows = Map.get(queued, json_key),
        is_number(rows),
        policy == :always or rows > 0 do
      metric(name, rows * 1.0, "rows")
    end
  end

  defp extract_peak_recording_queue(_node), do: []

  defp build_context_metrics(scenario) do
    concurrency = scenario["concurrency"] || 0
    total_requests = scenario["total_requests"] || 0
    file_size_mb = scenario["file_size_mb"]

    base = [
      metric("concurrency", concurrency * 1.0, "connections"),
      metric("total_requests", total_requests * 1.0, "requests")
    ]

    if file_size_mb && file_size_mb > 0 do
      base ++ [metric("file_size", file_size_mb * 1.0, "MB")]
    else
      base
    end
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

  # Suffix-to-multiplier mapping for text value parsing.
  # Order matters: " MB/s" must match before " MB", " KB" before " B".
  @text_value_suffixes [
    {" MB/s", 1},
    {" MB", 1},
    {" KB", 1 / 1024},
    {" B", 1 / 1_048_576},
    {"%", 1},
    {"ms", 1}
  ]

  defp parse_text_value(str) do
    str = String.trim(str)

    case find_suffix_match(str) do
      {numeric_str, multiplier} -> parse_float_with_multiplier(numeric_str, multiplier)
      nil -> parse_float_with_multiplier(str, 1)
    end
  end

  defp find_suffix_match(str) do
    Enum.find_value(@text_value_suffixes, fn {suffix, multiplier} ->
      if String.ends_with?(str, suffix) do
        {String.trim_trailing(str, suffix), multiplier}
      end
    end)
  end

  defp parse_float_with_multiplier(str, multiplier) do
    case Float.parse(str) do
      {val, _} -> val * multiplier
      :error -> nil
    end
  end

  defp metric(name, value, unit) do
    %{metric_name: name, value: value * 1.0, unit: unit}
  end
end

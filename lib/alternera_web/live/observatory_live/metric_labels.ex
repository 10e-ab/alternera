defmodule AlterneraWeb.ObservatoryLive.MetricLabels do
  @moduledoc """
  The vocabulary of load-test metric names the Observatory stores as
  `Alternera.Observatory.PerformanceMetric` rows: the label each name is
  shown under, which way is "better" when two runs are compared, and how the
  proxy-node metrics group on the run detail page.

  The run detail page and the compare page both read it, so a metric carries
  the same label in both and a new metric is classified in one place.

  The names themselves are produced by `Alternera.Observatory.MetricsParser`.
  The `node_*` ones are measured on the proxy node by the load test's sampler,
  so they have no `direct_` twin and are absent (not zero) on a run that had no
  sampler.
  """

  @labels %{
    "throughput" => "Throughput",
    "p50_response_time" => "Median Response Time",
    "avg_response_time" => "Avg Response Time",
    "p95_response_time" => "P95 Response Time",
    "p99_response_time" => "P99 Response Time",
    "max_response_time" => "Max Response Time",
    "min_response_time" => "Min Response Time",
    "error_count" => "Error Count",
    "error_rate" => "Error Rate",
    "success_rate" => "Success Rate",
    "duration" => "Duration",
    "proxy_overhead_pct" => "Proxy Overhead",
    "data_throughput_mbps" => "Data Throughput",
    "bytes_transferred" => "Bytes Transferred",
    "concurrency" => "Concurrency",
    "total_requests" => "Total Requests",
    "file_size" => "File Size",
    "throughput_rps" => "Throughput",
    "overhead_auth" => "Auth Overhead",
    "overhead_routing" => "Routing Overhead",
    "overhead_connect" => "Connect Overhead",
    "overhead_broadcast" => "Broadcast Overhead",
    "overhead_response" => "Response Overhead",
    "overhead_total" => "Total Overhead",
    "db_queue_avg" => "DB Queue Avg",
    "db_queue_p95" => "DB Queue P95",
    "node_cpu_us_per_request" => "CPU per request",
    "node_cpu_us_per_request_settled" => "CPU per request incl. clean-up",
    "node_reductions_per_request" => "Reductions per request",
    "node_reductions_per_request_settled" => "Reductions per request incl. clean-up",
    "node_outside_us_per_request" => "Outside the BEAM per request (not in reductions)",
    "node_outside_us_per_request_settled" => "Outside the BEAM per request incl. clean-up",
    "node_outside_steps_per_request" => "Steps outside the BEAM per request",
    "node_outside_cpu_us_per_request" => "Child processes' CPU per request",
    "node_outside_cpu_us_per_request_settled" =>
      "Child processes' CPU per request incl. clean-up",
    "node_cores_busy" => "Cores busy",
    "node_memory_peak_growth" => "Peak memory growth",
    "node_binary_peak_growth" => "Peak binary memory growth",
    "node_memory_settled_growth" => "Memory left over after the run",
    "node_memory_peak_total" => "Peak total memory",
    "node_max_process_memory" => "Largest process",
    "node_max_mailbox" => "Deepest mailbox",
    "node_peak_run_queue" => "Peak run queue",
    "node_peak_connections" => "Peak connections",
    "node_peak_process_count" => "Peak process count",
    "node_peak_exchange_queue" => "Peak recording queue",
    "node_peak_connection_queue" => "Peak connection queue",
    "node_peak_ws_message_queue" => "Peak WebSocket message queue",
    "node_peak_ws_session_queue" => "Peak WebSocket session queue",
    "node_peak_test_execution_queue" => "Peak test execution queue"
  }

  # An increase in one of these is a regression. Names containing
  # "response_time", "error" or "overhead" are lower-is-better too;
  # `lower_is_better?/1` matches those by substring so the `direct_`,
  # percentile and per-stage (`overhead_auth`, `overhead_total`, …) variants
  # need no entry each.
  @lower_is_better MapSet.new(~w(
    duration
    direct_duration
    node_cpu_us_per_request
    node_cpu_us_per_request_settled
    node_reductions_per_request
    node_reductions_per_request_settled
    node_memory_peak_growth
    node_binary_peak_growth
    node_memory_settled_growth
    node_memory_peak_total
    node_max_mailbox
    node_max_process_memory
    node_peak_run_queue
    node_peak_exchange_queue
    node_peak_connection_queue
    node_peak_ws_message_queue
    node_peak_ws_session_queue
    node_peak_test_execution_queue
  ))

  # Context rather than quality: these describe the load that was applied (or
  # follow directly from it), so a change is never coloured either way.
  @neutral MapSet.new(~w(
    concurrency
    total_requests
    file_size
    bytes_transferred
    direct_bytes_transferred
    node_cores_busy
    node_peak_connections
    node_peak_process_count
    node_outside_us_per_request
    node_outside_us_per_request_settled
    node_outside_steps_per_request
    node_outside_cpu_us_per_request
    node_outside_cpu_us_per_request_settled
  ))

  # The "Proxy node" block on the run detail page, in display order. A
  # `node_*` name listed nowhere here lands at the end of the last group.
  @node_groups [
    {"CPU",
     ~w(node_cpu_us_per_request node_cpu_us_per_request_settled node_reductions_per_request node_reductions_per_request_settled node_outside_us_per_request node_outside_us_per_request_settled node_outside_steps_per_request node_outside_cpu_us_per_request node_outside_cpu_us_per_request_settled node_cores_busy)},
    {"Memory",
     ~w(node_memory_peak_growth node_binary_peak_growth node_memory_settled_growth node_memory_peak_total node_max_process_memory)},
    {"Queues and load",
     ~w(node_max_mailbox node_peak_run_queue node_peak_connections node_peak_process_count node_peak_exchange_queue node_peak_connection_queue node_peak_ws_message_queue node_peak_ws_session_queue node_peak_test_execution_queue)}
  ]

  @node_prefix "node_"

  @doc """
  The label a metric name is displayed under.

  A `direct_` name takes its proxy twin's label with "(direct)" appended; an
  unknown name is humanised rather than dropped.
  """
  @spec format_metric_label(String.t()) :: String.t()
  def format_metric_label("direct_" <> base = name) do
    case Map.fetch(@labels, base) do
      {:ok, label} -> "#{label} (direct)"
      :error -> humanise(name)
    end
  end

  def format_metric_label(name) do
    Map.get_lazy(@labels, name, fn -> humanise(name) end)
  end

  @doc """
  Whether a change of `delta` in metric `name` is an improvement, a
  regression, or neither. `nil` (the metric is missing on one side) and a
  zero delta are neutral.
  """
  @spec direction(String.t(), number() | nil) :: :improved | :regressed | :neutral
  def direction(_name, nil), do: :neutral
  def direction(_name, delta) when delta == 0, do: :neutral

  def direction(name, delta) do
    cond do
      MapSet.member?(@neutral, name) -> :neutral
      lower_is_better?(name) == delta < 0 -> :improved
      true -> :regressed
    end
  end

  @doc "True for a metric measured on the proxy node (no direct counterpart)."
  @spec node_metric?(String.t()) :: boolean()
  def node_metric?(name), do: String.starts_with?(name, @node_prefix)

  @doc """
  Groups proxy-node metrics (anything with a `:metric_name`) under the
  sub-headings of the run detail page, in display order. Empty groups are
  left out.
  """
  @spec group_node_metrics([map()]) :: [{String.t(), [map()]}]
  def group_node_metrics(metrics) do
    by_name = Map.new(metrics, &{&1.metric_name, &1})
    known = MapSet.new(Enum.flat_map(@node_groups, fn {_heading, names} -> names end))

    unknown =
      metrics
      |> Enum.reject(&MapSet.member?(known, &1.metric_name))
      |> Enum.sort_by(& &1.metric_name)

    {last_heading, _names} = List.last(@node_groups)

    @node_groups
    |> Enum.map(fn {heading, names} ->
      listed = for name <- names, metric = Map.get(by_name, name), do: metric
      {heading, if(heading == last_heading, do: listed ++ unknown, else: listed)}
    end)
    |> Enum.reject(fn {_heading, grouped} -> grouped == [] end)
  end

  defp lower_is_better?(name) do
    MapSet.member?(@lower_is_better, name) or String.contains?(name, "response_time") or
      String.contains?(name, "error") or String.contains?(name, "overhead")
  end

  defp humanise(name), do: name |> String.replace("_", " ") |> String.capitalize()
end

# Common utilities for load testing
# This file is loaded via Code.require_file from the main load_test.exs

defmodule LoadTest.Common do
  @moduledoc """
  Shared formatting, analysis, and utility functions for load tests.
  """

  # Environment variable support for remote testing
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # Phase 2: Test tenant ID from environment (for header-based tenant identification)
  @test_tenant_id System.get_env("TEST_TENANT_ID")

  @run_id_key {__MODULE__, :run_id}
  @scenario_context_key {__MODULE__, :scenario_context}

  # Destination host the PROXY is asked to reach for the mock upstreams
  # (absolute-form URIs, CONNECT authority, h2c host header). Defaults to
  # "localhost"; override with LOAD_TEST_TARGET_HOST when the proxy under test
  # runs in a container or on a remote host where *its* "localhost" is not the
  # operator machine running the mocks (e.g. host.docker.internal for a local
  # Docker release container). Direct (no-proxy) baseline connections always
  # dial localhost regardless.
  @target_host System.get_env("LOAD_TEST_TARGET_HOST", "localhost")

  def proxy_host, do: @proxy_host
  def proxy_port, do: @proxy_port
  def target_host, do: @target_host

  @doc """
  Distributed-Erlang node of the proxy under test, for server-telemetry RPC.

  Resolution (027, target-aware Observatory):
    * `PROXY_NODE` set to a node name → that node
    * `PROXY_NODE` set to `"none"` (or empty) → nil, RPC skipped
    * `PROXY_NODE` unset + Observatory-driven run (`LOAD_TEST_RUN_ID` set) →
      nil — the orchestrator omits the var deliberately for targets without a
      telemetry node, and defaulting to the local node would report the WRONG
      server's telemetry for a remote target
    * `PROXY_NODE` unset, standalone invocation → the historical default
      `:"alternera@127.0.0.1"` so manual dev usage is unchanged
  """
  def proxy_node do
    case System.get_env("PROXY_NODE") do
      value when value in [nil, ""] ->
        if System.get_env("LOAD_TEST_RUN_ID") do
          nil
        else
          :"alternera@127.0.0.1"
        end

      "none" ->
        nil

      value ->
        String.to_atom(value)
    end
  end

  @doc """
  Connects to the proxy node, or returns false (with a notice) when no node
  is configured. Callers keep their existing `case ... true -> / _ ->` shape.
  """
  def connect_proxy(nil) do
    IO.puts("⚠️  No PROXY_NODE configured - skipping server RPC (telemetry unavailable)")
    false
  end

  def connect_proxy(node), do: Node.connect(node)

  @doc """
  Returns the unique run ID for this load-test invocation. Honors
  `LOAD_TEST_RUN_ID` from the environment (set by Observatory so the
  `x-load-test-run-id` header on every exchange matches the Observatory
  TestRun row), otherwise generates one on first access.
  """
  def run_id do
    case :persistent_term.get(@run_id_key, nil) do
      nil ->
        id =
          case System.get_env("LOAD_TEST_RUN_ID") do
            v when is_binary(v) and v != "" ->
              v

            _ ->
              "lt_" <>
                (:crypto.strong_rand_bytes(6) |> Base.hex_encode32(case: :lower, padding: false))
          end

        :persistent_term.put(@run_id_key, id)
        id

      id ->
        id
    end
  end

  @doc """
  Set the active scenario context. Subsequent `get_test_headers/0` calls will
  include these as `x-load-test-*` request headers so the server logs can be
  correlated back to a specific scenario / mode.

  Pass `nil` to clear.

  NOTE: `:persistent_term.put/2` triggers a global GC. Only call this
  between scenarios (where we already pause for socket cleanup), never on
  the per-request hot path.

  The `_ = run_id()` call below is belt-and-suspenders: `load_test.exs`
  realises the run id at script startup (before any Tasks spawn), so
  workers already observe the same id. The call here guards against a
  future refactor that reorders startup.
  """
  def set_scenario_context(nil) do
    :persistent_term.erase(@scenario_context_key)
    :ok
  end

  def set_scenario_context(%{} = ctx) do
    _ = run_id()
    :persistent_term.put(@scenario_context_key, ctx)
    :ok
  end

  @doc """
  Get the active scenario context (or %{} if none set).
  """
  def get_scenario_context do
    :persistent_term.get(@scenario_context_key, %{})
  end

  @doc """
  Get test headers for remote testing.
  Returns list of headers to include in all test requests:
    - `x-test-tenant-id` (if `TEST_TENANT_ID` env var is set)
    - `x-load-test-run-id` and any `x-load-test-*` keys from the active
      scenario context, so individual requests can be identified in the
      proxy/server logs.

  Seven of these are searchable by name on the proxy's Search page —
  `x-load-test-run-id`, `-protocol`, `-size`, `-scenario`, and for a
  pipeline run `-door`, `-pipeline-profile` and `-pipeline-mode` map to the
  `load_test_*` fields in `Alternera.Search.QueryBuilder`.
  Renaming a context key here silently drops its field's matches for
  every run that follows, so change both ends together.
  """
  def get_test_headers do
    tenant_headers =
      if @test_tenant_id, do: [{"x-test-tenant-id", @test_tenant_id}], else: []

    scenario_headers =
      get_scenario_context()
      |> Enum.map(fn {k, v} -> {"x-load-test-#{k}", to_string(v)} end)

    [{"x-load-test-run-id", run_id()} | tenant_headers ++ scenario_headers] ++
      LoadTest.Setup.profile_headers()
  end

  @doc """
  Check if the proxy server is available on the configured port.
  """
  def check_proxy do
    case :gen_tcp.connect(
           String.to_charlist(@proxy_host),
           @proxy_port,
           [:binary, active: false],
           1000
         ) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _} ->
        false
    end
  end

  @doc """
  Analyze results from worker tasks and compute statistics.
  """
  def analyze_results(worker_results, duration, total_requests, extra_stats \\ %{}) do
    all_results = List.flatten(worker_results)
    success_count = Enum.count(all_results, &(&1.status == :success))
    error_count = Enum.count(all_results, &(&1.status == :error))
    errors = Enum.filter(all_results, &(&1.status == :error))

    response_stats = compute_response_stats(all_results)
    total_bytes = sum_success_bytes(all_results)
    {requests_per_sec, mb_per_sec} = compute_throughput(success_count, total_bytes, duration)

    base_stats =
      %{
        duration: duration,
        success_rate: compute_success_rate(success_count, total_requests),
        requests_per_sec: Float.round(requests_per_sec / 1, 1),
        error_count: error_count,
        error_breakdown: build_error_breakdown(errors, error_count),
        bytes_transferred: total_bytes,
        mb_per_sec: Float.round(mb_per_sec, 3)
      }
      |> Map.merge(response_stats)
      |> Map.put(:over_time, over_time(all_results))

    Map.merge(base_stats, extra_stats)
  end

  @time_slices 10

  # Throughput and median response time in ten equal parts of the run, in order:
  # a long run that slows down as something fills up shows it here, where the
  # average hides it. Empty for results without `:ended_at`.
  defp over_time(results) do
    ended = for %{status: :success, ended_at: at, response_time: ms} <- results, do: {at, ms}

    if ended == [] do
      []
    else
      first = ended |> Enum.map(fn {at, ms} -> at - ms end) |> Enum.min()
      last = ended |> Enum.map(&elem(&1, 0)) |> Enum.max()
      slice_ms = max(last - first, 1) / @time_slices

      slices =
        Enum.group_by(
          ended,
          fn {at, _ms} -> min(trunc((at - first) / slice_ms), @time_slices - 1) end,
          &elem(&1, 1)
        )

      for i <- 0..(@time_slices - 1) do
        times = slices |> Map.get(i, []) |> Enum.sort()

        %{
          from_sec: Float.round(i * slice_ms / 1000, 1),
          requests_per_sec: round(length(times) / slice_ms * 1000),
          median_response: Enum.at(times, div(length(times), 2)) || 0
        }
      end
    end
  end

  @doc "Prints `:over_time` of a scenario's stats, for a run of several iterations."
  def print_over_time(%{over_time: [_ | _] = slices}) do
    IO.puts("      Over time (from second: req/s, median ms):")

    for s <- slices,
        do:
          IO.puts("        #{s.from_sec}s: #{s.requests_per_sec} req/s, #{s.median_response} ms")

    :ok
  end

  def print_over_time(_stats), do: :ok

  defp compute_response_stats(all_results) do
    response_times =
      all_results
      |> Enum.filter(&(&1.status == :success))
      |> Enum.map(&Map.get(&1, :response_time))
      |> Enum.sort()

    %{
      avg_response: Float.round(avg_or_zero(response_times) / 1, 1),
      median_response: Enum.at(response_times, div(length(response_times), 2)) || 0,
      p95_response: Enum.at(response_times, round(length(response_times) * 0.95) - 1) || 0,
      min_response: List.first(response_times) || 0,
      max_response: List.last(response_times) || 0
    }
  end

  defp avg_or_zero([]), do: 0
  defp avg_or_zero(times), do: Enum.sum(times) / length(times)

  defp sum_success_bytes(all_results) do
    all_results
    |> Enum.filter(&(&1.status == :success))
    |> Enum.reduce(0, fn r, acc -> acc + (Map.get(r, :bytes_received) || 0) end)
  end

  defp compute_throughput(success_count, total_bytes, duration) do
    # Use actual duration for req/s, but ensure minimum of 100ms to avoid division issues
    duration_sec = max(duration, 100) / 1000
    requests_per_sec = success_count / duration_sec
    mb_per_sec = if duration_sec > 0, do: total_bytes / 1_048_576 / duration_sec, else: 0.0
    {requests_per_sec, mb_per_sec}
  end

  defp compute_success_rate(_success, 0), do: 0.0

  defp compute_success_rate(success_count, total_requests) do
    Float.round(success_count / total_requests * 100.0, 1)
  end

  defp build_error_breakdown(_errors, 0), do: []

  defp build_error_breakdown(errors, _count) do
    errors
    |> Enum.group_by(fn e ->
      type = e[:error_type] || :unknown
      msg = e[:error] || e[:reason] || "unspecified"
      {type, msg}
    end)
    |> Enum.map(&format_error_group/1)
    |> Enum.sort_by(& &1.count, :desc)
  end

  defp format_error_group({{type, msg}, instances}) do
    %{
      type: type,
      message: msg,
      count: length(instances),
      ports: instances |> Enum.map(&Map.get(&1, :port)) |> Enum.uniq() |> Enum.take(3),
      port_counts_at_error:
        instances |> Enum.map(&Map.get(&1, :port_count_at_error)) |> Enum.reject(&is_nil/1),
      endpoints: instances |> Enum.map(&Map.get(&1, :endpoint)) |> Enum.uniq() |> Enum.take(3)
    }
  end

  @doc """
  Calculate statistics for a list of times (percentiles, avg, etc).
  """
  def calculate_percentiles(times) when times == [], do: %{avg: 0, min: 0, max: 0, p95: 0}

  def calculate_percentiles(times) do
    sorted = Enum.sort(times)
    len = length(sorted)

    %{
      avg: Float.round(Enum.sum(sorted) / len, 1),
      min: List.first(sorted),
      max: List.last(sorted),
      p95: Enum.at(sorted, round(len * 0.95) - 1) || List.last(sorted)
    }
  end

  # =============================================================================
  # Formatting Functions
  # =============================================================================

  def format_row(columns) do
    [c1, c2, c3, c4] = columns

    "| #{String.pad_trailing(c1, 18)} | #{String.pad_trailing(c2, 15)} | #{String.pad_trailing(c3, 15)} | #{String.pad_trailing(c4, 15)} |"
  end

  def format_number(num) when is_float(num) do
    :erlang.float_to_binary(num, decimals: 1)
  end

  def format_number(num), do: "#{num}"

  def format_bytes(bytes) when bytes >= 1_048_576 do
    "#{:erlang.float_to_binary(bytes / 1_048_576, decimals: 1)} MB"
  end

  def format_bytes(bytes) when bytes >= 1024 do
    "#{:erlang.float_to_binary(bytes / 1024, decimals: 1)} KB"
  end

  def format_bytes(bytes), do: "#{bytes} B"

  @doc """
  Format overhead as absolute difference (more meaningful for latency).
  """
  def format_overhead(direct, proxy) when is_number(direct) and is_number(proxy) do
    diff = proxy - direct

    cond do
      diff < 0 -> "#{abs(round(diff))}ms faster"
      diff == 0 -> "same"
      true -> "+#{round(diff)}ms"
    end
  end

  def format_overhead(_, _), do: "-"

  @doc """
  Format requests/sec overhead (higher = better).
  """
  def format_rps_overhead(direct, proxy)
      when is_number(direct) and is_number(proxy) and direct > 0 do
    percent_change = (proxy - direct) / direct * 100

    cond do
      percent_change > 0 ->
        "+#{:erlang.float_to_binary(percent_change, decimals: 1)}% faster"

      percent_change < 0 ->
        "#{:erlang.float_to_binary(abs(percent_change), decimals: 1)}% slower"

      true ->
        "same"
    end
  end

  def format_rps_overhead(_, _), do: "-"

  @doc """
  Format duration overhead (lower = better).
  """
  def format_duration_overhead(direct, proxy) when is_number(direct) and is_number(proxy) do
    diff = proxy - direct

    cond do
      diff < 0 -> "#{abs(round(diff))}ms faster"
      diff == 0 -> "same"
      true -> "+#{round(diff)}ms slower"
    end
  end

  def format_duration_overhead(_, _), do: "-"

  # =============================================================================
  # Display Functions
  # =============================================================================

  def display_header(protocol) do
    IO.puts("\n")
    IO.puts(String.duplicate("=", 100))
    IO.puts("📊 #{display_header_title(protocol)}")
    IO.puts(String.duplicate("=", 100))
  end

  defp display_header_title(:http), do: "HTTP PERFORMANCE COMPARISON RESULTS"
  defp display_header_title(:https), do: "HTTPS PERFORMANCE COMPARISON RESULTS"
  defp display_header_title(:http2), do: "HTTP/2 INBOUND PERFORMANCE COMPARISON RESULTS"
  defp display_header_title(:http2c), do: "HTTP/2 CLEARTEXT (h2c) PERFORMANCE COMPARISON RESULTS"

  defp display_header_title(:http1_http2),
    do: "HTTP/1 → HTTP/2 OUTBOUND PERFORMANCE COMPARISON RESULTS"

  defp display_header_title(:http2_http1),
    do: "HTTP/2 → HTTP/1 OUTBOUND PERFORMANCE COMPARISON RESULTS"

  defp display_header_title(:https1_https2),
    do: "HTTPS/1 → HTTP/2 OUTBOUND PERFORMANCE COMPARISON RESULTS"

  defp display_header_title(:https2_https1),
    do: "HTTPS/2 → HTTP/1 OUTBOUND PERFORMANCE COMPARISON RESULTS"

  defp display_header_title(:websocket), do: "WEBSOCKET PERFORMANCE COMPARISON RESULTS"

  defp display_header_title(:websocket_tls),
    do: "WEBSOCKET TLS (wss) PERFORMANCE COMPARISON RESULTS"

  defp display_header_title(:http_passthrough),
    do: "HTTP PASSTHROUGH PERFORMANCE COMPARISON RESULTS"

  defp display_header_title(:https_passthrough),
    do: "HTTPS PASSTHROUGH PERFORMANCE COMPARISON RESULTS"

  def display_scenario_header(name, concurrency, total, num_ports) do
    IO.puts("\n### #{name}: #{concurrency} concurrent, #{total} requests, #{num_ports} ports")
    IO.puts(String.duplicate("-", 80))
  end

  def display_table_header(protocol) do
    IO.puts(format_row(["Metric", direct_table_label(protocol), "Via Proxy", "Overhead"]))
    IO.puts(String.duplicate("-", 80))
  end

  defp direct_table_label(:http), do: "Direct HTTP"
  defp direct_table_label(:https), do: "Direct HTTPS"
  defp direct_table_label(:http2), do: "Direct HTTP/2"
  defp direct_table_label(:http2c), do: "Direct h2c"
  defp direct_table_label(:http1_http2), do: "Direct HTTPS/1"
  defp direct_table_label(:http2_http1), do: "Direct HTTP/2"
  defp direct_table_label(:https1_https2), do: "Direct HTTPS/1"
  defp direct_table_label(:https2_https1), do: "Direct HTTP/2"
  defp direct_table_label(:websocket), do: "Direct WS"
  defp direct_table_label(:websocket_tls), do: "Direct WSS"
  defp direct_table_label(:http_passthrough), do: "Direct HTTP"
  defp direct_table_label(:https_passthrough), do: "Direct HTTPS"

  def display_basic_metrics(direct, proxy) do
    print_rps_row(direct, proxy)
    print_success_rate_row(direct, proxy)
    print_response_time_rows(direct, proxy)
    print_duration_row(direct, proxy)
    print_throughput_rows(direct, proxy)

    if Map.has_key?(direct, :ttfb_avg), do: display_ttfb_metrics(direct, proxy)

    # No `proxy &&` guard: the only caller matches on `not is_nil(proxy)` and
    # every row above already dereferences it (proxy.requests_per_sec, …), so
    # the guard is dead code the type checker now flags.
    if direct[:integrity_verified] || proxy[:integrity_verified] do
      display_integrity_metrics(direct, proxy)
    end

    maybe_warn_success_rate_divergence(direct, proxy)
  end

  defp print_rps_row(direct, proxy) do
    rps_overhead =
      if direct.success_rate > 0 and proxy.success_rate > 0 do
        format_rps_overhead(direct.requests_per_sec, proxy.requests_per_sec)
      else
        "-"
      end

    IO.puts(
      format_row([
        "Successful req/s",
        format_rps_value(direct.requests_per_sec, direct.success_rate),
        format_rps_value(proxy.requests_per_sec, proxy.success_rate),
        rps_overhead
      ])
    )
  end

  defp print_success_rate_row(direct, proxy) do
    IO.puts(
      format_row([
        "Success rate",
        "#{direct.success_rate}%",
        "#{proxy.success_rate}%",
        "-"
      ])
    )
  end

  defp print_response_time_rows(direct, proxy) do
    if proxy.min_response > 0 and direct.min_response > 0 do
      print_response_row(
        "Min response",
        direct.min_response,
        direct.success_rate,
        proxy.min_response,
        proxy.success_rate,
        format_overhead(direct.min_response, proxy.min_response)
      )
    end

    print_optional_response_row(
      "Median response",
      direct,
      proxy,
      &Map.fetch!(&1, :median_response)
    )

    print_optional_response_row("Avg response", direct, proxy, &Map.fetch!(&1, :avg_response))
    print_optional_response_row("95th percentile", direct, proxy, &Map.fetch!(&1, :p95_response))
    print_optional_response_row("Max response", direct, proxy, &Map.fetch!(&1, :max_response))
  end

  defp print_optional_response_row(label, direct, proxy, getter) do
    direct_val = getter.(direct)
    proxy_val = getter.(proxy)

    if direct_val > 0 or proxy_val > 0 do
      overhead =
        if direct.success_rate > 0 and proxy.success_rate > 0 do
          format_overhead(direct_val, proxy_val)
        else
          "-"
        end

      print_response_row(
        label,
        direct_val,
        direct.success_rate,
        proxy_val,
        proxy.success_rate,
        overhead
      )
    end
  end

  defp print_response_row(label, direct_val, direct_rate, proxy_val, proxy_rate, overhead) do
    IO.puts(
      format_row([
        label,
        format_time_value(direct_val, direct_rate),
        format_time_value(proxy_val, proxy_rate),
        overhead
      ])
    )
  end

  defp print_duration_row(direct, proxy) do
    IO.puts(
      format_row([
        "Total duration",
        "#{direct.duration}ms",
        "#{proxy.duration}ms",
        format_duration_overhead(direct.duration, proxy.duration)
      ])
    )
  end

  defp print_throughput_rows(direct, proxy) do
    direct_bytes = Map.get(direct, :bytes_transferred, 0)
    proxy_bytes = Map.get(proxy, :bytes_transferred, 0)

    if direct_bytes > 0 or proxy_bytes > 0 do
      direct_mbps = Map.get(direct, :mb_per_sec, 0.0)
      proxy_mbps = Map.get(proxy, :mb_per_sec, 0.0)

      IO.puts(
        format_row([
          "Data throughput",
          "#{:erlang.float_to_binary(direct_mbps, decimals: 2)} MB/s",
          "#{:erlang.float_to_binary(proxy_mbps, decimals: 2)} MB/s",
          format_throughput_overhead(direct_mbps, proxy_mbps)
        ])
      )

      IO.puts(
        format_row([
          "Bytes transferred",
          format_bytes(direct_bytes),
          format_bytes(proxy_bytes),
          "-"
        ])
      )
    end
  end

  defp format_throughput_overhead(direct_mbps, proxy_mbps)
       when direct_mbps > 0 and proxy_mbps > 0 do
    pct = (1.0 - proxy_mbps / direct_mbps) * 100.0

    cond do
      pct > 0 -> "#{:erlang.float_to_binary(pct, decimals: 1)}% slower"
      pct < 0 -> "#{:erlang.float_to_binary(abs(pct), decimals: 1)}% faster"
      true -> "same"
    end
  end

  defp format_throughput_overhead(_, _), do: "-"

  defp maybe_warn_success_rate_divergence(direct, proxy) do
    rate_diff = abs(direct.success_rate - proxy.success_rate)

    if rate_diff > 20 do
      IO.puts("")

      IO.puts(
        "  ⚠️  Success rates differ by #{Float.round(rate_diff, 1)}% - comparison may be misleading"
      )

      explain_rate_divergence(direct.success_rate, proxy.success_rate)
    end
  end

  defp explain_rate_divergence(direct_rate, proxy_rate) when direct_rate < proxy_rate do
    IO.puts("     Direct connections hitting resource limits (port exhaustion)")
    IO.puts("     Proxy provides connection pooling advantage at high concurrency")
  end

  defp explain_rate_divergence(direct_rate, proxy_rate) when proxy_rate < direct_rate do
    IO.puts("     Proxy may be overloaded or hitting connection limits")
  end

  defp explain_rate_divergence(_, _), do: :ok

  # Show "N/A" when 0% success rate. Guarded with `== 0` rather than matched on
  # the literal 0.0: a literal only matches +0.0, missing -0.0 and integer 0.
  defp format_rps_value(_rate, success_rate) when success_rate == 0, do: "N/A"
  defp format_rps_value(rate, _success_rate), do: format_number(rate)

  defp format_time_value(_time, success_rate) when success_rate == 0, do: "N/A"
  defp format_time_value(time, _success_rate), do: "#{time}ms"

  def display_errors(label, results) do
    if results.error_count > 0 do
      IO.puts("\n  ⚠️  #{label} errors (#{results.error_count} total):")

      if results.error_breakdown == [] do
        IO.puts("      (error details not captured)")
      else
        Enum.each(results.error_breakdown, &print_error_entry/1)
      end
    end
  end

  defp print_error_entry(error) do
    type = error.type || "unknown"
    # Truncate long error messages for readability
    msg = error.message |> to_string() |> String.slice(0, 100)
    IO.puts("      - #{type}: #{msg} (#{error.count}x)")

    print_affected_ports(error[:ports] || [])
    print_port_counts(error[:port_counts_at_error] || [])
  end

  defp print_affected_ports([]), do: :ok
  defp print_affected_ports([nil]), do: :ok

  defp print_affected_ports(ports) do
    port_str = ports |> Enum.reject(&is_nil/1) |> Enum.map_join(", ", &to_string/1)

    if port_str != "", do: IO.puts("        → affected ports: #{port_str}")
  end

  defp print_port_counts([]), do: :ok

  defp print_port_counts(port_counts) do
    min_pc = Enum.min(port_counts)
    max_pc = Enum.max(port_counts)
    avg_pc = div(Enum.sum(port_counts), length(port_counts))
    IO.puts("        → BEAM ports at error time: min=#{min_pc}, avg=#{avg_pc}, max=#{max_pc}")
  end

  def display_no_proxy_metrics(direct) do
    rps = if direct.success_rate == 0.0, do: "N/A", else: format_number(direct.requests_per_sec)
    avg = if direct.success_rate == 0.0, do: "N/A", else: "#{direct.avg_response}ms"

    IO.puts(format_row(["Successful req/s", rps, "N/A", "N/A"]))
    IO.puts(format_row(["Success rate", "#{direct.success_rate}%", "N/A", "N/A"]))
    IO.puts(format_row(["Avg response", avg, "N/A", "N/A"]))
    IO.puts(format_row(["Total duration", "#{direct.duration}ms", "N/A", "N/A"]))

    direct_bytes = Map.get(direct, :bytes_transferred, 0)

    if direct_bytes > 0 do
      direct_mbps = Map.get(direct, :mb_per_sec, 0.0)

      IO.puts(
        format_row([
          "Data throughput",
          "#{:erlang.float_to_binary(direct_mbps, decimals: 2)} MB/s",
          "N/A",
          "N/A"
        ])
      )

      IO.puts(format_row(["Bytes transferred", format_bytes(direct_bytes), "N/A", "N/A"]))
    end

    # TTFB section (only for large payloads)
    if Map.has_key?(direct, :ttfb_avg) do
      display_no_proxy_ttfb_metrics(direct)
    end

    # Integrity section
    if direct[:integrity_verified] do
      display_no_proxy_integrity_metrics(direct)
    end
  end

  # =============================================================================
  # Large Payload Display Functions (TTFB, Integrity)
  # =============================================================================

  def display_ttfb_metrics(direct, proxy) do
    IO.puts(String.duplicate("-", 80))
    IO.puts("Time to First Byte (TTFB):")

    IO.puts(
      format_row([
        "TTFB avg",
        "#{direct.ttfb_avg}ms",
        "#{proxy.ttfb_avg}ms",
        format_overhead(direct.ttfb_avg, proxy.ttfb_avg)
      ])
    )

    IO.puts(
      format_row([
        "TTFB min",
        "#{direct.ttfb_min}ms",
        "#{proxy.ttfb_min}ms",
        format_overhead(direct.ttfb_min, proxy.ttfb_min)
      ])
    )

    IO.puts(
      format_row([
        "TTFB p95",
        "#{direct.ttfb_p95}ms",
        "#{proxy.ttfb_p95}ms",
        format_overhead(direct.ttfb_p95, proxy.ttfb_p95)
      ])
    )

    IO.puts(
      format_row([
        "TTFB max",
        "#{direct.ttfb_max}ms",
        "#{proxy.ttfb_max}ms",
        format_overhead(direct.ttfb_max, proxy.ttfb_max)
      ])
    )
  end

  def display_no_proxy_ttfb_metrics(direct) do
    IO.puts(String.duplicate("-", 80))
    IO.puts("Time to First Byte (TTFB):")
    IO.puts(format_row(["TTFB avg", "#{direct.ttfb_avg}ms", "N/A", "N/A"]))
    IO.puts(format_row(["TTFB min", "#{direct.ttfb_min}ms", "N/A", "N/A"]))
    IO.puts(format_row(["TTFB p95", "#{direct.ttfb_p95}ms", "N/A", "N/A"]))
    IO.puts(format_row(["TTFB max", "#{direct.ttfb_max}ms", "N/A", "N/A"]))
  end

  def display_integrity_metrics(direct, proxy) do
    if direct[:integrity_verified] || (proxy && proxy[:integrity_verified]) do
      IO.puts(String.duplicate("-", 80))

      # Through the proxy a body pipeline profile rewrites the payload: its
      # marks are checked there instead of its hash (LargeFileClient).
      proxy_check = if LoadTest.Setup.profile_body_marks(), do: "marks", else: "SHA256"
      IO.puts("Payload Integrity Verification (direct: SHA256, proxy: #{proxy_check}):")

      direct_status =
        if direct[:integrity_verified] do
          if direct.integrity_invalid_count == 0 do
            "✅ #{direct.integrity_valid_count}/#{direct.integrity_valid_count} valid"
          else
            "❌ #{direct.integrity_invalid_count} CORRUPTED"
          end
        else
          "Not verified"
        end

      proxy_status =
        if proxy[:integrity_verified] do
          if proxy.integrity_invalid_count == 0 do
            "✅ #{proxy.integrity_valid_count}/#{proxy.integrity_valid_count} valid"
          else
            "❌ #{proxy.integrity_invalid_count} CORRUPTED"
          end
        else
          "Not verified"
        end

      IO.puts(format_row(["Integrity check", direct_status, proxy_status, "-"]))
    end
  end

  def display_no_proxy_integrity_metrics(direct) do
    IO.puts(String.duplicate("-", 80))
    IO.puts("Payload Integrity Verification (SHA256):")

    status =
      if direct.integrity_invalid_count == 0 do
        "✅ #{direct.integrity_valid_count}/#{direct.integrity_valid_count} valid"
      else
        "❌ #{direct.integrity_invalid_count} CORRUPTED"
      end

    IO.puts(format_row(["Integrity check", status, "N/A", "N/A"]))
  end

  def display_large_summary(protocol) do
    IO.puts("\n💡 LARGE FILE TRANSFER SUMMARY:")
    IO.puts("   Primary metric: Throughput (MB/s)")
    IO.puts("   Secondary metric: Time to First Byte (TTFB)")

    case protocol do
      :http ->
        IO.puts("\n   HTTP large file transfer includes:")
        IO.puts("   - Request/response processing overhead")
        IO.puts("   - Body streaming and recording")

      :https ->
        IO.puts("\n   HTTPS large file transfer includes:")
        IO.puts("   - SSL termination overhead")
        IO.puts("   - Certificate generation (first request per domain)")
        IO.puts("   - Encryption/decryption of all data")

      :http2 ->
        IO.puts("\n   HTTP/2 large file transfer includes:")
        IO.puts("   - Stream multiplexing")
        IO.puts("   - Flow control management")
        IO.puts("   - Header compression (HPACK)")

      _ ->
        :ok
    end

    IO.puts("\n   📌 Key observations:")
    IO.puts("   - TTFB shows streaming latency (when data starts flowing)")
    IO.puts("   - MB/s shows sustained throughput")
    IO.puts("   - Large overhead indicates store-and-forward vs true streaming")
  end
end

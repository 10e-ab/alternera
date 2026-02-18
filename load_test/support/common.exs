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

  def proxy_host, do: @proxy_host
  def proxy_port, do: @proxy_port

  @doc """
  Get test headers for remote testing.
  Returns list of headers to include in all test requests.
  """
  def get_test_headers do
    if @test_tenant_id do
      [{"x-test-tenant-id", @test_tenant_id}]
    else
      []
    end
  end

  @doc """
  Check if the proxy server is available on the configured port.
  """
  def check_proxy do
    case :gen_tcp.connect(String.to_charlist(@proxy_host), @proxy_port, [:binary, active: false], 1000) do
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

    # Only use successful response times for metrics (failed requests have 0ms times)
    response_times =
      all_results
      |> Enum.filter(&(&1.status == :success))
      |> Enum.map(&Map.get(&1, :response_time))
      |> Enum.sort()

    avg_response =
      if length(response_times) > 0 do
        Enum.sum(response_times) / length(response_times)
      else
        0
      end

    median_response = Enum.at(response_times, div(length(response_times), 2)) || 0
    p95_response = Enum.at(response_times, round(length(response_times) * 0.95) - 1) || 0
    min_response = List.first(response_times) || 0
    max_response = List.last(response_times) || 0

    # Use actual duration for req/s, but ensure minimum of 100ms to avoid division issues
    effective_duration = max(duration, 100)
    requests_per_sec = success_count / (effective_duration / 1000)

    error_breakdown =
      if error_count > 0 do
        errors
        |> Enum.group_by(fn e ->
          type = e[:error_type] || :unknown
          msg = e[:error] || e[:reason] || "unspecified"
          {type, msg}
        end)
        |> Enum.map(fn {{type, msg}, instances} ->
          # Get sample ports/endpoints for debugging
          sample_ports = instances |> Enum.map(&Map.get(&1, :port)) |> Enum.uniq() |> Enum.take(3)

          %{
            type: type,
            message: msg,
            count: length(instances),
            ports: sample_ports,
            endpoints:
              instances |> Enum.map(&Map.get(&1, :endpoint)) |> Enum.uniq() |> Enum.take(3)
          }
        end)
        |> Enum.sort_by(& &1.count, :desc)
      else
        []
      end

    success_rate =
      if total_requests > 0 do
        Float.round(success_count / total_requests * 100.0, 1)
      else
        0.0
      end

    base_stats = %{
      duration: duration,
      success_rate: success_rate,
      requests_per_sec: Float.round(requests_per_sec / 1, 1),
      min_response: min_response,
      avg_response: Float.round(avg_response / 1, 1),
      median_response: median_response,
      p95_response: p95_response,
      max_response: max_response,
      error_count: error_count,
      error_breakdown: error_breakdown
    }

    Map.merge(base_stats, extra_stats)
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
    title =
      case protocol do
        :http -> "HTTP PERFORMANCE COMPARISON RESULTS"
        :https -> "HTTPS PERFORMANCE COMPARISON RESULTS"
        :http2 -> "HTTP/2 INBOUND PERFORMANCE COMPARISON RESULTS"
        :http1_http2 -> "HTTP/1 → HTTP/2 OUTBOUND PERFORMANCE COMPARISON RESULTS"
        :http2_http1 -> "HTTP/2 → HTTP/1 OUTBOUND PERFORMANCE COMPARISON RESULTS"
        :https1_https2 -> "HTTPS/1 → HTTP/2 OUTBOUND PERFORMANCE COMPARISON RESULTS"
        :https2_https1 -> "HTTPS/2 → HTTP/1 OUTBOUND PERFORMANCE COMPARISON RESULTS"
        :websocket -> "WEBSOCKET PERFORMANCE COMPARISON RESULTS"
        :http_passthrough -> "HTTP PASSTHROUGH PERFORMANCE COMPARISON RESULTS"
        :https_passthrough -> "HTTPS PASSTHROUGH PERFORMANCE COMPARISON RESULTS"
      end

    IO.puts("\n")
    IO.puts(String.duplicate("=", 100))
    IO.puts("📊 #{title}")
    IO.puts(String.duplicate("=", 100))
  end

  def display_scenario_header(name, concurrency, total, num_ports) do
    IO.puts("\n### #{name}: #{concurrency} concurrent, #{total} requests, #{num_ports} ports")
    IO.puts(String.duplicate("-", 80))
  end

  def display_table_header(protocol) do
    direct_label =
      case protocol do
        :http -> "Direct HTTP"
        :https -> "Direct HTTPS"
        :http2 -> "Direct HTTP/2"
        :http1_http2 -> "Direct HTTPS/1"
        :http2_http1 -> "Direct HTTP/2"
        :https1_https2 -> "Direct HTTPS/1"
        :https2_https1 -> "Direct HTTP/2"
        :websocket -> "Direct WS"
        :http_passthrough -> "Direct HTTP"
        :https_passthrough -> "Direct HTTPS"
      end

    IO.puts(format_row(["Metric", direct_label, "Via Proxy", "Overhead"]))
    IO.puts(String.duplicate("-", 80))
  end

  def display_basic_metrics(direct, proxy) do
    # Helper to format req/s - show "N/A" when 0% success rate
    format_rps = fn rate, success_rate ->
      if success_rate == 0.0, do: "N/A", else: format_number(rate)
    end

    # Helper to format response time - show "N/A" when no successful requests
    format_time = fn time, success_rate ->
      if success_rate == 0.0, do: "N/A", else: "#{time}ms"
    end

    # Calculate overhead only if both have meaningful data
    rps_overhead =
      if direct.success_rate > 0 and proxy.success_rate > 0 do
        format_rps_overhead(direct.requests_per_sec, proxy.requests_per_sec)
      else
        "-"
      end

    IO.puts(
      format_row([
        "Successful req/s",
        format_rps.(direct.requests_per_sec, direct.success_rate),
        format_rps.(proxy.requests_per_sec, proxy.success_rate),
        rps_overhead
      ])
    )

    IO.puts(
      format_row([
        "Success rate",
        "#{direct.success_rate}%",
        "#{proxy.success_rate}%",
        "-"
      ])
    )

    # Only show response time metrics if there are successful requests
    if proxy.min_response > 0 and direct.min_response > 0 do
      IO.puts(
        format_row([
          "Min response",
          format_time.(direct.min_response, direct.success_rate),
          format_time.(proxy.min_response, proxy.success_rate),
          format_overhead(direct.min_response, proxy.min_response)
        ])
      )
    end

    if direct.median_response > 0 or proxy.median_response > 0 do
      overhead =
        if direct.success_rate > 0 and proxy.success_rate > 0 do
          format_overhead(direct.median_response, proxy.median_response)
        else
          "-"
        end

      IO.puts(
        format_row([
          "Median response",
          format_time.(direct.median_response, direct.success_rate),
          format_time.(proxy.median_response, proxy.success_rate),
          overhead
        ])
      )
    end

    if direct.avg_response > 0 or proxy.avg_response > 0 do
      overhead =
        if direct.success_rate > 0 and proxy.success_rate > 0 do
          format_overhead(direct.avg_response, proxy.avg_response)
        else
          "-"
        end

      IO.puts(
        format_row([
          "Avg response",
          format_time.(direct.avg_response, direct.success_rate),
          format_time.(proxy.avg_response, proxy.success_rate),
          overhead
        ])
      )
    end

    if direct.p95_response > 0 or proxy.p95_response > 0 do
      overhead =
        if direct.success_rate > 0 and proxy.success_rate > 0 do
          format_overhead(direct.p95_response, proxy.p95_response)
        else
          "-"
        end

      IO.puts(
        format_row([
          "95th percentile",
          format_time.(direct.p95_response, direct.success_rate),
          format_time.(proxy.p95_response, proxy.success_rate),
          overhead
        ])
      )
    end

    if direct.max_response > 0 or proxy.max_response > 0 do
      overhead =
        if direct.success_rate > 0 and proxy.success_rate > 0 do
          format_overhead(direct.max_response, proxy.max_response)
        else
          "-"
        end

      IO.puts(
        format_row([
          "Max response",
          format_time.(direct.max_response, direct.success_rate),
          format_time.(proxy.max_response, proxy.success_rate),
          overhead
        ])
      )
    end

    IO.puts(
      format_row([
        "Total duration",
        "#{direct.duration}ms",
        "#{proxy.duration}ms",
        format_duration_overhead(direct.duration, proxy.duration)
      ])
    )

    # Warn if success rates differ significantly - comparison may be misleading
    rate_diff = abs(direct.success_rate - proxy.success_rate)

    if rate_diff > 20 do
      IO.puts("")

      IO.puts(
        "  ⚠️  Success rates differ by #{Float.round(rate_diff, 1)}% - comparison may be misleading"
      )

      cond do
        direct.success_rate < proxy.success_rate ->
          IO.puts("     Direct connections hitting resource limits (port exhaustion)")
          IO.puts("     Proxy provides connection pooling advantage at high concurrency")

        proxy.success_rate < direct.success_rate ->
          IO.puts("     Proxy may be overloaded or hitting connection limits")

        true ->
          :ok
      end
    end
  end

  def display_errors(label, results) do
    if results.error_count > 0 do
      IO.puts("\n  ⚠️  #{label} errors (#{results.error_count} total):")

      if results.error_breakdown == [] do
        IO.puts("      (error details not captured)")
      else
        Enum.each(results.error_breakdown, fn error ->
          type = error.type || "unknown"
          # Truncate long error messages for readability
          msg = error.message |> to_string() |> String.slice(0, 100)
          IO.puts("      - #{type}: #{msg} (#{error.count}x)")

          # Show affected ports if available
          ports = error[:ports] || []

          if ports != [] and ports != [nil] do
            port_str =
              ports |> Enum.reject(&is_nil/1) |> Enum.map(&to_string/1) |> Enum.join(", ")

            if port_str != "", do: IO.puts("        → affected ports: #{port_str}")
          end
        end)
      end
    end
  end

  def display_no_proxy_metrics(direct) do
    rps = if direct.success_rate == 0.0, do: "N/A", else: format_number(direct.requests_per_sec)
    avg = if direct.success_rate == 0.0, do: "N/A", else: "#{direct.avg_response}ms"

    IO.puts(format_row(["Successful req/s", rps, "N/A", "N/A"]))
    IO.puts(format_row(["Success rate", "#{direct.success_rate}%", "N/A", "N/A"]))
    IO.puts(format_row(["Avg response", avg, "N/A", "N/A"]))
  end
end

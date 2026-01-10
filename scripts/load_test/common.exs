# Common utilities for load testing
# This file is loaded via Code.require_file from the main load_test.exs

defmodule LoadTest.Common do
  @moduledoc """
  Shared formatting, analysis, and utility functions for load tests.
  """

  @proxy_port 8888

  def proxy_port, do: @proxy_port

  @doc """
  Check if the proxy server is available on the configured port.
  """
  def check_proxy do
    case :gen_tcp.connect(~c"127.0.0.1", @proxy_port, [:binary, active: false], 1000) do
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

    response_times =
      all_results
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

    requests_per_sec = total_requests / (duration / 1000)

    error_breakdown =
      if error_count > 0 do
        errors
        |> Enum.group_by(fn e -> {e[:error_type], e[:error]} end)
        |> Enum.map(fn {{type, msg}, instances} ->
          %{
            type: type,
            message: msg,
            count: length(instances),
            endpoints:
              instances |> Enum.map(&Map.get(&1, :endpoint)) |> Enum.uniq() |> Enum.take(3)
          }
        end)
        |> Enum.sort_by(& &1.count, :desc)
      else
        []
      end

    base_stats = %{
      duration: duration,
      success_rate: Float.round(success_count / total_requests * 100, 1),
      requests_per_sec: Float.round(requests_per_sec, 1),
      min_response: min_response,
      avg_response: Float.round(avg_response, 1),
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
      end

    IO.puts(format_row(["Metric", direct_label, "Via Proxy", "Overhead"]))
    IO.puts(String.duplicate("-", 80))
  end

  def display_basic_metrics(direct, proxy) do
    IO.puts(
      format_row([
        "Requests/sec",
        format_number(direct.requests_per_sec),
        format_number(proxy.requests_per_sec),
        format_rps_overhead(direct.requests_per_sec, proxy.requests_per_sec)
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

    if proxy.min_response > 0 and direct.min_response > 0 do
      IO.puts(
        format_row([
          "Min response",
          "#{direct.min_response}ms",
          "#{proxy.min_response}ms",
          format_overhead(direct.min_response, proxy.min_response)
        ])
      )
    end

    if direct.median_response > 0 do
      IO.puts(
        format_row([
          "Median response",
          "#{direct.median_response}ms",
          "#{proxy.median_response}ms",
          format_overhead(direct.median_response, proxy.median_response)
        ])
      )
    end

    IO.puts(
      format_row([
        "Avg response",
        "#{direct.avg_response}ms",
        "#{proxy.avg_response}ms",
        format_overhead(direct.avg_response, proxy.avg_response)
      ])
    )

    if direct.p95_response > 0 do
      IO.puts(
        format_row([
          "95th percentile",
          "#{direct.p95_response}ms",
          "#{proxy.p95_response}ms",
          format_overhead(direct.p95_response, proxy.p95_response)
        ])
      )
    end

    IO.puts(
      format_row([
        "Max response",
        "#{direct.max_response}ms",
        "#{proxy.max_response}ms",
        format_overhead(direct.max_response, proxy.max_response)
      ])
    )

    IO.puts(
      format_row([
        "Total duration",
        "#{direct.duration}ms",
        "#{proxy.duration}ms",
        format_duration_overhead(direct.duration, proxy.duration)
      ])
    )
  end

  def display_errors(label, results) do
    if results.error_count > 0 do
      IO.puts("\n  ⚠️  #{label} errors (#{results.error_count} total):")

      Enum.each(results.error_breakdown, fn error ->
        IO.puts("      - #{error.type}: #{error.message} (#{error.count}x)")
      end)
    end
  end

  def display_no_proxy_metrics(direct) do
    IO.puts(format_row(["Requests/sec", "#{direct.requests_per_sec}", "N/A", "N/A"]))
    IO.puts(format_row(["Success rate", "#{direct.success_rate}%", "N/A", "N/A"]))
    IO.puts(format_row(["Avg response", "#{direct.avg_response}ms", "N/A", "N/A"]))
  end
end

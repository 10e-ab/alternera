#!/usr/bin/env elixir

# HTTP Client Performance Test
#
# This script tests the performance of different HTTP client implementations.
#
# Usage:
#   elixir scripts/http_client_performance_test.exs [implementation]
#
# Where implementation can be: fast, worker_pool, mint, req
#
# Example:
#   elixir scripts/http_client_performance_test.exs fast

defmodule HttpClientPerformanceTest do
  @moduledoc """
  Performance test for comparing different HTTP client implementations.
  """

  def run(implementation \\ "fast", target_url \\ "https://httpbin.org/get") do
    IO.puts("\n=== HTTP Client Performance Test ===")
    IO.puts("Implementation: #{implementation}")
    IO.puts("Target URL: #{target_url}")
    IO.puts("=====================================\n")

    # Set the implementation
    System.put_env("HTTP_CLIENT_IMPL", implementation)

    # Test configurations
    test_configs = [
      {1, 10, "Sequential (1 request, 10 times)"},
      {10, 10, "Concurrent (10 requests, 10 times)"},
      {50, 5, "High Concurrency (50 requests, 5 times)"},
      {100, 3, "Stress Test (100 requests, 3 times)"}
    ]

    for {concurrency, iterations, description} <- test_configs do
      IO.puts("\n#{description}")
      IO.puts("-" |> String.duplicate(40))

      results = run_test(concurrency, iterations, target_url)
      print_results(results, concurrency * iterations)
    end
  end

  defp run_test(concurrency, iterations, url) do
    all_durations =
      for _i <- 1..iterations do
        start_time = System.monotonic_time(:millisecond)

        tasks =
          for _j <- 1..concurrency do
            Task.async(fn ->
              make_request(url)
            end)
          end

        results = Task.await_many(tasks, 30_000)

        end_time = System.monotonic_time(:millisecond)
        total_duration = end_time - start_time

        # Extract individual request durations
        request_durations =
          results
          |> Enum.filter(fn {status, _} -> status == :ok end)
          |> Enum.map(fn {_, duration} -> duration end)

        %{
          total: total_duration,
          requests: request_durations,
          success_count: length(request_durations),
          error_count: concurrency - length(request_durations)
        }
      end

    # Aggregate results
    %{
      iterations: all_durations,
      total_requests: iterations * concurrency,
      successful_requests: Enum.sum(Enum.map(all_durations, & &1.success_count)),
      failed_requests: Enum.sum(Enum.map(all_durations, & &1.error_count))
    }
  end

  defp make_request(url) do
    start = System.monotonic_time(:millisecond)

    result =
      try do
        case ReactiveProxy.Proxy.HttpClientAdapter.request(:get, url, [], "", timeout: 10_000) do
          {:ok, _response} ->
            :ok
          {:error, reason} ->
            IO.puts("Request failed: #{inspect(reason)}")
            :error
        end
      rescue
        error ->
          IO.puts("Request exception: #{inspect(error)}")
          :error
      end

    duration = System.monotonic_time(:millisecond) - start
    {result, duration}
  end

  defp print_results(results, total_requests) do
    all_durations =
      results.iterations
      |> Enum.flat_map(& &1.requests)

    if length(all_durations) > 0 do
      avg_request_time = Enum.sum(all_durations) / length(all_durations)
      min_request_time = Enum.min(all_durations)
      max_request_time = Enum.max(all_durations)

      # Calculate percentiles
      sorted = Enum.sort(all_durations)
      p50 = percentile(sorted, 0.5)
      p95 = percentile(sorted, 0.95)
      p99 = percentile(sorted, 0.99)

      # Total time for all iterations
      total_time =
        results.iterations
        |> Enum.map(& &1.total)
        |> Enum.sum()

      requests_per_second =
        if total_time > 0 do
          (results.successful_requests * 1000) / total_time
        else
          0
        end

      IO.puts("Success Rate: #{results.successful_requests}/#{total_requests} (#{Float.round(results.successful_requests * 100.0 / total_requests, 1)}%)")
      IO.puts("Total Time: #{total_time}ms")
      IO.puts("Requests/sec: #{Float.round(requests_per_second, 2)}")
      IO.puts("\nLatency Statistics (ms):")
      IO.puts("  Min: #{min_request_time}")
      IO.puts("  Avg: #{Float.round(avg_request_time, 2)}")
      IO.puts("  Max: #{max_request_time}")
      IO.puts("  P50: #{p50}")
      IO.puts("  P95: #{p95}")
      IO.puts("  P99: #{p99}")
    else
      IO.puts("ERROR: No successful requests!")
    end
  end

  defp percentile([], _), do: 0
  defp percentile(sorted_list, p) do
    index = round(p * (length(sorted_list) - 1))
    Enum.at(sorted_list, index)
  end
end

# Parse command line arguments
implementation =
  case System.argv() do
    [impl | _] when impl in ["fast", "worker_pool", "mint", "req"] ->
      impl
    _ ->
      IO.puts("Using default implementation: fast")
      IO.puts("Options: fast, worker_pool, mint, req")
      "fast"
  end

# Optional: Use a local test server if available
target_url =
  case System.argv() do
    [_, url | _] -> url
    _ ->
      # Check if proxy is running locally
      case :gen_tcp.connect('localhost', 8888, [], 1000) do
        {:ok, socket} ->
          :gen_tcp.close(socket)
          # Use a test URL through the proxy
          "http://httpbin.org/get"
        _ ->
          # Direct connection
          "https://httpbin.org/get"
      end
  end

# Run the test
HttpClientPerformanceTest.run(implementation, target_url)
#!/usr/bin/env elixir

Mix.install([
  {:req, "~> 0.3.0"},
  {:jason, "~> 1.4"},
  {:castore, "~> 1.0"}
])

defmodule LoadTestHttps do
  @moduledoc """
  Load testing script for HTTPS traffic through the proxy.
  Tests SSL termination and CONNECT tunnel performance.
  """

  # Configuration
  @proxy_port 8888
  @mock_server_port 9443

  def run do
    IO.puts("\n🚀 ReactiveProxy HTTPS Load Test")
    IO.puts(String.duplicate("=", 60))

    # Check if HTTPS mock server is running
    if not check_mock_server() do
      IO.puts("❌ HTTPS mock server not found on port #{@mock_server_port}")
      IO.puts("   Start it with: elixir scripts/mock_server_https.exs")
      System.halt(1)
    end

    IO.puts("✅ HTTPS mock server is running")

    # Check if proxy is available
    proxy_available = check_proxy()

    if not proxy_available do
      IO.puts("⚠️  Warning: Proxy server not running on port #{@proxy_port}")
      IO.puts("   Only direct tests will be run")
    end

    # Run tests
    IO.puts("\n📊 Running HTTPS load tests...")
    IO.puts(String.duplicate("-", 60))

    scenarios = [
      {"Light load", 10, 50},
      {"Medium load", 25, 100},
      {"Heavy load", 50, 200},
      {"Very heavy load", 100, 400},
      {"Ultra extreme load", 300, 1200},
      # {"Insane load", 500, 2000},
      # {"Brutal load", 1000, 4000}
    ]

    results = Enum.map(scenarios, fn {name, concurrency, total} ->
      IO.puts("\n🔄 Testing: #{name} (#{concurrency} concurrent, #{total} requests)")

      # Run direct HTTPS test
      IO.puts("   └─ Direct HTTPS connection...")
      direct_results = run_scenario(concurrency, total, :direct)

      # Run proxy test if available
      proxy_results = if proxy_available do
        IO.puts("   └─ Through proxy (CONNECT tunnel)...")
        run_scenario(concurrency, total, :proxy)
      else
        nil
      end

      {name, concurrency, total, direct_results, proxy_results}
    end)

    # Display results
    display_comparison(results, proxy_available)

    IO.puts("\n✅ HTTPS Load test completed")
  end

  defp check_mock_server do
    # Try to connect via SSL
    try do
      case :ssl.connect(~c"127.0.0.1", @mock_server_port, [
        verify: :verify_none,
        active: false
      ], 2000) do
        {:ok, socket} ->
          :ssl.close(socket)
          true
        {:error, _} ->
          false
      end
    rescue
      _ -> false
    end
  end

  defp check_proxy do
    try do
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", @proxy_port, [:binary, active: false], 1000)
      :gen_tcp.close(socket)
      true
    rescue
      _ -> false
    end
  end

  defp run_scenario(concurrency, total_requests, mode) do
    start_time = System.monotonic_time(:millisecond)

    # Create tasks for concurrent requests
    tasks = for i <- 1..concurrency do
      requests_per_task = div(total_requests, concurrency)
      Task.async(fn ->
        run_requests(requests_per_task, i, mode)
      end)
    end

    # Wait for all tasks
    results = Enum.map(tasks, &Task.await(&1, 120_000))

    end_time = System.monotonic_time(:millisecond)
    duration = end_time - start_time

    analyze_results(results, duration, total_requests)
  end

  defp run_requests(count, worker_id, mode) do
    for i <- 1..count do
      endpoint = pick_endpoint()
      start_time = System.monotonic_time(:millisecond)

      try do
        response = make_request(endpoint, mode)
        end_time = System.monotonic_time(:millisecond)

        %{
          status: :success,
          response_time: end_time - start_time,
          status_code: response.status,
          endpoint: endpoint,
          worker_id: worker_id,
          request_id: i
        }
      rescue
        e ->
          end_time = System.monotonic_time(:millisecond)
          %{
            status: :error,
            response_time: end_time - start_time,
            error: Exception.message(e),
            error_type: e.__struct__,
            endpoint: endpoint,
            worker_id: worker_id,
            request_id: i,
            mode: mode
          }
      end
    end
  end

  defp pick_endpoint do
    endpoints = [
      "https://localhost:#{@mock_server_port}/fast",
      "https://localhost:#{@mock_server_port}/slow",
      "https://localhost:#{@mock_server_port}/json",
      "https://localhost:#{@mock_server_port}/large"
    ]
    Enum.random(endpoints)
  end

  defp make_request(url, :direct) do
    # Direct HTTPS - skip certificate verification for self-signed cert
    # Disable automatic decompression to avoid zlib :data_error on malformed responses
    Req.get!(url,
      connect_options: [
        transport_opts: [verify: :verify_none]
      ],
      receive_timeout: 10_000,
      max_retries: 0,
      decode_body: false,
      compressed: false
    )
  end

  defp make_request(url, :proxy) do
    # Through proxy - uses CONNECT tunnel for HTTPS
    # The proxy will terminate SSL and re-encrypt to upstream
    # Disable automatic decompression to avoid zlib :data_error on malformed responses
    Req.get!(url,
      connect_options: [
        proxy: {:http, "127.0.0.1", @proxy_port, []},
        transport_opts: [verify: :verify_none]
      ],
      receive_timeout: 10_000,
      max_retries: 0,
      decode_body: false,
      compressed: false
    )
  end

  defp analyze_results(worker_results, duration, total_requests) do
    all_results = List.flatten(worker_results)

    success_count = Enum.count(all_results, &(&1.status == :success))
    error_count = Enum.count(all_results, &(&1.status == :error))
    errors = Enum.filter(all_results, &(&1.status == :error))

    response_times = all_results
                    |> Enum.map(&Map.get(&1, :response_time))
                    |> Enum.sort()

    avg_response = if length(response_times) > 0 do
      Enum.sum(response_times) / length(response_times)
    else
      0
    end

    median_response = Enum.at(response_times, div(length(response_times), 2)) || 0
    p95_response = Enum.at(response_times, round(length(response_times) * 0.95) - 1) || 0
    min_response = List.first(response_times) || 0
    max_response = List.last(response_times) || 0

    requests_per_sec = total_requests / (duration / 1000)

    error_breakdown = if error_count > 0 do
      errors
      |> Enum.group_by(fn e -> {e[:error_type], e[:error]} end)
      |> Enum.map(fn {{type, msg}, instances} ->
        %{
          type: type,
          message: msg,
          count: length(instances),
          endpoints: instances |> Enum.map(&Map.get(&1, :endpoint)) |> Enum.uniq() |> Enum.take(3)
        }
      end)
      |> Enum.sort_by(& &1.count, :desc)
    else
      []
    end

    %{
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
  end

  defp display_comparison(results, proxy_available) do
    IO.puts("\n")
    IO.puts(String.duplicate("=", 100))
    IO.puts("📊 HTTPS PERFORMANCE COMPARISON RESULTS")
    IO.puts(String.duplicate("=", 100))

    Enum.each(results, fn {name, concurrency, total, direct, proxy} ->
      IO.puts("\n### #{name}: #{concurrency} concurrent, #{total} total requests")
      IO.puts(String.duplicate("-", 80))

      IO.puts(format_row(["Metric", "Direct HTTPS", "Via Proxy", "Overhead"]))
      IO.puts(String.duplicate("-", 80))

      if proxy_available and proxy do
        overhead_rps = Float.round(direct.requests_per_sec / max(proxy.requests_per_sec, 0.1), 1)
        IO.puts(format_row([
          "Requests/sec",
          "#{direct.requests_per_sec}",
          "#{proxy.requests_per_sec}",
          "#{overhead_rps}x slower"
        ]))

        IO.puts(format_row([
          "Success rate",
          "#{direct.success_rate}%",
          "#{proxy.success_rate}%",
          "-"
        ]))

        if proxy.min_response > 0 and direct.min_response > 0 do
          overhead_min = Float.round(proxy.min_response / max(direct.min_response, 1), 1)
          IO.puts(format_row([
            "Min response",
            "#{direct.min_response}ms",
            "#{proxy.min_response}ms",
            "#{overhead_min}x slower"
          ]))
        end

        if direct.median_response > 0 do
          overhead_median = Float.round(proxy.median_response / max(direct.median_response, 1), 1)
          IO.puts(format_row([
            "Median response",
            "#{direct.median_response}ms",
            "#{proxy.median_response}ms",
            "#{overhead_median}x slower"
          ]))
        end

        overhead_avg = Float.round(proxy.avg_response / max(direct.avg_response, 0.1), 1)
        IO.puts(format_row([
          "Avg response",
          "#{direct.avg_response}ms",
          "#{proxy.avg_response}ms",
          "#{overhead_avg}x slower"
        ]))

        if direct.p95_response > 0 do
          overhead_p95 = Float.round(proxy.p95_response / max(direct.p95_response, 1), 1)
          IO.puts(format_row([
            "95th percentile",
            "#{direct.p95_response}ms",
            "#{proxy.p95_response}ms",
            "#{overhead_p95}x slower"
          ]))
        end

        overhead_max = Float.round(proxy.max_response / max(direct.max_response, 1), 1)
        IO.puts(format_row([
          "Max response",
          "#{direct.max_response}ms",
          "#{proxy.max_response}ms",
          "#{overhead_max}x slower"
        ]))

        overhead_duration = Float.round(proxy.duration / max(direct.duration, 1), 1)
        IO.puts(format_row([
          "Total duration",
          "#{direct.duration}ms",
          "#{proxy.duration}ms",
          "#{overhead_duration}x slower"
        ]))
      else
        IO.puts(format_row(["Requests/sec", "#{direct.requests_per_sec}", "N/A", "N/A"]))
        IO.puts(format_row(["Success rate", "#{direct.success_rate}%", "N/A", "N/A"]))
        IO.puts(format_row(["Avg response", "#{direct.avg_response}ms", "N/A", "N/A"]))
      end

      # Error details
      if direct.error_count > 0 do
        IO.puts("\n  ⚠️  Direct HTTPS errors (#{direct.error_count} total):")
        Enum.each(direct.error_breakdown, fn error ->
          IO.puts("      - #{error.type}: #{error.message} (#{error.count}x)")
        end)
      end

      if proxy_available and proxy != nil and proxy.error_count > 0 do
        IO.puts("\n  ⚠️  Proxy errors (#{proxy.error_count} total):")
        Enum.each(proxy.error_breakdown, fn error ->
          IO.puts("      - #{error.type}: #{error.message} (#{error.count}x)")
        end)
      end
    end)

    IO.puts("\n" <> String.duplicate("=", 100))

    if proxy_available do
      IO.puts("\n💡 SUMMARY:")
      IO.puts("   HTTPS through proxy includes SSL termination overhead:")
      IO.puts("   - Client -> Proxy: SSL handshake + encryption")
      IO.puts("   - Proxy -> Upstream: SSL handshake + encryption")
      IO.puts("   - Certificate generation for intercepted domains")
    end
  end

  defp format_row(columns) do
    [c1, c2, c3, c4] = columns
    "| #{String.pad_trailing(c1, 18)} | #{String.pad_trailing(c2, 15)} | #{String.pad_trailing(c3, 15)} | #{String.pad_trailing(c4, 15)} |"
  end
end

# Run the test
LoadTestHttps.run()

#!/usr/bin/env elixir

Mix.install([
  {:req, "~> 0.3.0"},
  {:jason, "~> 1.4"}
])

defmodule LoadTestComparison do
  @moduledoc """
  Load testing script that compares performance with and without proxy.
  Runs tests against the same mock server both directly and through the proxy.
  """
  
  # Configuration
  @proxy_port 8888
  @mock_server_port 9999
  # Proxy configuration for Req
  @proxy_opts [proxy: {:http, "127.0.0.1", @proxy_port, []}]
  
  def run(use_external_server \\ false) do
    IO.puts("\n🚀 ReactiveProxy Load Test Comparison")
    IO.puts(String.duplicate("=", 60))
    
    # Start or check mock server
    mock_pid = if use_external_server do
      IO.puts("📡 Using external Bandit mock server on port #{@mock_server_port}...")
      if check_mock_server() do
        IO.puts("✅ External mock server is running")
        nil
      else
        IO.puts("❌ External mock server not found. Please start it with:")
        IO.puts("   elixir scripts/mock_server.exs")
        System.halt(1)
      end
    else
      IO.puts("📡 Starting built-in TCP mock server on port #{@mock_server_port}...")
      {:ok, pid} = start_mock_server()
      Process.sleep(500)
      pid
    end
    
    # Check if proxy is available
    proxy_available = check_proxy()
    
    if not proxy_available do
      IO.puts("⚠️  Warning: Proxy server not running on port #{@proxy_port}")
      IO.puts("   Only direct tests will be run")
    end
    
    # Run tests and collect results
    IO.puts("\n📊 Running load tests...")
    IO.puts(String.duplicate("-", 60))
    
    scenarios = [
      {"Light load", 10, 50},
      {"Medium load", 25, 100},
      {"Heavy load", 50, 200},
      {"Very heavy load", 100, 400},
      {"Extreme load", 200, 800}
      # {"Ultra extreme load", 300, 1200},
      # {"Insane load", 500, 2000},
      # {"Brutal load", 1000, 4000}
    ]
    
    results = Enum.map(scenarios, fn {name, concurrency, total} ->
      IO.puts("\n🔄 Testing: #{name} (#{concurrency} concurrent, #{total} requests)")
      
      # Run direct test
      IO.puts("   └─ Direct connection...")
      direct_results = run_scenario(concurrency, total, :direct)
      
      # Run proxy test if available
      proxy_results = if proxy_available do
        IO.puts("   └─ Through proxy...")
        run_scenario(concurrency, total, :proxy)
      else
        nil
      end
      
      {name, concurrency, total, direct_results, proxy_results}
    end)
    
    # Display comparison table
    display_comparison(results, proxy_available)
    
    # Stop mock server if we started it
    if mock_pid != nil do
      GenServer.stop(mock_pid)
    end
    IO.puts("\n✅ Load test completed")
  end
  
  defp start_mock_server do
    GenServer.start_link(__MODULE__, %{})
  end
  
  defp check_mock_server do
    try do
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", @mock_server_port, [:binary, active: false], 1000)
      :gen_tcp.close(socket)
      true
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
    
    # Wait for all tasks to complete
    results = Enum.map(tasks, &Task.await(&1, 60_000))
    
    end_time = System.monotonic_time(:millisecond)
    duration = end_time - start_time
    
    # Analyze results
    analyze_results(results, duration, total_requests)
  end
  
  defp run_requests(count, worker_id, mode) do
    results = for i <- 1..count do
      endpoint = pick_endpoint(mode)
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
    
    results
  end
  
  defp pick_endpoint(:direct) do
    # Only successful endpoints for direct test
    endpoints = [
      "http://localhost:#{@mock_server_port}/fast",
      "http://localhost:#{@mock_server_port}/slow",
      "http://localhost:#{@mock_server_port}/json",
      "http://localhost:#{@mock_server_port}/large"
    ]
    Enum.random(endpoints)
  end
  
  defp pick_endpoint(:proxy) do
    # Same endpoints as direct test for fair comparison
    endpoints = [
      "http://localhost:#{@mock_server_port}/fast",
      "http://localhost:#{@mock_server_port}/slow",
      "http://localhost:#{@mock_server_port}/json",
      "http://localhost:#{@mock_server_port}/large"
    ]
    Enum.random(endpoints)
  end
  
  defp make_request(url, :direct) do
    Req.get!(url, receive_timeout: 10_000, max_retries: 0)
  end
  
  defp make_request(url, :proxy) do
    Req.get!(url, connect_options: @proxy_opts, receive_timeout: 10_000, max_retries: 0)
  end
  
  defp analyze_results(worker_results, duration, total_requests) do
    all_results = List.flatten(worker_results)
    
    success_count = Enum.count(all_results, &(&1.status == :success))
    error_count = Enum.count(all_results, &(&1.status == :error))
    errors = Enum.filter(all_results, &(&1.status == :error))
    
    response_times = all_results
                    |> Enum.map(&Map.get(&1, :response_time))
                    |> Enum.sort()
    
    avg_response = Enum.sum(response_times) / length(response_times)
    median_response = Enum.at(response_times, div(length(response_times), 2))
    p95_response = Enum.at(response_times, round(length(response_times) * 0.95) - 1)
    min_response = List.first(response_times) || 0
    max_response = List.last(response_times) || 0
    
    requests_per_sec = total_requests / (duration / 1000)
    
    # Group errors by type and message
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
    IO.puts("📊 PERFORMANCE COMPARISON RESULTS")
    IO.puts(String.duplicate("=", 100))
    
    Enum.each(results, fn {name, concurrency, total, direct, proxy} ->
      IO.puts("\n### #{name}: #{concurrency} concurrent, #{total} total requests")
      IO.puts(String.duplicate("-", 80))
      
      # Format as table
      IO.puts(format_row(["Metric", "Direct", "Through Proxy", "Overhead"]))
      IO.puts(String.duplicate("-", 80))
      
      if proxy_available and proxy do
        # Throughput
        overhead_rps = Float.round(direct.requests_per_sec / proxy.requests_per_sec, 1)
        IO.puts(format_row([
          "Requests/sec",
          "#{direct.requests_per_sec}",
          "#{proxy.requests_per_sec}",
          "#{overhead_rps}x slower"
        ]))
        
        # Success rate
        IO.puts(format_row([
          "Success rate",
          "#{direct.success_rate}%",
          "#{proxy.success_rate}%",
          "-"
        ]))
        
        # Min response time
        if proxy.min_response > 0 do
          overhead_min = Float.round(proxy.min_response / max(direct.min_response, 1), 1)
          IO.puts(format_row([
            "Min response",
            "#{direct.min_response}ms",
            "#{proxy.min_response}ms",
            "#{overhead_min}x slower"
          ]))
        end
        
        # Median response time
        overhead_median = Float.round(proxy.median_response / max(direct.median_response, 1), 1)
        IO.puts(format_row([
          "Median response",
          "#{direct.median_response}ms",
          "#{proxy.median_response}ms",
          "#{overhead_median}x slower"
        ]))
        
        # Average response time
        overhead_avg = Float.round(proxy.avg_response / direct.avg_response, 1)
        IO.puts(format_row([
          "Avg response",
          "#{direct.avg_response}ms",
          "#{proxy.avg_response}ms",
          "#{overhead_avg}x slower"
        ]))
        
        # 95th percentile
        overhead_p95 = Float.round(proxy.p95_response / direct.p95_response, 1)
        IO.puts(format_row([
          "95th percentile",
          "#{direct.p95_response}ms",
          "#{proxy.p95_response}ms",
          "#{overhead_p95}x slower"
        ]))
        
        # Max response time
        overhead_max = Float.round(proxy.max_response / direct.max_response, 1)
        IO.puts(format_row([
          "Max response",
          "#{direct.max_response}ms",
          "#{proxy.max_response}ms",
          "#{overhead_max}x slower"
        ]))
        
        # Total duration
        overhead_duration = Float.round(proxy.duration / direct.duration, 1)
        IO.puts(format_row([
          "Total duration",
          "#{direct.duration}ms",
          "#{proxy.duration}ms",
          "#{overhead_duration}x slower"
        ]))
      else
        # Only show direct results
        IO.puts(format_row(["Requests/sec", "#{direct.requests_per_sec}", "N/A", "N/A"]))
        IO.puts(format_row(["Success rate", "#{direct.success_rate}%", "N/A", "N/A"]))
        IO.puts(format_row(["Min response", "#{direct.min_response}ms", "N/A", "N/A"]))
        IO.puts(format_row(["Median response", "#{direct.median_response}ms", "N/A", "N/A"]))
        IO.puts(format_row(["Avg response", "#{direct.avg_response}ms", "N/A", "N/A"]))
        IO.puts(format_row(["95th percentile", "#{direct.p95_response}ms", "N/A", "N/A"]))
        IO.puts(format_row(["Max response", "#{direct.max_response}ms", "N/A", "N/A"]))
        IO.puts(format_row(["Total duration", "#{direct.duration}ms", "N/A", "N/A"]))
      end
      
      # Display error details if any
      if direct.error_count > 0 do
        IO.puts("\n  ⚠️  Direct connection errors (#{direct.error_count} total):")
        Enum.each(direct.error_breakdown, fn error ->
          IO.puts("      - #{error.type}: #{error.message} (#{error.count}x)")
          if length(error.endpoints) > 0 do
            IO.puts("        Endpoints: #{Enum.join(error.endpoints, ", ")}")
          end
        end)
      end
      
      if proxy_available and proxy != nil and proxy.error_count > 0 do
        IO.puts("\n  ⚠️  Proxy connection errors (#{proxy.error_count} total):")
        Enum.each(proxy.error_breakdown, fn error ->
          IO.puts("      - #{error.type}: #{error.message} (#{error.count}x)")
          if length(error.endpoints) > 0 do
            IO.puts("        Endpoints: #{Enum.join(error.endpoints, ", ")}")
          end
        end)
      end
    end)
    
    IO.puts("\n" <> String.duplicate("=", 100))
    
    if proxy_available do
      IO.puts("\n💡 SUMMARY:")
      IO.puts("   The proxy adds overhead for request processing, database operations, and")
      IO.puts("   request/response analysis. This is expected behavior for a debugging proxy.")
    end
  end
  
  defp format_row(columns) do
    [c1, c2, c3, c4] = columns
    "| #{String.pad_trailing(c1, 18)} | #{String.pad_trailing(c2, 15)} | #{String.pad_trailing(c3, 15)} | #{String.pad_trailing(c4, 15)} |"
  end
  
  # GenServer callbacks for mock server
  def init(state) do
    {:ok, socket} = :gen_tcp.listen(@mock_server_port, [
      :binary, 
      {:active, false}, 
      {:reuseaddr, true},
      {:packet, :http_bin}
    ])
    
    spawn_link(fn -> accept_connections(socket) end)
    {:ok, Map.put(state, :socket, socket)}
  end
  
  def handle_call(_request, _from, state), do: {:reply, :ok, state}
  def handle_cast(_msg, state), do: {:noreply, state}
  def handle_info(_info, state), do: {:noreply, state}
  
  defp accept_connections(listen_socket) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, client_socket} ->
        spawn(fn -> handle_request(client_socket) end)
        accept_connections(listen_socket)
      {:error, :closed} ->
        :ok
      {:error, reason} ->
        IO.puts("Accept error: #{inspect(reason)}")
        accept_connections(listen_socket)
    end
  end
  
  defp handle_request(socket) do
    case :gen_tcp.recv(socket, 0, 5000) do
      {:ok, {:http_request, method, {:abs_path, path}, _version}} ->
        headers = read_headers(socket, [])
        response = generate_response(method, path, headers)
        :gen_tcp.send(socket, response)
        :gen_tcp.close(socket)
      {:error, _reason} ->
        :gen_tcp.close(socket)
    end
  end
  
  defp read_headers(socket, acc) do
    case :gen_tcp.recv(socket, 0, 1000) do
      {:ok, :http_eoh} ->
        acc
      {:ok, {:http_header, _, field, _, value}} ->
        read_headers(socket, [{field, value} | acc])
      {:error, _} ->
        acc
    end
  end
  
  defp generate_response(:GET, "/fast", _headers) do
    body = ~s({"message": "Fast response", "timestamp": "#{DateTime.utc_now()}"})
    
    "HTTP/1.1 200 OK\r\n" <>
    "Content-Type: application/json\r\n" <>
    "Content-Length: #{byte_size(body)}\r\n" <>
    "Connection: close\r\n" <>
    "\r\n" <>
    body
  end
  
  defp generate_response(:GET, "/slow", _headers) do
    Process.sleep(500)
    body = ~s({"message": "Slow response", "delay": "500ms", "timestamp": "#{DateTime.utc_now()}"})
    
    "HTTP/1.1 200 OK\r\n" <>
    "Content-Type: application/json\r\n" <>
    "Content-Length: #{byte_size(body)}\r\n" <>
    "Connection: close\r\n" <>
    "\r\n" <>
    body
  end
  
  defp generate_response(:GET, "/json", _headers) do
    body = Jason.encode!(%{
      users: Enum.map(1..10, fn i ->
        %{
          id: i,
          name: "User #{i}",
          email: "user#{i}@example.com",
          created_at: DateTime.utc_now()
        }
      end),
      pagination: %{
        page: 1,
        per_page: 10,
        total: 10
      }
    })
    
    "HTTP/1.1 200 OK\r\n" <>
    "Content-Type: application/json\r\n" <>
    "Content-Length: #{byte_size(body)}\r\n" <>
    "Connection: close\r\n" <>
    "\r\n" <>
    body
  end
  
  defp generate_response(:GET, "/large", _headers) do
    large_data = Enum.map(1..100, fn i ->
      %{
        id: i,
        data: String.duplicate("x", 100),
        timestamp: DateTime.utc_now()
      }
    end)
    
    body = Jason.encode!(large_data)
    
    "HTTP/1.1 200 OK\r\n" <>
    "Content-Type: application/json\r\n" <>
    "Content-Length: #{byte_size(body)}\r\n" <>
    "Connection: close\r\n" <>
    "\r\n" <>
    body
  end
  
  defp generate_response(_, path, _headers) do
    body = ~s({"error": "Not found", "path": "#{path}"})
    
    "HTTP/1.1 404 Not Found\r\n" <>
    "Content-Type: application/json\r\n" <>
    "Content-Length: #{byte_size(body)}\r\n" <>
    "Connection: close\r\n" <>
    "\r\n" <>
    body
  end
end

# Run the comparison test
# Pass true to use external mock server, false or nothing for built-in server
use_external = System.get_env("USE_EXTERNAL_MOCK") == "true"
LoadTestComparison.run(use_external)

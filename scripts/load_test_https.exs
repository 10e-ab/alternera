#!/usr/bin/env elixir

Mix.install([
  {:req, "~> 0.5"},
  {:jason, "~> 1.4"},
  {:castore, "~> 1.0"},
  {:telemetry, "~> 1.0"},
  {:bandit, "~> 1.0"},
  {:plug, "~> 1.15"},
  {:x509, "~> 0.8"}
])

# =============================================================================
# Embedded Mock Server (starts automatically, cleans up on script exit)
# =============================================================================

defmodule MockServer.CertGenerator do
  @cert_dir "priv/mock_server_certs"
  @key_file "server.key"
  @cert_file "server.crt"

  def ensure_certs do
    base_dir = Path.expand(@cert_dir)
    cert_path = Path.join(base_dir, @cert_file)
    key_path = Path.join(base_dir, @key_file)

    if File.exists?(cert_path) and File.exists?(key_path) do
      {:ok, key_path, cert_path}
    else
      generate_certs()
    end
  end

  defp generate_certs do
    base_dir = Path.expand(@cert_dir)
    File.mkdir_p!(base_dir)

    private_key = X509.PrivateKey.new_rsa(2048)

    cert =
      X509.Certificate.self_signed(
        private_key,
        "/CN=localhost/O=MockServer",
        validity: 365 * 2,
        extensions: [
          subject_alt_name:
            X509.Certificate.Extension.subject_alt_name(["localhost", "127.0.0.1", "::1"])
        ]
      )

    key_path = Path.join(base_dir, @key_file)
    cert_path = Path.join(base_dir, @cert_file)
    File.write!(key_path, X509.PrivateKey.to_pem(private_key))
    File.write!(cert_path, X509.Certificate.to_pem(cert))

    {:ok, key_path, cert_path}
  end
end

defmodule MockServer.Router do
  use Plug.Router

  plug :match
  plug Plug.Parsers, parsers: [:json], pass: ["application/json"], json_decoder: Jason
  plug :dispatch

  get "/fast" do
    Process.sleep(20)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{message: "Fast", protocol: "https"}))
  end

  get "/slow" do
    Process.sleep(300)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{message: "Slow", protocol: "https"}))
  end

  get "/json" do
    Process.sleep(50)
    body = %{users: Enum.map(1..10, &%{id: &1, name: "User #{&1}"}), protocol: "https"}
    conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
  end

  get "/large" do
    Process.sleep(70)
    data = Enum.map(1..100, &%{id: &1, data: String.duplicate("x", 100)})
    conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(data))
  end

  get "/health" do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{status: "healthy"}))
  end

  match _ do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, Jason.encode!(%{error: "Not found"}))
  end
end

defmodule MockServer do
  @base_port 9443
  @num_ports 100

  def start do
    {:ok, key_path, cert_path} = MockServer.CertGenerator.ensure_certs()

    results =
      Enum.map(0..(@num_ports - 1), fn offset ->
        port = @base_port + offset

        opts = [
          port: port,
          plug: MockServer.Router,
          scheme: :https,
          certfile: cert_path,
          keyfile: key_path,
          thousand_island_options: [num_acceptors: 100]
        ]

        case Bandit.start_link(opts) do
          {:ok, pid} -> {:ok, {port, pid}}
          {:error, reason} -> {:error, {port, reason}}
        end
      end)

    successes = Enum.filter(results, &match?({:ok, _}, &1))

    IO.puts(
      "✅ Started #{length(successes)} HTTPS mock servers (ports #{@base_port}-#{@base_port + @num_ports - 1})"
    )

    {:ok, successes}
  end
end

# =============================================================================
# Connection Tracking
# =============================================================================

defmodule ConnectionReuseTracker do
  @moduledoc """
  Tracks Finch connection reuse and queue times via telemetry events.

  - [:finch, :connect, :start] fires ONLY for new connections (not when reusing)
  - [:finch, :reused_connection] fires when an existing connection is reused
  - [:finch, :queue, :stop] includes queue duration (time waiting for connection)
  """

  use Agent

  def start_link(_opts \\ []) do
    Agent.start_link(fn -> %{reused: 0, new: 0, queue_times: []} end, name: __MODULE__)
  end

  def reset do
    Agent.update(__MODULE__, fn _ -> %{reused: 0, new: 0, queue_times: []} end)
  end

  def increment_reused do
    Agent.update(__MODULE__, fn state -> %{state | reused: state.reused + 1} end)
  end

  def increment_new do
    Agent.update(__MODULE__, fn state -> %{state | new: state.new + 1} end)
  end

  def add_queue_time(duration_native) do
    # Convert native time units to milliseconds
    duration_ms = System.convert_time_unit(duration_native, :native, :millisecond)

    Agent.update(__MODULE__, fn state ->
      %{state | queue_times: [duration_ms | state.queue_times]}
    end)
  end

  def get_counts do
    state = Agent.get(__MODULE__, & &1)
    queue_times = state.queue_times

    queue_stats =
      if length(queue_times) > 0 do
        sorted = Enum.sort(queue_times)

        %{
          avg: Float.round(Enum.sum(queue_times) / length(queue_times), 1),
          min: List.first(sorted),
          max: List.last(sorted),
          p95: Enum.at(sorted, round(length(sorted) * 0.95) - 1) || 0
        }
      else
        %{avg: 0, min: 0, max: 0, p95: 0}
      end

    Map.put(state, :queue_stats, queue_stats)
  end

  def attach_telemetry do
    # Track new connections - fires ONLY when opening a new connection
    :telemetry.attach(
      "load-test-new-conn",
      [:finch, :connect, :start],
      fn _event, _measurements, _metadata, _config ->
        increment_new()
      end,
      nil
    )

    # Track reused connections - fires when an existing HTTP1 connection is reused
    :telemetry.attach(
      "load-test-reused-conn",
      [:finch, :reused_connection],
      fn _event, _measurements, _metadata, _config ->
        increment_reused()
      end,
      nil
    )

    # Track queue times - how long requests wait for a connection
    :telemetry.attach(
      "load-test-queue-stop",
      [:finch, :queue, :stop],
      fn _event, measurements, _metadata, _config ->
        if duration = measurements[:duration] do
          add_queue_time(duration)
        end
      end,
      nil
    )
  end

  def detach_telemetry do
    :telemetry.detach("load-test-new-conn")
    :telemetry.detach("load-test-reused-conn")
    :telemetry.detach("load-test-queue-stop")
  end
end

defmodule LoadTestHttps do
  @moduledoc """
  Load testing script for HTTPS traffic through the proxy.
  Tests SSL termination and CONNECT tunnel performance.
  """

  # Configuration
  @proxy_port 8888
  @mock_server_base_port 9443
  @mock_server_num_ports 100

  def run do
    IO.puts("\n🚀 ReactiveProxy HTTPS Load Test")
    IO.puts(String.duplicate("=", 60))

    # Start embedded mock servers (auto-cleanup on exit)
    {:ok, _} = MockServer.start()

    # Brief pause to let servers fully initialize
    Process.sleep(500)

    # Start connection reuse tracking
    ConnectionReuseTracker.start_link()
    ConnectionReuseTracker.attach_telemetry()

    # Check if proxy is available
    proxy_available = check_proxy()

    if not proxy_available do
      IO.puts("⚠️  Warning: Proxy server not running on port #{@proxy_port}")
      IO.puts("   Only direct tests will be run")
    end

    # Run tests
    IO.puts("\n📊 Running HTTPS load tests...")
    IO.puts(String.duplicate("-", 60))

    # {name, concurrency, total_requests, num_ports}
    scenarios = [
      {"Light load", 10, 50, 10},
      {"Medium load", 25, 100, 10},
      {"Heavy load", 50, 200, 10},
      {"Very heavy load", 100, 1200, 50},
      {"Ultra extreme load", 1000, 10000, 100}
    ]

    results =
      Enum.map(scenarios, fn {name, concurrency, total, num_ports} ->
        IO.puts(
          "\n🔄 Testing: #{name} (#{concurrency} concurrent, #{total} requests, #{num_ports} ports)"
        )

        # Run direct HTTPS test
        IO.puts("   └─ Direct HTTPS connection...")
        direct_results = run_scenario(concurrency, total, num_ports, :direct)

        # Run proxy test if available
        proxy_results =
          if proxy_available do
            IO.puts("   └─ Through proxy (CONNECT tunnel)...")
            run_scenario(concurrency, total, num_ports, :proxy)
          else
            nil
          end

        {name, concurrency, total, num_ports, direct_results, proxy_results}
      end)

    # Display results
    display_comparison(results, proxy_available)

    IO.puts("\n✅ HTTPS Load test completed")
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

  defp run_scenario(concurrency, total_requests, num_ports, mode) do
    # Reset telemetry counters before this scenario
    ConnectionReuseTracker.reset()

    start_time = System.monotonic_time(:millisecond)

    # Calculate available ports for this scenario
    ports = Enum.map(0..(num_ports - 1), &(@mock_server_base_port + &1))

    # Create tasks for concurrent requests
    # Each worker is assigned to a specific port for maximum connection reuse
    tasks =
      for i <- 1..concurrency do
        requests_per_task = div(total_requests, concurrency)
        # Assign worker to a specific port (round-robin)
        assigned_port = Enum.at(ports, rem(i - 1, length(ports)))

        Task.async(fn ->
          run_requests(requests_per_task, i, assigned_port, mode)
        end)
      end

    # Wait for all tasks
    results = Enum.map(tasks, &Task.await(&1, 120_000))

    end_time = System.monotonic_time(:millisecond)
    duration = end_time - start_time

    # Get telemetry-based connection reuse counts
    conn_counts = ConnectionReuseTracker.get_counts()

    analyze_results(results, duration, total_requests, conn_counts)
  end

  defp run_requests(count, worker_id, assigned_port, mode) do
    # Create a reusable Req client for connection pooling
    client = build_client(mode)

    for i <- 1..count do
      # All requests from this worker go to the assigned port for connection reuse
      endpoint = pick_endpoint(i, assigned_port)
      start_time = System.monotonic_time(:millisecond)

      try do
        response = make_request(client, endpoint)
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

  # Pick endpoint path for the assigned port
  # Worker is already assigned to a specific port, so we just cycle through paths
  defp pick_endpoint(request_index, port) do
    endpoint_types = ["/fast", "/slow", "/json", "/large"]
    endpoint = Enum.at(endpoint_types, rem(request_index - 1, length(endpoint_types)))
    "https://localhost:#{port}#{endpoint}"
  end

  # Build a reusable Req client for connection pooling
  defp build_client(:direct) do
    Req.new(
      headers: [{"connection", "keep-alive"}],
      connect_options: [
        transport_opts: [verify: :verify_none]
      ],
      receive_timeout: 10_000,
      max_retries: 0,
      decode_body: false,
      compressed: false
    )
  end

  defp build_client(:proxy) do
    Req.new(
      headers: [{"connection", "keep-alive"}],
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

  defp make_request(client, url) do
    Req.get!(client, url: url)
  end

  defp analyze_results(worker_results, duration, total_requests, conn_counts) do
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

    # Connection reuse from Finch telemetry:
    # - [:finch, :connect, :start] = new connection opened
    # - [:finch, :reused_connection] = existing connection reused
    reused_count = conn_counts.reused
    new_conn_count = conn_counts.new
    total_conn_uses = reused_count + new_conn_count

    reuse_rate =
      if total_conn_uses > 0, do: Float.round(reused_count / total_conn_uses * 100, 1), else: 0.0

    # Queue stats (time waiting for connection from pool)
    queue_stats = conn_counts.queue_stats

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
      error_breakdown: error_breakdown,
      conn_reused: reused_count,
      conn_new: new_conn_count,
      conn_reuse_rate: reuse_rate,
      queue_avg: queue_stats.avg,
      queue_min: queue_stats.min,
      queue_max: queue_stats.max,
      queue_p95: queue_stats.p95
    }
  end

  defp display_comparison(results, proxy_available) do
    IO.puts("\n")
    IO.puts(String.duplicate("=", 100))
    IO.puts("📊 HTTPS PERFORMANCE COMPARISON RESULTS")
    IO.puts(String.duplicate("=", 100))

    Enum.each(results, fn {name, concurrency, total, num_ports, direct, proxy} ->
      IO.puts("\n### #{name}: #{concurrency} concurrent, #{total} requests, #{num_ports} ports")
      IO.puts(String.duplicate("-", 80))

      IO.puts(format_row(["Metric", "Direct HTTPS", "Via Proxy", "Overhead"]))
      IO.puts(String.duplicate("-", 80))

      if proxy_available and proxy do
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

        # Connection reuse statistics
        IO.puts(String.duplicate("-", 80))

        IO.puts(
          format_row([
            "Conn reuse rate",
            "#{direct.conn_reuse_rate}%",
            "#{proxy.conn_reuse_rate}%",
            "-"
          ])
        )

        IO.puts(
          format_row([
            "Reused conns",
            "#{direct.conn_reused}",
            "#{proxy.conn_reused}",
            "-"
          ])
        )

        IO.puts(
          format_row([
            "New conns",
            "#{direct.conn_new}",
            "#{proxy.conn_new}",
            "-"
          ])
        )

        # Queue time statistics (time waiting for connection from pool)
        IO.puts(String.duplicate("-", 80))

        IO.puts(
          format_row([
            "Queue avg",
            "#{direct.queue_avg}ms",
            "#{proxy.queue_avg}ms",
            format_overhead(direct.queue_avg, proxy.queue_avg)
          ])
        )

        IO.puts(
          format_row([
            "Queue p95",
            "#{direct.queue_p95}ms",
            "#{proxy.queue_p95}ms",
            format_overhead(direct.queue_p95, proxy.queue_p95)
          ])
        )

        IO.puts(
          format_row([
            "Queue max",
            "#{direct.queue_max}ms",
            "#{proxy.queue_max}ms",
            format_overhead(direct.queue_max, proxy.queue_max)
          ])
        )
      else
        IO.puts(format_row(["Requests/sec", "#{direct.requests_per_sec}", "N/A", "N/A"]))
        IO.puts(format_row(["Success rate", "#{direct.success_rate}%", "N/A", "N/A"]))
        IO.puts(format_row(["Avg response", "#{direct.avg_response}ms", "N/A", "N/A"]))
        IO.puts(String.duplicate("-", 80))
        IO.puts(format_row(["Conn reuse rate", "#{direct.conn_reuse_rate}%", "N/A", "N/A"]))
        IO.puts(format_row(["Reused conns", "#{direct.conn_reused}", "N/A", "N/A"]))
        IO.puts(format_row(["New conns", "#{direct.conn_new}", "N/A", "N/A"]))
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
      IO.puts("")
      IO.puts("   📌 Connection reuse optimization:")
      IO.puts("   - Each worker is assigned to a specific port (round-robin)")
      IO.puts("   - All requests from a worker go to the same port")
      IO.puts("   - This maximizes HTTPS keep-alive connection reuse")
      IO.puts("   - Uses Finch telemetry [:finch, :reused_connection] events")
      IO.puts("   - Reuse rate = reused / (reused + new) connections")
    end
  end

  defp format_row(columns) do
    [c1, c2, c3, c4] = columns

    "| #{String.pad_trailing(c1, 18)} | #{String.pad_trailing(c2, 15)} | #{String.pad_trailing(c3, 15)} | #{String.pad_trailing(c4, 15)} |"
  end

  # Format number without scientific notation
  defp format_number(num) when is_float(num) do
    :erlang.float_to_binary(num, decimals: 1)
  end

  defp format_number(num), do: "#{num}"

  # Format overhead as absolute difference (more meaningful for latency)
  defp format_overhead(direct, proxy) when is_number(direct) and is_number(proxy) do
    diff = proxy - direct

    cond do
      diff < 0 -> "#{abs(round(diff))}ms faster"
      diff == 0 -> "same"
      true -> "+#{round(diff)}ms"
    end
  end

  defp format_overhead(_, _), do: "-"

  # Format requests/sec overhead (higher = better)
  defp format_rps_overhead(direct, proxy)
       when is_number(direct) and is_number(proxy) and direct > 0 do
    percent_change = (proxy - direct) / direct * 100

    cond do
      percent_change > 0 ->
        "+#{Float.round(percent_change, 1)}% faster"

      percent_change < 0 ->
        "#{Float.round(abs(percent_change), 1)}% slower"

      true ->
        "same"
    end
  end

  defp format_rps_overhead(_, _), do: "-"

  # Format duration overhead (lower = better)
  defp format_duration_overhead(direct, proxy) when is_number(direct) and is_number(proxy) do
    diff = proxy - direct

    cond do
      diff < 0 -> "#{abs(round(diff))}ms faster"
      diff == 0 -> "same"
      true -> "+#{round(diff)}ms slower"
    end
  end

  defp format_duration_overhead(_, _), do: "-"
end

# Run the test
LoadTestHttps.run()

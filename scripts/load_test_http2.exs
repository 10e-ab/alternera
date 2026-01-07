#!/usr/bin/env elixir

Mix.install([
  {:mint, "~> 1.6"},
  {:jason, "~> 1.4"},
  {:castore, "~> 1.0"},
  {:telemetry, "~> 1.0"},
  {:bandit, "~> 1.0"},
  {:plug, "~> 1.15"},
  {:x509, "~> 0.8"}
])

# =============================================================================
# HTTP/2 Inbound Load Test - Uses Mint directly for true HTTP/2 through proxy
# =============================================================================

# =============================================================================
# Embedded Mock Server (HTTP/2 via Bandit's ALPN)
# =============================================================================

defmodule MockServer.CertGenerator do
  @cert_dir "priv/mock_server_certs"

  def ensure_certs do
    base_dir = Path.expand(@cert_dir)
    cert_path = Path.join(base_dir, "server.crt")
    key_path = Path.join(base_dir, "server.key")

    if File.exists?(cert_path) and File.exists?(key_path) do
      {:ok, key_path, cert_path}
    else
      generate_certs(base_dir, key_path, cert_path)
    end
  end

  defp generate_certs(base_dir, key_path, cert_path) do
    File.mkdir_p!(base_dir)

    private_key = X509.PrivateKey.new_rsa(2048)

    cert =
      X509.Certificate.self_signed(
        private_key,
        "/CN=localhost/O=MockServer",
        validity: 365 * 2,
        extensions: [
          subject_alt_name:
            X509.Certificate.Extension.subject_alt_name(["localhost", "127.0.0.1"])
        ]
      )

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
    |> send_resp(200, Jason.encode!(%{message: "Fast", protocol: "h2"}))
  end

  get "/slow" do
    Process.sleep(300)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{message: "Slow", protocol: "h2"}))
  end

  get "/json" do
    Process.sleep(50)
    body = %{users: Enum.map(1..10, &%{id: &1, name: "User #{&1}"}), protocol: "h2"}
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
    case MockServer.CertGenerator.ensure_certs() do
      {:ok, key_path, cert_path} ->
        results =
          Enum.map(0..(@num_ports - 1), fn offset ->
            port = @base_port + offset

            opts = [
              port: port,
              plug: MockServer.Router,
              scheme: :https,
              certfile: cert_path,
              keyfile: key_path,
              thousand_island_options: [num_acceptors: 50]
            ]

            case Bandit.start_link(opts) do
              {:ok, pid} -> {:ok, {port, pid}}
              {:error, reason} -> {:error, {port, reason}}
            end
          end)

        successes = Enum.filter(results, &match?({:ok, _}, &1))

        IO.puts(
          "✅ Started #{length(successes)} mock servers (ports #{@base_port}-#{@base_port + @num_ports - 1})"
        )

        {:ok, Enum.map(successes, fn {:ok, {port, _}} -> port end)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def base_port, do: @base_port
  def num_ports, do: @num_ports
end

# =============================================================================
# HTTP/2 Connection Pool - Shared connections with multiplexing
# =============================================================================

defmodule Http2ConnectionPool do
  @moduledoc """
  A shared HTTP/2 connection pool that allows multiple workers to multiplex
  requests over a small number of shared connections.

  Uses ETS for lock-free reads and Agent for coordinated writes.
  Each port gets a single connection that all workers share.
  """

  use GenServer

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def init(_opts) do
    {:ok, %{connections: %{}, mode: nil, proxy_port: 8888}}
  end

  def set_mode(mode, proxy_port \\ 8888) do
    GenServer.call(__MODULE__, {:set_mode, mode, proxy_port})
  end

  def get_connection(port) do
    GenServer.call(__MODULE__, {:get_connection, port}, 30_000)
  end

  def return_connection(port, conn) do
    GenServer.cast(__MODULE__, {:return_connection, port, conn})
  end

  def close_connection(port) do
    GenServer.cast(__MODULE__, {:close_connection, port})
  end

  def clear_all do
    GenServer.call(__MODULE__, :clear_all, 30_000)
  end

  def stats do
    GenServer.call(__MODULE__, :stats)
  end

  # Server callbacks
  def handle_call({:set_mode, mode, proxy_port}, _from, state) do
    {:reply, :ok, %{state | mode: mode, proxy_port: proxy_port}}
  end

  def handle_call({:get_connection, port}, _from, state) do
    case Map.get(state.connections, port) do
      nil ->
        # Create new connection
        case create_connection(state.mode, port, state.proxy_port) do
          {:ok, conn} ->
            # Track new connection creation
            Http2ConnectionTracker.increment_connections()
            new_state = put_in(state.connections[port], conn)
            {:reply, {:ok, conn}, new_state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      conn ->
        # Check if still open
        if Mint.HTTP.open?(conn) do
          {:reply, {:ok, conn}, state}
        else
          # Reconnect
          case create_connection(state.mode, port, state.proxy_port) do
            {:ok, new_conn} ->
              # Track reconnection as new connection
              Http2ConnectionTracker.increment_connections()
              new_state = put_in(state.connections[port], new_conn)
              {:reply, {:ok, new_conn}, new_state}

            {:error, reason} ->
              new_state = %{state | connections: Map.delete(state.connections, port)}
              {:reply, {:error, reason}, new_state}
          end
        end
    end
  end

  def handle_call(:clear_all, _from, state) do
    Enum.each(state.connections, fn {_port, conn} ->
      if conn && Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)
    end)

    {:reply, :ok, %{state | connections: %{}}}
  end

  def handle_call(:stats, _from, state) do
    {:reply, %{connection_count: map_size(state.connections)}, state}
  end

  def handle_cast({:return_connection, port, conn}, state) do
    # Update connection in pool (may have new state after request)
    if conn && Mint.HTTP.open?(conn) do
      {:noreply, put_in(state.connections[port], conn)}
    else
      {:noreply, %{state | connections: Map.delete(state.connections, port)}}
    end
  end

  def handle_cast({:close_connection, port}, state) do
    case Map.get(state.connections, port) do
      nil ->
        {:noreply, state}

      conn ->
        if Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)
        {:noreply, %{state | connections: Map.delete(state.connections, port)}}
    end
  end

  defp create_connection(:direct, port, _proxy_port) do
    Mint.HTTP.connect(:https, "localhost", port,
      transport_opts: [verify: :verify_none],
      protocols: [:http2]
    )
  end

  defp create_connection(:proxy, port, proxy_port) do
    proxy = {:http, "127.0.0.1", proxy_port, []}

    case Mint.HTTP.connect(:https, "localhost", port,
           proxy: proxy,
           transport_opts: [verify: :verify_none]
         ) do
      {:ok, conn} ->
        if conn.__struct__ == Mint.HTTP2 do
          {:ok, conn}
        else
          Mint.HTTP.close(conn)
          {:error, :not_http2}
        end

      error ->
        error
    end
  end
end

# =============================================================================
# Connection Tracking for HTTP/2
# =============================================================================

defmodule Http2ConnectionTracker do
  @moduledoc """
  Tracks HTTP/2 connection and stream statistics via telemetry events.

  HTTP/2 differs from HTTP/1.1:
  - Multiple requests multiplex over a single connection
  - [:finch, :connect, :start/stop] fires for new connections
  - [:finch, :request, :start/stop] fires for each request (stream)
  - [:finch, :send, :start/stop] and [:finch, :recv, :start/stop] for data transfer
  """

  use Agent

  def start_link(_opts \\ []) do
    Agent.start_link(
      fn ->
        %{
          connections: 0,
          requests: 0,
          connect_times: [],
          request_times: [],
          send_bytes: 0,
          recv_bytes: 0
        }
      end,
      name: __MODULE__
    )
  end

  def reset do
    Agent.update(__MODULE__, fn _ ->
      %{
        connections: 0,
        requests: 0,
        connect_times: [],
        request_times: [],
        send_bytes: 0,
        recv_bytes: 0
      }
    end)
  end

  def increment_connections do
    Agent.update(__MODULE__, fn state -> %{state | connections: state.connections + 1} end)
  end

  def increment_requests do
    Agent.update(__MODULE__, fn state -> %{state | requests: state.requests + 1} end)
  end

  def add_connect_time(duration_native) do
    duration_ms = System.convert_time_unit(duration_native, :native, :millisecond)

    Agent.update(__MODULE__, fn state ->
      %{state | connect_times: [duration_ms | state.connect_times]}
    end)
  end

  def add_request_time(duration_native) do
    duration_ms = System.convert_time_unit(duration_native, :native, :millisecond)

    Agent.update(__MODULE__, fn state ->
      %{state | request_times: [duration_ms | state.request_times]}
    end)
  end

  def add_send_bytes(bytes) when is_integer(bytes) do
    Agent.update(__MODULE__, fn state ->
      %{state | send_bytes: state.send_bytes + bytes}
    end)
  end

  def add_recv_bytes(bytes) when is_integer(bytes) do
    Agent.update(__MODULE__, fn state ->
      %{state | recv_bytes: state.recv_bytes + bytes}
    end)
  end

  def get_stats do
    state = Agent.get(__MODULE__, & &1)

    connect_stats = calculate_percentiles(state.connect_times)
    request_stats = calculate_percentiles(state.request_times)

    # Calculate multiplexing ratio (requests per connection)
    multiplex_ratio =
      if state.connections > 0 do
        Float.round(state.requests / state.connections, 1)
      else
        0.0
      end

    %{
      connections: state.connections,
      requests: state.requests,
      multiplex_ratio: multiplex_ratio,
      connect_stats: connect_stats,
      request_stats: request_stats,
      send_bytes: state.send_bytes,
      recv_bytes: state.recv_bytes
    }
  end

  defp calculate_percentiles(times) when times == [], do: %{avg: 0, min: 0, max: 0, p95: 0}

  defp calculate_percentiles(times) do
    sorted = Enum.sort(times)
    len = length(sorted)

    %{
      avg: Float.round(Enum.sum(sorted) / len, 1),
      min: List.first(sorted),
      max: List.last(sorted),
      p95: Enum.at(sorted, round(len * 0.95) - 1) || List.last(sorted)
    }
  end

  def attach_telemetry do
    # Track new connections
    :telemetry.attach(
      "h2-load-test-connect-stop",
      [:finch, :connect, :stop],
      fn _event, measurements, _metadata, _config ->
        increment_connections()

        if duration = measurements[:duration] do
          add_connect_time(duration)
        end
      end,
      nil
    )

    # Track HTTP/2 request completion (each stream)
    :telemetry.attach(
      "h2-load-test-request-stop",
      [:finch, :request, :stop],
      fn _event, measurements, _metadata, _config ->
        increment_requests()

        if duration = measurements[:duration] do
          add_request_time(duration)
        end
      end,
      nil
    )

    # Track data sent
    :telemetry.attach(
      "h2-load-test-send-stop",
      [:finch, :send, :stop],
      fn _event, measurements, _metadata, _config ->
        if bytes = measurements[:body_byte_size] do
          add_send_bytes(bytes)
        end
      end,
      nil
    )

    # Track data received
    :telemetry.attach(
      "h2-load-test-recv-stop",
      [:finch, :recv, :stop],
      fn _event, measurements, _metadata, _config ->
        if bytes = measurements[:body_byte_size] do
          add_recv_bytes(bytes)
        end
      end,
      nil
    )
  end

  def detach_telemetry do
    :telemetry.detach("h2-load-test-connect-stop")
    :telemetry.detach("h2-load-test-request-stop")
    :telemetry.detach("h2-load-test-send-stop")
    :telemetry.detach("h2-load-test-recv-stop")
  end
end

defmodule LoadTestHttp2 do
  @moduledoc """
  Load testing script for HTTP/2 INBOUND traffic through the proxy.
  Uses Mint directly for true HTTP/2 client-to-proxy connections.

  Protocol flow:
    Client ──HTTP/2──> Proxy ──HTTP/2──> Mock Server (localhost)
  """

  # Configuration
  @proxy_port 8888

  def run do
    IO.puts("\n🚀 ReactiveProxy HTTP/2 Inbound Load Test")
    IO.puts(String.duplicate("=", 60))
    IO.puts("Testing HTTP/2 client → proxy connections using Mint")

    # Start mock servers
    {:ok, ports} = MockServer.start()

    IO.puts(
      "Target: localhost ports #{MockServer.base_port()}-#{MockServer.base_port() + MockServer.num_ports() - 1}"
    )

    # Start HTTP/2 connection tracking
    Http2ConnectionTracker.start_link()
    Http2ConnectionTracker.attach_telemetry()

    # Check if proxy is available
    proxy_available = check_proxy()

    if not proxy_available do
      IO.puts("⚠️  Warning: Proxy server not running on port #{@proxy_port}")
      IO.puts("   Only direct tests will be run")
    end

    # Run tests
    IO.puts("\n📊 Running HTTP/2 inbound load tests...")
    IO.puts(String.duplicate("-", 60))

    # {name, concurrency, total_requests, num_ports}
    # HTTP/2 multiplexing: workers are assigned to specific ports
    # Each worker creates ONE connection to their assigned port
    # Total connections = concurrency (since each worker → one port)
    # Multiplex ratio = requests / connections
    scenarios = [
      # 10 workers, 10 ports = 10 connections, 100 requests = 10x multiplex
      {"Light load", 10, 100, 10},
      # 20 workers, 10 ports = 20 connections, 500 requests = 25x multiplex
      {"Medium load", 20, 500, 10},
      # 30 workers, 10 ports = 30 connections, 1000 requests = 33x multiplex
      {"Heavy load", 30, 1000, 10},
      # 50 workers, 10 ports = 50 connections, 2000 requests = 40x multiplex
      {"Very heavy load", 50, 2000, 10},
      # 100 workers, 10 ports = 100 connections, 5000 requests = 50x multiplex
      {"Ultra extreme load", 100, 5000, 10}
    ]

    results =
      Enum.map(scenarios, fn {name, concurrency, total, num_ports} ->
        active_ports = Enum.take(ports, num_ports)

        IO.puts(
          "\n🔄 Testing: #{name} (#{concurrency} concurrent, #{total} requests, #{num_ports} ports)"
        )

        # Run direct HTTP/2 test
        IO.puts("   └─ Direct HTTP/2 to mock servers...")
        direct_results = run_scenario(concurrency, total, :direct, active_ports)

        # Run proxy test if available - TRUE HTTP/2 inbound!
        proxy_results =
          if proxy_available do
            IO.puts("   └─ HTTP/2 through proxy to mock servers...")
            run_scenario(concurrency, total, :proxy, active_ports)
          else
            nil
          end

        {name, concurrency, total, direct_results, proxy_results}
      end)

    # Display results
    display_comparison(results, proxy_available)

    IO.puts("\n✅ HTTP/2 Inbound Load test completed")
  end

  defp check_proxy do
    case :gen_tcp.connect(~c"127.0.0.1", @proxy_port, [:binary, active: false], 1000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _} ->
        false
    end
  end

  defp run_scenario(concurrency, total_requests, mode, ports) do
    # Reset telemetry counters before this scenario
    Http2ConnectionTracker.reset()

    start_time = System.monotonic_time(:millisecond)

    # Using HTTP/2 multiplexing - each worker reuses connections per port
    IO.puts("      Multiplexing requests across #{length(ports)} ports...")

    # Create tasks for concurrent requests
    tasks =
      for i <- 1..concurrency do
        requests_per_task = div(total_requests, concurrency)

        Task.async(fn ->
          # Each worker establishes its own connections and reuses them
          run_requests_with_pool(requests_per_task, i, mode, ports)
        end)
      end

    # Wait for all tasks
    results = Enum.map(tasks, &Task.await(&1, 120_000))

    end_time = System.monotonic_time(:millisecond)
    duration = end_time - start_time

    # Get HTTP/2 connection statistics
    h2_stats = Http2ConnectionTracker.get_stats()

    analyze_results(results, duration, total_requests, h2_stats)
  end

  # Run requests with TRUE HTTP/2 multiplexing
  # Each worker is assigned to ONE port based on worker_id
  # All requests from this worker go to that single port = one connection, many streams
  defp run_requests_with_pool(count, worker_id, mode, ports) do
    # Assign this worker to a specific port (round-robin by worker_id)
    assigned_port = Enum.at(ports, rem(worker_id - 1, length(ports)))

    # All requests go to the assigned port
    requests =
      1..count
      |> Enum.map(fn i ->
        request_index = worker_id * count + i
        path = pick_path(request_index)
        {assigned_port, path, i}
      end)

    # Single port = single connection with all requests multiplexed
    {results, connections} =
      run_multiplexed_with_reuse(assigned_port, requests, mode, worker_id, %{})

    # Close the connection
    Enum.each(connections, fn {_port, conn} ->
      if conn && Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)
    end)

    results
  end

  # Run multiple requests on a single connection using HTTP/2 multiplexing
  # Reuses existing connection from worker's connection map, or creates new one
  defp run_multiplexed_with_reuse(port, requests, mode, worker_id, connections) do
    start_time = System.monotonic_time(:millisecond)

    # Get or create connection for this port
    {conn, connections} =
      case Map.get(connections, port) do
        nil ->
          case connect(mode, port) do
            {:ok, conn} ->
              Http2ConnectionTracker.increment_connections()
              {conn, Map.put(connections, port, conn)}

            {:error, _reason} ->
              {nil, connections}
          end

        existing_conn ->
          if Mint.HTTP.open?(existing_conn) do
            {existing_conn, connections}
          else
            # Reconnect if closed
            case connect(mode, port) do
              {:ok, conn} ->
                Http2ConnectionTracker.increment_connections()
                {conn, Map.put(connections, port, conn)}

              {:error, _reason} ->
                {nil, Map.delete(connections, port)}
            end
          end
      end

    if conn == nil do
      # Return errors for all requests on this port
      results =
        Enum.map(requests, fn {_port, path, i} ->
          %{
            status: :error,
            response_time: System.monotonic_time(:millisecond) - start_time,
            error: "connect_failed",
            error_type: :mint_error,
            port: port,
            path: path,
            worker_id: worker_id,
            request_id: i,
            mode: mode
          }
        end)

      {results, connections}
    else
      # Send ALL requests first (non-blocking), collecting refs
      {conn, pending_requests} =
        Enum.reduce(requests, {conn, []}, fn {_port, path, i}, {conn, pending} ->
          case Mint.HTTP.request(conn, "GET", path, [], nil) do
            {:ok, conn, ref} ->
              req_start = System.monotonic_time(:millisecond)
              Http2ConnectionTracker.increment_requests()
              {conn, [{ref, path, i, req_start} | pending]}

            {:error, conn, _reason} ->
              {conn, pending}
          end
        end)

      # Now collect ALL responses
      {conn, results} = collect_all_responses(conn, pending_requests, worker_id, port, mode)

      # Update connection in map for reuse
      connections = Map.put(connections, port, conn)

      {results, connections}
    end
  end

  # Legacy function - kept for reference but not used
  defp run_multiplexed_requests(port, requests, mode, worker_id) do
    start_time = System.monotonic_time(:millisecond)

    case connect(mode, port) do
      {:ok, conn} ->
        Http2ConnectionTracker.increment_connections()

        # Send ALL requests first (non-blocking), collecting refs
        {conn, pending_requests} =
          Enum.reduce(requests, {conn, []}, fn {_port, path, i}, {conn, pending} ->
            case Mint.HTTP.request(conn, "GET", path, [], nil) do
              {:ok, conn, ref} ->
                req_start = System.monotonic_time(:millisecond)
                Http2ConnectionTracker.increment_requests()
                {conn, [{ref, path, i, req_start} | pending]}

              {:error, conn, _reason} ->
                {conn, pending}
            end
          end)

        # Now collect ALL responses
        {conn, results} = collect_all_responses(conn, pending_requests, worker_id, port, mode)

        # Close connection
        if Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)

        results

      {:error, reason} ->
        # Return errors for all requests on this port
        Enum.map(requests, fn {_port, path, i} ->
          %{
            status: :error,
            response_time: System.monotonic_time(:millisecond) - start_time,
            error: "connect_failed:#{inspect(reason)}",
            error_type: :mint_error,
            port: port,
            path: path,
            worker_id: worker_id,
            request_id: i,
            mode: mode
          }
        end)
    end
  end

  # Collect responses for all pending requests
  defp collect_all_responses(conn, pending_requests, worker_id, port, mode) do
    # Build a map of ref -> request info
    pending_map =
      Map.new(pending_requests, fn {ref, path, i, start} ->
        {ref, %{path: path, request_id: i, start_time: start, status: nil, done: false}}
      end)

    # Set overall timeout - 15 seconds to handle high load scenarios
    deadline = System.monotonic_time(:millisecond) + 15_000

    {final_conn, final_pending} = receive_responses_loop(conn, pending_map, deadline)

    # Convert pending map to results
    results =
      final_pending
      |> Enum.map(fn {_ref, info} ->
        end_time = System.monotonic_time(:millisecond)

        if info.done do
          Http2ConnectionTracker.increment_requests()
          Http2ConnectionTracker.add_request_time((end_time - info.start_time) * 1_000_000)

          %{
            status: :success,
            response_time: end_time - info.start_time,
            status_code: info.status || 200,
            port: port,
            path: info.path,
            worker_id: worker_id,
            request_id: info.request_id
          }
        else
          %{
            status: :error,
            response_time: end_time - info.start_time,
            error: "timeout",
            error_type: :mint_error,
            port: port,
            path: info.path,
            worker_id: worker_id,
            request_id: info.request_id,
            mode: mode
          }
        end
      end)

    {final_conn, results}
  end

  defp receive_responses_loop(conn, pending, deadline) do
    now = System.monotonic_time(:millisecond)
    remaining = max(deadline - now, 0)

    # Check if all done
    all_done = Enum.all?(pending, fn {_ref, info} -> info.done end)

    if all_done or remaining <= 0 do
      {conn, pending}
    else
      receive do
        msg ->
          case Mint.HTTP.stream(conn, msg) do
            {:ok, conn, responses} ->
              # Process responses and update pending map
              new_pending =
                Enum.reduce(responses, pending, fn response, acc ->
                  case response do
                    {:status, ref, status} ->
                      update_pending(acc, ref, fn info -> %{info | status: status} end)

                    {:done, ref} ->
                      update_pending(acc, ref, fn info -> %{info | done: true} end)

                    _ ->
                      acc
                  end
                end)

              receive_responses_loop(conn, new_pending, deadline)

            {:error, conn, _reason, _responses} ->
              {conn, pending}

            :unknown ->
              receive_responses_loop(conn, pending, deadline)
          end
      after
        remaining ->
          {conn, pending}
      end
    end
  end

  defp update_pending(pending, ref, update_fn) do
    case Map.get(pending, ref) do
      nil -> pending
      info -> Map.put(pending, ref, update_fn.(info))
    end
  end

  defp connect(:direct, port) do
    Mint.HTTP.connect(:https, "localhost", port,
      transport_opts: [verify: :verify_none],
      timeout: 5_000
    )
  end

  defp connect(:proxy, port) do
    proxy = {:http, "127.0.0.1", @proxy_port, []}

    case Mint.HTTP.connect(:https, "localhost", port,
           proxy: proxy,
           transport_opts: [verify: :verify_none],
           timeout: 5_000
         ) do
      {:ok, conn} ->
        if conn.__struct__ == Mint.HTTP2 do
          {:ok, conn}
        else
          Mint.HTTP.close(conn)
          {:error, :not_http2}
        end

      error ->
        error
    end
  end

  # Distribute requests across ports
  defp pick_port(request_index, ports) do
    Enum.at(ports, rem(request_index, length(ports)))
  end

  # Cycle through paths for variety
  defp pick_path(request_index) do
    paths = ["/fast", "/json", "/slow", "/large", "/health"]
    Enum.at(paths, rem(request_index, length(paths)))
  end

  defp analyze_results(worker_results, duration, total_requests, h2_stats) do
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
      # HTTP/2 specific stats
      h2_connections: h2_stats.connections,
      h2_requests: h2_stats.requests,
      h2_multiplex_ratio: h2_stats.multiplex_ratio,
      h2_connect_avg: h2_stats.connect_stats.avg,
      h2_connect_p95: h2_stats.connect_stats.p95,
      h2_request_avg: h2_stats.request_stats.avg,
      h2_request_p95: h2_stats.request_stats.p95,
      h2_send_bytes: h2_stats.send_bytes,
      h2_recv_bytes: h2_stats.recv_bytes
    }
  end

  defp display_comparison(results, proxy_available) do
    IO.puts("\n")
    IO.puts(String.duplicate("=", 100))
    IO.puts("📊 HTTP/2 INBOUND PERFORMANCE COMPARISON RESULTS")
    IO.puts(String.duplicate("=", 100))

    Enum.each(results, fn {name, concurrency, total, direct, proxy} ->
      IO.puts("\n### #{name}: #{concurrency} concurrent, #{total} requests")
      IO.puts(String.duplicate("-", 80))

      IO.puts(format_row(["Metric", "Direct HTTP/2", "Via Proxy", "Overhead"]))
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

        # HTTP/2 specific statistics
        IO.puts(String.duplicate("-", 80))
        IO.puts("📡 HTTP/2 Multiplexing Statistics:")
        IO.puts(String.duplicate("-", 80))

        IO.puts(
          format_row([
            "H2 connections",
            "#{direct.h2_connections}",
            "#{proxy.h2_connections}",
            "-"
          ])
        )

        IO.puts(
          format_row([
            "H2 streams",
            "#{direct.h2_requests}",
            "#{proxy.h2_requests}",
            "-"
          ])
        )

        IO.puts(
          format_row([
            "Multiplex ratio",
            "#{direct.h2_multiplex_ratio}x",
            "#{proxy.h2_multiplex_ratio}x",
            "-"
          ])
        )

        IO.puts(
          format_row([
            "Connect avg",
            "#{direct.h2_connect_avg}ms",
            "#{proxy.h2_connect_avg}ms",
            format_overhead(direct.h2_connect_avg, proxy.h2_connect_avg)
          ])
        )

        IO.puts(
          format_row([
            "Connect p95",
            "#{direct.h2_connect_p95}ms",
            "#{proxy.h2_connect_p95}ms",
            format_overhead(direct.h2_connect_p95, proxy.h2_connect_p95)
          ])
        )

        IO.puts(
          format_row([
            "Data sent",
            format_bytes(direct.h2_send_bytes),
            format_bytes(proxy.h2_send_bytes),
            "-"
          ])
        )

        IO.puts(
          format_row([
            "Data received",
            format_bytes(direct.h2_recv_bytes),
            format_bytes(proxy.h2_recv_bytes),
            "-"
          ])
        )
      else
        IO.puts(format_row(["Requests/sec", "#{direct.requests_per_sec}", "N/A", "N/A"]))
        IO.puts(format_row(["Success rate", "#{direct.success_rate}%", "N/A", "N/A"]))
        IO.puts(format_row(["Avg response", "#{direct.avg_response}ms", "N/A", "N/A"]))
        IO.puts(String.duplicate("-", 80))
        IO.puts("📡 HTTP/2 Multiplexing Statistics:")
        IO.puts(format_row(["H2 connections", "#{direct.h2_connections}", "N/A", "N/A"]))
        IO.puts(format_row(["H2 streams", "#{direct.h2_requests}", "N/A", "N/A"]))
        IO.puts(format_row(["Multiplex ratio", "#{direct.h2_multiplex_ratio}x", "N/A", "N/A"]))
      end

      # Error details
      if direct.error_count > 0 do
        IO.puts("\n  ⚠️  Direct HTTP/2 errors (#{direct.error_count} total):")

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
      IO.puts("\n💡 HTTP/2 INBOUND PROTOCOL FLOW:")
      IO.puts("   Direct: Client ──HTTP/2──> Mock Server (localhost)")
      IO.puts("   Proxy:  Client ──HTTP/2──> Proxy ──HTTP/2──> Mock Server")
      IO.puts("")
      IO.puts("   ✅ Uses Mint directly for true HTTP/2 client-to-proxy connections")
      IO.puts("   ✅ ALPN negotiates h2 after CONNECT tunnel establishment")

      IO.puts(
        "   ✅ Mock servers run on ports #{MockServer.base_port()}-#{MockServer.base_port() + MockServer.num_ports() - 1}"
      )

      IO.puts("")
      IO.puts("   📌 Key HTTP/2 metrics:")
      IO.puts("   - Multiplex ratio = streams / connections (higher = better reuse)")
      IO.puts("   - Connect time includes TLS + ALPN + HTTP/2 SETTINGS exchange")
      IO.puts("   - Request time = individual stream duration")
    end
  end

  defp format_row(columns) do
    [c1, c2, c3, c4] = columns

    "| #{String.pad_trailing(c1, 18)} | #{String.pad_trailing(c2, 15)} | #{String.pad_trailing(c3, 15)} | #{String.pad_trailing(c4, 15)} |"
  end

  defp format_number(num) when is_float(num) do
    :erlang.float_to_binary(num, decimals: 1)
  end

  defp format_number(num), do: "#{num}"

  defp format_bytes(bytes) when bytes >= 1_048_576 do
    "#{Float.round(bytes / 1_048_576, 1)} MB"
  end

  defp format_bytes(bytes) when bytes >= 1024 do
    "#{Float.round(bytes / 1024, 1)} KB"
  end

  defp format_bytes(bytes), do: "#{bytes} B"

  defp format_overhead(direct, proxy) when is_number(direct) and is_number(proxy) do
    diff = proxy - direct

    cond do
      diff < 0 -> "#{abs(round(diff))}ms faster"
      diff == 0 -> "same"
      true -> "+#{round(diff)}ms"
    end
  end

  defp format_overhead(_, _), do: "-"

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
LoadTestHttp2.run()

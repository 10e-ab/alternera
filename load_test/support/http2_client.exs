# HTTP/2 client for load testing
# Uses Mint library directly for true HTTP/2 multiplexing
# This file is loaded via Code.require_file from the main load_test.exs

defmodule LoadTest.Http2Client do
  @moduledoc """
  HTTP/2 client for load testing with true multiplexing support.
  Uses Mint library directly for HTTP/2 connections.
  """

  alias LoadTest.Common
  alias LoadTest.ConnectionTracker.Http2, as: Tracker

  @proxy_port 8888

  def run_scenario(concurrency, requests_per_iteration, iterations, mode, ports, delay_ms \\ 0, http_methods \\ [:get]) do
    # Reset telemetry counters before this scenario
    Tracker.reset()

    start_time = System.monotonic_time(:millisecond)

    IO.puts("      Multiplexing requests across #{length(ports)} ports...")

    # Calculate requests per worker per iteration
    requests_per_task = div(requests_per_iteration, concurrency)
    actual_total = concurrency * requests_per_task * iterations

    IO.puts("      Running #{iterations} iteration(s) of #{requests_per_task} requests/worker...")
    IO.puts("      Connection reuse: each worker maintains ONE connection across all iterations")

    # Create long-lived worker tasks that handle ALL iterations
    # This allows connection reuse across iterations (Mint connections are process-owned)
    tasks =
      for i <- 1..concurrency do
        Task.async(fn ->
          # Each worker establishes connection ONCE and reuses across all iterations
          run_worker_with_connection_reuse(
            requests_per_task,
            iterations,
            i,
            mode,
            ports,
            delay_ms,
            http_methods
          )
        end)
      end

    # Wait for all workers to complete all iterations
    all_results = Enum.flat_map(tasks, &Task.await(&1, 120_000 * iterations))

    end_time = System.monotonic_time(:millisecond)
    duration = end_time - start_time

    # Get HTTP/2 connection statistics
    h2_stats = Tracker.get_stats()

    IO.puts("      Completed #{length(all_results)} requests in #{iterations} iteration(s)")

    Common.analyze_results([all_results], duration, actual_total, h2_stats)
  end

  # Worker that maintains ONE connection across all iterations
  defp run_worker_with_connection_reuse(
         requests_per_iteration,
         iterations,
         worker_id,
         mode,
         ports,
         delay_ms,
         http_methods
       ) do
    # Assign this worker to a specific port (round-robin by worker_id)
    assigned_port = Enum.at(ports, rem(worker_id - 1, length(ports)))

    # Establish connection ONCE at the start
    case connect(mode, assigned_port) do
      {:ok, conn} ->
        Tracker.increment_connections()

        # Run all iterations on this single connection
        {results, final_conn} =
          Enum.reduce(1..iterations, {[], conn}, fn iteration, {acc_results, conn} ->
            # Log progress for long-running workers
            if iterations > 1 and worker_id == 1 and rem(iteration, 5) == 0 do
              IO.puts("        Worker 1: iteration #{iteration}/#{iterations}...")
            end

            # Build requests for this iteration
            requests =
              1..requests_per_iteration
              |> Enum.map(fn i ->
                request_index = worker_id * requests_per_iteration + i
                {method, path, body} = pick_request(request_index, http_methods)
                {assigned_port, method, path, body, i}
              end)

            # Run requests on the existing connection
            {iter_results, conn} =
              run_multiplexed_on_connection(
                conn,
                requests,
                worker_id,
                assigned_port,
                mode,
                delay_ms
              )

            {acc_results ++ iter_results, conn}
          end)

        # Close connection only after ALL iterations complete
        if final_conn && Mint.HTTP.open?(final_conn) do
          Mint.HTTP.close(final_conn)
        end

        results

      {:error, reason} ->
        # Return errors for all requests across all iterations
        error_str = inspect(reason)
        total_requests = requests_per_iteration * iterations

        for i <- 1..total_requests do
          %{
            status: :error,
            response_time: 0,
            error: error_str,
            error_type: :connect_failed,
            port: assigned_port,
            path: "/",
            worker_id: worker_id,
            request_id: i,
            mode: mode
          }
        end
    end
  end

  # Run multiple requests on an existing connection using HTTP/2 multiplexing
  # Returns {results, updated_conn} for connection reuse
  defp run_multiplexed_on_connection(conn, requests, worker_id, port, mode, delay_ms) do
    # Check if connection is still open, reconnect if needed
    conn =
      if Mint.HTTP.open?(conn) do
        conn
      else
        # Connection was closed (server-side or error), try to reconnect
        case connect(mode, port) do
          {:ok, new_conn} ->
            Tracker.increment_connections()
            new_conn

          {:error, _reason} ->
            nil
        end
      end

    if conn == nil do
      # Return errors for all requests
      results =
        Enum.map(requests, fn {_port, method, path, _body, i} ->
          %{
            status: :error,
            response_time: 0,
            error: "connection_lost",
            error_type: :mint_error,
            port: port,
            path: "#{method} #{path}",
            worker_id: worker_id,
            request_id: i,
            mode: mode
          }
        end)

      {results, nil}
    else
      # Send requests with optional pacing (non-blocking), collecting refs
      {conn, pending_requests, send_errors} =
        Enum.with_index(requests)
        |> Enum.reduce({conn, [], []}, fn {{_port, method, path, body, i}, idx}, {conn, pending, errors} ->
          # Apply pacing delay between requests (except the first)
          if delay_ms > 0 and idx > 0, do: Process.sleep(delay_ms)

          # Build headers based on whether we have a body
          headers =
            if body do
              [{"content-type", "application/json"}]
            else
              []
            end

          # Use streaming for large bodies that exceed HTTP/2 flow control window
          case send_request_with_body(conn, method, path, headers, body) do
            {:ok, conn, ref} ->
              req_start = System.monotonic_time(:millisecond)
              Tracker.increment_requests()
              {conn, [{ref, "#{method} #{path}", i, req_start} | pending], errors}

            {:error, conn, reason} ->
              # Track failed sends as errors instead of silently dropping
              error_result = %{
                status: :error,
                response_time: 0,
                error: inspect(reason),
                error_type: :send_failed,
                port: port,
                path: "#{method} #{path}",
                worker_id: worker_id,
                request_id: i,
                mode: mode
              }
              {conn, pending, [error_result | errors]}
          end
        end)

      # Collect ALL responses
      {conn, results} = collect_all_responses(conn, pending_requests, worker_id, port, mode)

      # Include send errors in results
      {results ++ send_errors, conn}
    end
  end

  # Collect responses for all pending requests
  defp collect_all_responses(conn, pending_requests, worker_id, port, mode) do
    # Build a map of ref -> request info
    pending_map =
      Map.new(pending_requests, fn {ref, path, i, start} ->
        {ref, %{path: path, request_id: i, start_time: start, status: nil, done: false}}
      end)

    # Set overall timeout - 30 seconds to handle high load scenarios
    deadline = System.monotonic_time(:millisecond) + 30_000

    {final_conn, final_pending} = receive_responses_loop(conn, pending_map, deadline)

    # Convert pending map to results
    results =
      final_pending
      |> Enum.map(fn {_ref, info} ->
        end_time = System.monotonic_time(:millisecond)

        if info.done do
          Tracker.increment_requests()
          Tracker.add_request_time((end_time - info.start_time) * 1_000_000)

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

  # Send a request, using streaming for large bodies that exceed HTTP/2 flow control window
  # HTTP/2 default window is 65535 bytes, so we use 60KB as threshold for safety margin
  @flow_control_threshold 60_000
  # Maximum chunk size for streaming (16KB is a safe size)
  @max_chunk_size 16_384

  defp send_request_with_body(conn, method, path, headers, nil) do
    # No body - send directly
    Mint.HTTP.request(conn, method, path, headers, nil)
  end

  defp send_request_with_body(conn, method, path, headers, body) when byte_size(body) <= @flow_control_threshold do
    # Small body - send directly
    Mint.HTTP.request(conn, method, path, headers, body)
  end

  defp send_request_with_body(conn, method, path, headers, body) do
    # Large body - use streaming to handle HTTP/2 flow control
    # Start the request with :stream to indicate we'll send body separately
    case Mint.HTTP.request(conn, method, path, headers, :stream) do
      {:ok, conn, ref} ->
        # Stream the body in chunks, handling flow control window updates
        case stream_body_with_flow_control(conn, ref, body) do
          {:ok, conn} -> {:ok, conn, ref}
          {:error, conn, reason} -> {:error, conn, reason}
        end

      {:error, conn, reason} ->
        {:error, conn, reason}
    end
  end

  # Stream body data, respecting HTTP/2 flow control
  defp stream_body_with_flow_control(conn, ref, body) do
    stream_body_chunks(conn, ref, body, 0)
  end

  # Recursively send body chunks, waiting for window updates when needed
  defp stream_body_chunks(conn, ref, body, offset) when offset >= byte_size(body) do
    # All data sent, send EOF
    case Mint.HTTP2.stream_request_body(conn, ref, :eof) do
      {:ok, conn} -> {:ok, conn}
      {:error, conn, reason} -> {:error, conn, reason}
    end
  end

  defp stream_body_chunks(conn, ref, body, offset) do
    # Check available window sizes (both stream and connection level)
    stream_window = Mint.HTTP2.get_window_size(conn, {:request, ref})
    conn_window = Mint.HTTP2.get_window_size(conn, :connection)

    # Use the minimum of both windows and our max chunk size
    available_window = min(stream_window, conn_window)

    if available_window <= 0 do
      # No window space available, need to wait for WINDOW_UPDATE
      case wait_for_window_update(conn) do
        {:ok, conn} -> stream_body_chunks(conn, ref, body, offset)
        {:error, conn, reason} -> {:error, conn, reason}
      end
    else
      remaining = byte_size(body) - offset
      # Chunk size is minimum of: remaining data, available window, max chunk size
      chunk_size = min(remaining, min(available_window, @max_chunk_size))
      chunk = binary_part(body, offset, chunk_size)

      case Mint.HTTP2.stream_request_body(conn, ref, chunk) do
        {:ok, conn} ->
          # Successfully sent chunk, continue with next chunk
          stream_body_chunks(conn, ref, body, offset + chunk_size)

        {:error, conn, %Mint.HTTPError{reason: {:exceeds_window_size, _window_type, _window_size}}} ->
          # Race condition - window changed between check and send
          # Wait for window update and retry
          case wait_for_window_update(conn) do
            {:ok, conn} -> stream_body_chunks(conn, ref, body, offset)
            {:error, conn, reason} -> {:error, conn, reason}
          end

        {:error, conn, reason} ->
          {:error, conn, reason}
      end
    end
  end

  # Wait for a WINDOW_UPDATE frame from the server
  defp wait_for_window_update(conn, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_for_window_update(conn, deadline)
  end

  defp do_wait_for_window_update(conn, deadline) do
    now = System.monotonic_time(:millisecond)
    remaining = max(deadline - now, 0)

    if remaining <= 0 do
      {:error, conn, :window_update_timeout}
    else
      receive do
        msg ->
          case Mint.HTTP.stream(conn, msg) do
            {:ok, conn, _responses} ->
              # Process all responses and check if we now have window space
              # The window update might have been processed as part of stream/2
              stream_window = Mint.HTTP2.get_window_size(conn, :connection)
              if stream_window > 0 do
                {:ok, conn}
              else
                # Keep waiting for window update
                do_wait_for_window_update(conn, deadline)
              end

            {:error, conn, reason, _responses} ->
              {:error, conn, reason}

            :unknown ->
              do_wait_for_window_update(conn, deadline)
          end
      after
        remaining ->
          {:error, conn, :window_update_timeout}
      end
    end
  end

  defp connect(:direct, port) do
    local_ip = LoadTest.Setup.load_test_ip_tuple()

    case Mint.HTTP.connect(:https, "localhost", port,
           transport_opts: [ip: local_ip, verify: :verify_none],
           timeout: 5_000
         ) do
      {:ok, conn} -> process_initial_settings(conn)
      error -> error
    end
  end

  defp connect(:proxy, port) do
    # Bind to load test IP so proxy sees requests from this source
    # For proxy connections, the IP must be in the proxy opts (for the TCP connection to proxy)
    local_ip = LoadTest.Setup.load_test_ip_tuple()
    proxy = {:http, "127.0.0.1", @proxy_port, [transport_opts: [ip: local_ip]]}

    case Mint.HTTP.connect(:https, "localhost", port,
           proxy: proxy,
           transport_opts: [
             verify: :verify_none,
             verify_fun: {fn _, _, state -> {:valid, state} end, []}
           ],
           timeout: 5_000
         ) do
      {:ok, conn} ->
        if conn.__struct__ == Mint.HTTP2 do
          process_initial_settings(conn)
        else
          Mint.HTTP.close(conn)
          {:error, :not_http2}
        end

      error ->
        error
    end
  end

  # Process any pending messages after connection to receive SETTINGS frame
  # This ensures we know the server's max_concurrent_streams before sending requests
  defp process_initial_settings(conn) do
    receive do
      message ->
        case Mint.HTTP.stream(conn, message) do
          {:ok, conn, _responses} -> process_initial_settings(conn)
          {:error, conn, _reason, _responses} -> {:ok, conn}
          :unknown -> process_initial_settings(conn)
        end
    after
      100 -> {:ok, conn}
    end
  end

  # Pick endpoint path, method, and optional body
  # Returns {method, path, body} tuple
  defp pick_request(request_index, http_methods) do
    # Build endpoint configs based on allowed methods
    endpoint_configs = build_endpoint_configs(http_methods, request_index)

    Enum.at(endpoint_configs, rem(request_index, length(endpoint_configs)))
  end

  # Build endpoint configurations based on allowed HTTP methods
  defp build_endpoint_configs(http_methods, request_index) do
    configs = []

    # GET endpoints (4 variants for variety)
    configs = if :get in http_methods do
      configs ++ [
        {"GET", "/fast", nil},
        {"GET", "/slow", nil},
        {"GET", "/json", nil},
        {"GET", "/large", nil}
      ]
    else
      configs
    end

    # POST endpoints (3 variants: 2 small, 1 large)
    configs = if :post in http_methods do
      configs ++ [
        {"POST", "/data", small_json_body()},
        {"POST", "/data", small_json_body()},
        {"POST", "/large", large_json_body()}
      ]
    else
      configs
    end

    # PUT endpoint
    configs = if :put in http_methods do
      configs ++ [{"PUT", "/data/#{request_index}", update_json_body(request_index)}]
    else
      configs
    end

    # PATCH endpoint
    configs = if :patch in http_methods do
      configs ++ [{"PATCH", "/data/#{request_index}", patch_json_body()}]
    else
      configs
    end

    # DELETE endpoint
    configs = if :delete in http_methods do
      configs ++ [{"DELETE", "/data/#{request_index}", nil}]
    else
      configs
    end

    # Fallback to GET if no methods matched
    if configs == [] do
      [{"GET", "/fast", nil}]
    else
      configs
    end
  end

  # Small JSON body for POST requests (~100 bytes)
  defp small_json_body do
    Jason.encode!(%{
      name: "Test User",
      email: "test@example.com",
      timestamp: System.system_time(:millisecond)
    })
  end

  # Large JSON body for POST requests (~73KB)
  defp large_json_body do
    Jason.encode!(%{
      data: Enum.map(1..100, fn i ->
        %{id: i, content: String.duplicate("x", 700)}
      end)
    })
  end

  # Update body for PUT requests
  defp update_json_body(id) do
    Jason.encode!(%{
      id: id,
      name: "Updated User #{id}",
      email: "updated#{id}@example.com",
      updated_at: System.system_time(:millisecond)
    })
  end

  # Partial update body for PATCH requests
  defp patch_json_body do
    Jason.encode!(%{
      status: "active",
      modified: true
    })
  end

  # =============================================================================
  # Display functions for HTTP/2 specific metrics
  # =============================================================================

  def display_h2_stats(direct, proxy) do
    IO.puts(String.duplicate("-", 80))
    IO.puts("📡 HTTP/2 Multiplexing Statistics:")
    IO.puts(String.duplicate("-", 80))

    IO.puts(
      Common.format_row([
        "H2 connections",
        "#{direct.h2_connections}",
        "#{proxy.h2_connections}",
        "-"
      ])
    )

    IO.puts(
      Common.format_row([
        "H2 streams",
        "#{direct.h2_requests}",
        "#{proxy.h2_requests}",
        "-"
      ])
    )

    IO.puts(
      Common.format_row([
        "Multiplex ratio",
        "#{direct.h2_multiplex_ratio}x",
        "#{proxy.h2_multiplex_ratio}x",
        "-"
      ])
    )

    IO.puts(
      Common.format_row([
        "Connect avg",
        "#{direct.h2_connect_avg}ms",
        "#{proxy.h2_connect_avg}ms",
        Common.format_overhead(direct.h2_connect_avg, proxy.h2_connect_avg)
      ])
    )

    IO.puts(
      Common.format_row([
        "Connect p95",
        "#{direct.h2_connect_p95}ms",
        "#{proxy.h2_connect_p95}ms",
        Common.format_overhead(direct.h2_connect_p95, proxy.h2_connect_p95)
      ])
    )

    IO.puts(
      Common.format_row([
        "Data sent",
        Common.format_bytes(direct.h2_send_bytes),
        Common.format_bytes(proxy.h2_send_bytes),
        "-"
      ])
    )

    IO.puts(
      Common.format_row([
        "Data received",
        Common.format_bytes(direct.h2_recv_bytes),
        Common.format_bytes(proxy.h2_recv_bytes),
        "-"
      ])
    )
  end

  def display_no_proxy_h2_stats(direct) do
    IO.puts(String.duplicate("-", 80))
    IO.puts("📡 HTTP/2 Multiplexing Statistics:")
    IO.puts(Common.format_row(["H2 connections", "#{direct.h2_connections}", "N/A", "N/A"]))
    IO.puts(Common.format_row(["H2 streams", "#{direct.h2_requests}", "N/A", "N/A"]))
    IO.puts(Common.format_row(["Multiplex ratio", "#{direct.h2_multiplex_ratio}x", "N/A", "N/A"]))
  end

  def display_summary(base_port, num_ports) do
    IO.puts("\n💡 HTTP/2 INBOUND PROTOCOL FLOW:")
    IO.puts("   Direct: Client ──HTTP/2──> Mock Server (localhost)")
    IO.puts("   Proxy:  Client ──HTTP/2──> Proxy ──HTTP/2──> Mock Server")
    IO.puts("")
    IO.puts("   ✅ Uses Mint directly for true HTTP/2 client-to-proxy connections")
    IO.puts("   ✅ ALPN negotiates h2 after CONNECT tunnel establishment")
    IO.puts("   ✅ Mock servers run on ports #{base_port}-#{base_port + num_ports - 1}")
    IO.puts("")
    IO.puts("   📌 HTTP method endpoints:")
    IO.puts("   - GET: /fast, /slow, /json, /large (~73KB response)")
    IO.puts("   - POST: /data (small body), /large (~73KB request body)")
    IO.puts("   - PUT: /data/:id (update operations)")
    IO.puts("   - PATCH: /data/:id (partial updates)")
    IO.puts("   - DELETE: /data/:id (delete operations)")
    IO.puts("   Use --methods to select which methods to test (default: get)")
    IO.puts("")
    IO.puts("   📌 Key HTTP/2 metrics:")
    IO.puts("   - Multiplex ratio = streams / connections (higher = better reuse)")
    IO.puts("   - Connect time includes TLS + ALPN + HTTP/2 SETTINGS exchange")
    IO.puts("   - Request time = individual stream duration")
  end
end

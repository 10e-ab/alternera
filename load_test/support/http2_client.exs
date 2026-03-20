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

  # Environment variable support for remote testing
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))

  def run_scenario(
        concurrency,
        requests_per_iteration,
        iterations,
        mode,
        ports,
        delay_ms \\ 0,
        http_methods \\ [:get],
        payload_mode \\ :small,
        scheme \\ :https
      ) do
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
            http_methods,
            payload_mode,
            scheme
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
         http_methods,
         payload_mode,
         scheme
       ) do
    # Assign this worker to a specific port (round-robin by worker_id)
    assigned_port = Enum.at(ports, rem(worker_id - 1, length(ports)))

    # Establish connection ONCE at the start
    case connect(mode, assigned_port, scheme) do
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
                {method, path, body} = pick_request(request_index, http_methods, payload_mode)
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
                delay_ms,
                scheme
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
            bytes_received: 0,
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
  defp run_multiplexed_on_connection(conn, requests, worker_id, port, mode, delay_ms, scheme) do
    # Check if connection is still open, reconnect if needed
    conn =
      if conn != nil and Mint.HTTP.open?(conn) do
        conn
      else
        # Connection was closed (server-side or error), try to reconnect
        case connect(mode, port, scheme) do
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
            bytes_received: 0,
            port: port,
            path: "#{method} #{path}",
            worker_id: worker_id,
            request_id: i,
            mode: mode
          }
        end)

      {results, nil}
    else
      # Send requests, deferring any that exceed max_concurrent_streams.
      # Deferred requests are sent inside stream_and_collect as stream slots free up.
      {conn, pending_requests, send_errors, deferred_requests} =
        Enum.with_index(requests)
        |> Enum.reduce({conn, [], [], []}, fn {{req_port, method, path, body, i}, idx},
                                               {conn, pending, errors, deferred} ->
          # Apply pacing delay between requests (except the first)
          if delay_ms > 0 and idx > 0, do: Process.sleep(delay_ms)

          # Build headers - always include Host header with target port
          # For h2c mode, use the stored target port; for HTTPS/connect modes,
          # use the assigned port so the proxy routes to the correct backend
          h2c_target_port = Process.get(:h2c_target_port)
          target_port = h2c_target_port || req_port

          # Phase 2: Start with test headers for remote testing
          base_headers = Common.get_test_headers()

          base_headers =
            if target_port do
              [{"host", "localhost:#{target_port}"} | base_headers]
            else
              base_headers
            end

          headers =
            if body do
              [{"content-type", "application/json"} | base_headers]
            else
              base_headers
            end

          # Start request - for large bodies, just send headers and track body for later
          req_start = System.monotonic_time(:millisecond)

          case start_request(conn, method, path, headers, body) do
            {:ok, conn, ref, pending_body} ->
              Tracker.increment_requests()
              # pending_body is nil for small bodies (already sent), or {body, 0} for large bodies
              {conn, [{ref, "#{method} #{path}", i, req_start, pending_body} | pending],
               errors, deferred}

            {:error, conn, %Mint.HTTPError{reason: :too_many_concurrent_requests}} ->
              # Defer for later - will be sent as stream slots free up
              {conn, pending, errors,
               [{method, path, headers, body, i} | deferred]}

            {:error, conn, reason} ->
              # Non-retriable error
              error_result = %{
                status: :error,
                response_time: 0,
                error: inspect(reason),
                error_type: :send_failed,
                bytes_received: 0,
                port: port,
                path: "#{method} #{path}",
                worker_id: worker_id,
                request_id: i,
                mode: mode
              }

              {conn, pending, [error_result | errors], deferred}
          end
        end)

      # Stream large bodies, send deferred requests, and collect responses.
      # Deferred requests are sent as stream slots free up (from completed responses
      # or SETTINGS updates increasing max_concurrent_streams).
      {conn, results} =
        stream_and_collect(
          conn,
          pending_requests,
          Enum.reverse(deferred_requests),
          worker_id,
          port,
          mode
        )

      # Include send errors in results
      {results ++ send_errors, conn}
    end
  end

  # Unified loop that streams pending bodies, sends deferred requests, and collects responses.
  # This handles HTTP/2's bidirectional nature properly.
  # deferred_requests: requests that couldn't be sent due to max_concurrent_streams limit.
  #   They'll be sent as stream slots free up (from completed responses or SETTINGS updates).
  defp stream_and_collect(conn, pending_requests, deferred_requests, worker_id, port, mode) do
    # Build tracking state
    # pending_bodies: %{ref => {body, offset}} for bodies still being sent
    # pending_responses: %{ref => info} for responses not yet complete
    pending_bodies =
      pending_requests
      |> Enum.filter(fn {_ref, _path, _i, _start, pending} -> pending != nil end)
      |> Map.new(fn {ref, _path, _i, _start, {body, offset}} -> {ref, {body, offset}} end)

    pending_responses =
      Map.new(pending_requests, fn {ref, path, i, start, _pending} ->
        {ref, %{path: path, request_id: i, start_time: start, end_time: nil, status: nil, done: false, bytes_received: 0, stream_error: nil}}
      end)

    deadline = System.monotonic_time(:millisecond) + 60_000

    {final_conn, _final_bodies, final_responses, _remaining_deferred} =
      stream_and_collect_loop(
        conn,
        pending_bodies,
        pending_responses,
        deferred_requests,
        deadline
      )

    # Convert to results
    results =
      Enum.map(final_responses, fn {_ref, info} ->
        end_time = info.end_time || System.monotonic_time(:millisecond)

        cond do
          info.done and info.stream_error != nil ->
            # Stream was reset by server (e.g. RST_STREAM REFUSED_STREAM from budget exhaustion)
            # This is a fast rejection, not a slow timeout.
            Tracker.increment_errors()
            %{
              status: :error,
              response_time: end_time - info.start_time,
              error: inspect(info.stream_error),
              error_type: :stream_refused,
              bytes_received: 0,
              port: port,
              path: info.path,
              worker_id: worker_id,
              request_id: info.request_id,
              mode: mode
            }

          info.done ->
            Tracker.increment_requests()
            Tracker.add_request_time((end_time - info.start_time) * 1_000_000)

            status_code = info.status
            is_success = is_integer(status_code) and status_code >= 200 and status_code < 300

            if is_success do
              %{
                status: :success,
                response_time: end_time - info.start_time,
                status_code: status_code,
                bytes_received: info.bytes_received,
                port: port,
                path: info.path,
                worker_id: worker_id,
                request_id: info.request_id
              }
            else
              %{
                status: :error,
                response_time: end_time - info.start_time,
                error: if(is_integer(status_code), do: "HTTP #{status_code}", else: "no_status_received"),
                error_type: if(is_integer(status_code), do: :http_error, else: :no_status),
                status_code: status_code,
                bytes_received: info.bytes_received,
                port: port,
                path: info.path,
                worker_id: worker_id,
                request_id: info.request_id,
                mode: mode
              }
            end

          true ->
            # Deadline exceeded without any response or reset — true upstream timeout
            %{
              status: :error,
              response_time: end_time - info.start_time,
              error: "timeout",
              error_type: :mint_error,
              bytes_received: 0,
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

  defp stream_and_collect_loop(conn, pending_bodies, pending_responses, deferred, deadline) do
    now = System.monotonic_time(:millisecond)
    remaining = max(deadline - now, 0)

    # Check if all work is done
    all_responses_done =
      deferred == [] and
        Enum.all?(pending_responses, fn {_ref, info} -> info.done end)

    if all_responses_done or remaining <= 0 do
      {conn, pending_bodies, pending_responses, deferred}
    else
      # First, drain ALL pending socket messages to process any WINDOW_UPDATE frames
      {conn, pending_responses} = drain_all_messages(conn, pending_responses)

      # Try to send deferred requests now that stream slots may have freed up
      # (from completed responses or SETTINGS updates increasing max_concurrent_streams)
      {conn, pending_bodies, pending_responses, deferred} =
        try_send_deferred(conn, pending_bodies, pending_responses, deferred)

      # Then try to send chunks for pending bodies
      {conn, pending_bodies} = try_send_body_chunks(conn, pending_bodies, pending_responses)

      # Wait for new messages (only if we still have work to do)
      bodies_pending? = map_size(pending_bodies) > 0
      has_deferred? = deferred != []

      responses_pending? =
        has_deferred? or Enum.any?(pending_responses, fn {_ref, info} -> not info.done end)

      if bodies_pending? or responses_pending? do
        # Wait longer for WINDOW_UPDATE if we have pending bodies
        wait_time = if bodies_pending?, do: min(remaining, 100), else: min(remaining, 10)

        receive do
          msg ->
            case Mint.HTTP.stream(conn, msg) do
              {:ok, conn, responses} ->
                pending_responses = process_responses(pending_responses, responses)

                stream_and_collect_loop(
                  conn,
                  pending_bodies,
                  pending_responses,
                  deferred,
                  deadline
                )

              {:error, conn, _reason, _responses} ->
                {conn, pending_bodies, pending_responses, deferred}

              :unknown ->
                stream_and_collect_loop(
                  conn,
                  pending_bodies,
                  pending_responses,
                  deferred,
                  deadline
                )
            end
        after
          wait_time ->
            stream_and_collect_loop(conn, pending_bodies, pending_responses, deferred, deadline)
        end
      else
        {conn, pending_bodies, pending_responses, deferred}
      end
    end
  end

  # Try to send as many deferred requests as possible (until hitting max_concurrent_streams again)
  defp try_send_deferred(conn, pending_bodies, pending_responses, []), do:
    {conn, pending_bodies, pending_responses, []}

  defp try_send_deferred(conn, pending_bodies, pending_responses, [req | rest] = deferred) do
    {method, path, headers, body, i} = req

    case start_request(conn, method, path, headers, body) do
      {:ok, conn, ref, pending_body} ->
        req_start = System.monotonic_time(:millisecond)
        Tracker.increment_requests()

        # Add to pending_responses tracking
        pending_responses =
          Map.put(pending_responses, ref, %{
            path: "#{method} #{path}",
            request_id: i,
            start_time: req_start,
            end_time: nil,
            status: nil,
            done: false,
            bytes_received: 0,
            stream_error: nil
          })

        # Add to pending_bodies if large body
        pending_bodies =
          if pending_body, do: Map.put(pending_bodies, ref, pending_body), else: pending_bodies

        # Try to send more
        try_send_deferred(conn, pending_bodies, pending_responses, rest)

      {:error, conn, %Mint.HTTPError{reason: :too_many_concurrent_requests}} ->
        # Still at capacity, keep remaining deferred
        {conn, pending_bodies, pending_responses, deferred}

      {:error, conn, reason} ->
        # Record error for this request and try the next
        {_method, _path, _headers, _body, i} = req
        IO.puts("⚠️  Deferred request ##{i} failed: #{inspect(reason)}")
        Tracker.increment_errors()
        try_send_deferred(conn, pending_bodies, pending_responses, rest)
    end
  end

  # Try to send one chunk for each pending body (non-blocking, respects flow control)
  # Also takes pending_responses to check if request is still active
  defp try_send_body_chunks(conn, pending_bodies, _pending_responses)
       when map_size(pending_bodies) == 0 do
    {conn, pending_bodies}
  end

  defp try_send_body_chunks(conn, pending_bodies, pending_responses) do
    Enum.reduce(pending_bodies, {conn, %{}}, fn {ref, {body, offset}}, {conn, acc} ->
      # Check if request is still active (not done and not errored)
      request_active? =
        case Map.get(pending_responses, ref) do
          %{done: true} -> false
          nil -> false
          _ -> true
        end

      if not request_active? do
        # Request already completed, drop this body
        {conn, acc}
      else
        if offset >= byte_size(body) do
          # Body fully sent, send EOF
          case Mint.HTTP2.stream_request_body(conn, ref, :eof) do
            {:ok, conn} -> {conn, acc}
            {:error, conn, _} -> {conn, acc}
          end
        else
          # Try to send a chunk
          case try_send_one_chunk(conn, ref, body, offset) do
            {:ok, conn, new_offset} ->
              if new_offset >= byte_size(body) do
                # Body fully sent, send EOF
                case Mint.HTTP2.stream_request_body(conn, ref, :eof) do
                  {:ok, conn} -> {conn, acc}
                  {:error, conn, _} -> {conn, acc}
                end
              else
                {conn, Map.put(acc, ref, {body, new_offset})}
              end

            {:blocked, conn} ->
              # Keep for next round
              {conn, Map.put(acc, ref, {body, offset})}

            {:error, conn} ->
              # Drop this body on error
              {conn, acc}
          end
        end
      end
    end)
  end

  # Drain all pending socket messages to process WINDOW_UPDATE and responses
  defp drain_all_messages(conn, pending_responses) do
    receive do
      msg ->
        case Mint.HTTP.stream(conn, msg) do
          {:ok, conn, responses} ->
            pending_responses = process_responses(pending_responses, responses)
            drain_all_messages(conn, pending_responses)

          {:error, conn, _reason, _responses} ->
            {conn, pending_responses}

          :unknown ->
            drain_all_messages(conn, pending_responses)
        end
    after
      0 -> {conn, pending_responses}
    end
  end

  defp process_responses(pending_responses, responses) do
    Enum.reduce(responses, pending_responses, fn response, acc ->
      case response do
        {:status, ref, status} ->
          update_pending_map(acc, ref, fn info -> %{info | status: status} end)

        {:data, ref, data} ->
          update_pending_map(acc, ref, fn info ->
            %{info | bytes_received: info.bytes_received + byte_size(data)}
          end)

        {:done, ref} ->
          update_pending_map(acc, ref, fn info ->
            %{info | done: true, end_time: System.monotonic_time(:millisecond)}
          end)

        {:error, ref, reason} ->
          # Stream reset by server (RST_STREAM) — mark done with error so we don't
          # wait the full 60s deadline. This includes REFUSED_STREAM from budget
          # exhaustion and other stream-level errors.
          update_pending_map(acc, ref, fn info ->
            %{info | done: true, stream_error: reason, end_time: System.monotonic_time(:millisecond)}
          end)

        _ ->
          acc
      end
    end)
  end

  defp update_pending_map(map, ref, update_fn) do
    case Map.get(map, ref) do
      nil -> map
      info -> Map.put(map, ref, update_fn.(info))
    end
  end

  # =============================================================================
  # Non-blocking request initiation for proper HTTP/2 multiplexing
  # =============================================================================

  # Threshold for considering a body "large" (needs streaming)
  # HTTP/2 default CONNECTION window is 65535 bytes
  # We must stream anything larger than this on fresh connections
  @flow_control_threshold 60_000
  # Maximum chunk size for streaming (16KB)
  @max_chunk_size 16_384

  # Start a request, returning the ref and any pending body that needs to be streamed
  # Returns {:ok, conn, ref, pending_body} where pending_body is nil or {body, offset}
  defp start_request(conn, method, path, headers, nil) do
    # No body - send directly
    case Mint.HTTP.request(conn, method, path, headers, nil) do
      {:ok, conn, ref} -> {:ok, conn, ref, nil}
      {:error, conn, reason} -> {:error, conn, reason}
    end
  end

  defp start_request(conn, method, path, headers, body)
       when byte_size(body) <= @flow_control_threshold do
    # Small body - send directly
    case Mint.HTTP.request(conn, method, path, headers, body) do
      {:ok, conn, ref} -> {:ok, conn, ref, nil}
      {:error, conn, reason} -> {:error, conn, reason}
    end
  end

  defp start_request(conn, method, path, headers, body) do
    # Large body - start streaming mode and return pending body info
    case Mint.HTTP.request(conn, method, path, headers, :stream) do
      {:ok, conn, ref} -> {:ok, conn, ref, {body, 0}}
      {:error, conn, reason} -> {:error, conn, reason}
    end
  end

  # Try to send one chunk of data for a request
  # Returns {:ok, conn, new_offset}, {:blocked, conn}, or {:error, conn}
  defp try_send_one_chunk(conn, ref, body, offset) do
    # Check both stream and connection windows
    # Wrap in try/catch as the request may have been closed by the server
    try do
      stream_window = Mint.HTTP2.get_window_size(conn, {:request, ref})
      conn_window = Mint.HTTP2.get_window_size(conn, :connection)
      available = min(stream_window, conn_window)

      if available <= 0 do
        {:blocked, conn}
      else
        remaining = byte_size(body) - offset
        chunk_size = min(remaining, min(available, @max_chunk_size))
        chunk = binary_part(body, offset, chunk_size)

        case Mint.HTTP2.stream_request_body(conn, ref, chunk) do
          {:ok, conn} ->
            {:ok, conn, offset + chunk_size}

          {:error, conn, %Mint.HTTPError{reason: {:exceeds_window_size, _, _}}} ->
            {:blocked, conn}

          {:error, conn, _reason} ->
            {:error, conn}
        end
      end
    rescue
      ArgumentError ->
        # Request was already closed by the server (RST_STREAM or similar)
        {:error, conn}
    end
  end

  defp connect(mode, port, scheme)

  defp connect(:direct, port, scheme) do
    local_ip = LoadTest.Setup.load_test_ip_tuple()

    transport_opts =
      if scheme == :https do
        [ip: local_ip, verify: :verify_none]
      else
        [ip: local_ip]
      end

    case Mint.HTTP.connect(scheme, "localhost", port,
           mode: :active,
           transport_opts: transport_opts,
           timeout: 5_000
         ) do
      {:ok, conn} ->
        # For plain HTTP, we get HTTP/1.1 (HTTP/2 cleartext h2c is not commonly supported)
        # For HTTPS, we should get HTTP/2 via ALPN
        if scheme == :https do
          process_initial_settings(conn)
        else
          {:ok, conn}
        end

      error ->
        error
    end
  end

  defp connect(:proxy, port, scheme) do
    # Bind to load test IP so proxy sees requests from this source
    local_ip = LoadTest.Setup.load_test_ip_tuple()

    if scheme == :https do
      # For HTTPS targets: use HTTP CONNECT to proxy, then TLS/HTTP/2 inside tunnel
      # The proxy listens on plaintext HTTP/1.1 port 8888
      proxy =
        {:http, @proxy_host, @proxy_port,
         [
           transport_opts: [ip: local_ip]
         ]}

      case Mint.HTTP.connect(:https, "localhost", port,
             mode: :active,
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
    else
      # For HTTP targets: use h2c (HTTP/2 cleartext) to proxy
      # Store target info for later use in requests
      case Mint.HTTP2.connect(:http, @proxy_host, @proxy_port,
             mode: :active,
             transport_opts: [ip: local_ip],
             timeout: 5_000
           ) do
        {:ok, conn} ->
          # Store target port in process dictionary for request building
          Process.put(:h2c_target_port, port)
          process_initial_settings(conn)

        error ->
          error
      end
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
  defp pick_request(request_index, http_methods, payload_mode) do
    # Build endpoint configs based on allowed methods and payload mode
    endpoint_configs = build_endpoint_configs(http_methods, request_index, payload_mode)

    Enum.at(endpoint_configs, rem(request_index, length(endpoint_configs)))
  end

  # Build endpoint configurations based on allowed HTTP methods and payload mode
  # :small = fast endpoints with small responses (~100 bytes)
  # :medium = medium payloads (~73KB request/response bodies)
  defp build_endpoint_configs(http_methods, request_index, payload_mode) do
    configs = []

    # GET endpoints - vary based on payload mode
    configs =
      if :get in http_methods do
        case payload_mode do
          :small ->
            # Small: fast endpoints with minimal responses
            configs ++
              [
                {"GET", "/fast", nil},
                {"GET", "/json", nil},
                {"GET", "/health", nil}
              ]

          :medium ->
            # Medium: ~73KB response bodies
            configs ++
              [
                {"GET", "/medium", nil},
                {"GET", "/medium", nil},
                {"GET", "/json", nil}
              ]
        end
      else
        configs
      end

    # POST endpoints - vary based on payload mode
    configs =
      if :post in http_methods do
        case payload_mode do
          :small ->
            # Small: small request bodies
            configs ++
              [
                {"POST", "/small", small_json_body()},
                {"POST", "/small", small_json_body()}
              ]

          :medium ->
            # Medium: ~73KB request bodies
            configs ++
              [
                {"POST", "/medium", medium_json_body()},
                {"POST", "/medium", medium_json_body()}
              ]
        end
      else
        configs
      end

    # PUT endpoints - vary based on payload mode
    configs =
      if :put in http_methods do
        case payload_mode do
          :small ->
            configs ++ [{"PUT", "/small/#{request_index}", update_json_body(request_index)}]

          :medium ->
            configs ++ [{"PUT", "/medium/#{request_index}", medium_json_body()}]
        end
      else
        configs
      end

    # PATCH endpoints - vary based on payload mode
    configs =
      if :patch in http_methods do
        case payload_mode do
          :small ->
            configs ++ [{"PATCH", "/small/#{request_index}", patch_json_body()}]

          :medium ->
            configs ++ [{"PATCH", "/medium/#{request_index}", medium_json_body()}]
        end
      else
        configs
      end

    # DELETE endpoint (always small - delete doesn't have a body)
    configs =
      if :delete in http_methods do
        configs ++ [{"DELETE", "/small/#{request_index}", nil}]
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

  # Medium JSON body for POST/PUT/PATCH requests (~73KB)
  defp medium_json_body do
    Jason.encode!(%{
      data:
        Enum.map(1..100, fn i ->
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
        h2_field(direct, :h2_connections),
        h2_field(proxy, :h2_connections),
        "-"
      ])
    )

    IO.puts(
      Common.format_row([
        "H2 streams",
        h2_field(direct, :h2_requests),
        h2_field(proxy, :h2_requests),
        "-"
      ])
    )

    IO.puts(
      Common.format_row([
        "Multiplex ratio",
        h2_field(direct, :h2_multiplex_ratio, "x"),
        h2_field(proxy, :h2_multiplex_ratio, "x"),
        "-"
      ])
    )
  end

  defp h2_field(stats, key, suffix \\ "") do
    case Map.get(stats, key) do
      nil -> "N/A"
      val -> "#{val}#{suffix}"
    end
  end

  def display_no_proxy_h2_stats(direct) do
    IO.puts(String.duplicate("-", 80))
    IO.puts("📡 HTTP/2 Multiplexing Statistics:")
    IO.puts(Common.format_row(["H2 connections", h2_field(direct, :h2_connections), "N/A", "N/A"]))
    IO.puts(Common.format_row(["H2 streams", h2_field(direct, :h2_requests), "N/A", "N/A"]))
    IO.puts(Common.format_row(["Multiplex ratio", h2_field(direct, :h2_multiplex_ratio, "x"), "N/A", "N/A"]))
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
    IO.puts("   📌 Payload modes (-P option):")
    IO.puts("   - small: /fast, /json, /health (~100B responses)")
    IO.puts("   - medium: /medium endpoints (~73KB request/response bodies)")
    IO.puts("   - large: /payload/:size_mb (1-100MB file transfers)")
    IO.puts("")
    IO.puts("   📌 HTTP method endpoints:")
    IO.puts("   - GET: endpoints vary by payload mode")
    IO.puts("   - POST: /small or /medium depending on -P option")
    IO.puts("   - PUT/PATCH: /small/:id or /medium/:id depending on -P option")
    IO.puts("   - DELETE: /small/:id (delete operations)")
    IO.puts("   Use --methods to select which methods to test (default: get)")
    IO.puts("")
    IO.puts("   📌 Key HTTP/2 metrics:")
    IO.puts("   - Multiplex ratio = streams / connections (higher = better reuse)")
    IO.puts("   - Request time = individual stream duration")
  end
end

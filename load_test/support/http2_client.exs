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

  # A connection that gets no answer for this long is given up. It is also the
  # longest one iteration may take, whatever arrives.
  @answer_wait_ms 60_000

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
    # A delayed run lasts at least a delay per request
    timeout = (120_000 + requests_per_task * delay_ms) * iterations
    all_results = Enum.flat_map(tasks, &Task.await(&1, timeout))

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

        # One batch for all iterations: a batch per iteration let every
        # connection run empty before its next one started.
        requests =
          for i <- 1..(requests_per_iteration * iterations) do
            request_index = worker_id * requests_per_iteration + i
            {method, path, body} = pick_request(request_index, http_methods, payload_mode)
            {assigned_port, method, path, body, i}
          end

        {results, final_conn} =
          run_multiplexed_on_connection(
            conn,
            requests,
            worker_id,
            assigned_port,
            mode,
            delay_ms,
            scheme,
            System.monotonic_time(:millisecond) +
              (@answer_wait_ms + requests_per_iteration * delay_ms) * iterations
          )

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
  defp run_multiplexed_on_connection(
         conn,
         requests,
         worker_id,
         port,
         mode,
         delay_ms,
         scheme,
         stop_at
       ) do
    conn = ensure_h2_connection(conn, mode, port, scheme)

    if conn == nil do
      {connection_lost_results(requests, port, worker_id, mode), nil}
    else
      send_and_collect_requests(conn, requests, worker_id, port, mode, delay_ms, stop_at)
    end
  end

  defp ensure_h2_connection(conn, mode, port, scheme) do
    if conn != nil and Mint.HTTP.open?(conn) do
      conn
    else
      case connect(mode, port, scheme) do
        {:ok, new_conn} ->
          Tracker.increment_connections()
          new_conn

        {:error, _reason} ->
          nil
      end
    end
  end

  defp connection_lost_results(requests, port, worker_id, mode) do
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
  end

  defp send_and_collect_requests(conn, requests, worker_id, port, mode, 0, stop_at) do
    {conn, pending_requests, send_errors, deferred_requests} =
      Enum.reduce(requests, {conn, [], [], []}, fn req, acc ->
        send_one_request(req, acc, worker_id, port, mode)
      end)

    {conn, results} =
      stream_and_collect(
        conn,
        build_pending_bodies(pending_requests),
        build_pending_responses(pending_requests),
        Enum.reverse(deferred_requests),
        worker_id,
        port,
        mode,
        stop_at
      )

    {results ++ send_errors, conn}
  end

  # With a delay, answers are read while waiting for the next send. Sleeping
  # through it left them in the mailbox until the last request was sent: their
  # slots stayed taken and their response times grew by the whole wait.
  defp send_and_collect_requests(conn, requests, worker_id, port, mode, delay_ms, stop_at) do
    {conn, bodies, responses, errors} =
      requests
      |> Enum.with_index()
      |> Enum.reduce({conn, %{}, %{}, []}, fn {req, idx}, {conn, bodies, responses, errors} ->
        wait_ms = if idx > 0, do: delay_ms, else: 0
        until = System.monotonic_time(:millisecond) + wait_ms
        {conn, bodies, responses} = read_until(conn, bodies, responses, until)
        send_paced_request(req, {conn, bodies, responses, errors}, worker_id, port, mode)
      end)

    {conn, results} =
      stream_and_collect(conn, bodies, responses, [], worker_id, port, mode, stop_at)

    {results ++ errors, conn}
  end

  # Sends one request, first waiting for a free stream when there is none.
  defp send_paced_request(req, acc, worker_id, port, mode) do
    {_req_port, _method, _path, _body, i} = req
    {conn, bodies, responses, errors} = acc
    give_up_at = System.monotonic_time(:millisecond) + 60_000
    {conn, bodies, responses} = await_free_stream(conn, bodies, responses, give_up_at)

    case send_one_request(req, {conn, [], [], []}, worker_id, port, mode) do
      {conn, sent, send_errors, []} ->
        {conn, Map.merge(bodies, build_pending_bodies(sent)),
         Map.merge(responses, build_pending_responses(sent)), send_errors ++ errors}

      {conn, [], [], [{method, path, _headers, _body, ^i}]} ->
        error =
          send_error_result(:no_free_stream_in_60s, method, path, port, worker_id, i, mode)

        {conn, bodies, responses, [error | errors]}
    end
  end

  defp await_free_stream(conn, bodies, responses, give_up_at) do
    now = System.monotonic_time(:millisecond)

    if now >= give_up_at or not Mint.HTTP.open?(conn, :write) or
         Mint.HTTP2.open_request_count(conn) <
           Mint.HTTP2.get_server_setting(conn, :max_concurrent_streams) do
      {conn, bodies, responses}
    else
      {conn, bodies, responses} = read_once(conn, bodies, responses, 10)
      await_free_stream(conn, bodies, responses, give_up_at)
    end
  end

  # Reads answers and streams request bodies until `until`; returns at once
  # when the connection is gone.
  defp read_until(conn, bodies, responses, until) do
    remaining = until - System.monotonic_time(:millisecond)

    if remaining <= 0 or not Mint.HTTP.open?(conn) do
      {conn, bodies, responses}
    else
      {conn, bodies, responses} = read_once(conn, bodies, responses, remaining)
      read_until(conn, bodies, responses, until)
    end
  end

  defp read_once(conn, bodies, responses, wait_ms) do
    {conn, bodies} = try_send_body_chunks(conn, bodies, responses)
    # Each call sends one chunk of a body, so do not wait long with one unsent
    wait_ms = if map_size(bodies) > 0, do: min(wait_ms, 1), else: wait_ms

    {conn, responses} =
      receive do
        msg ->
          case Mint.HTTP.stream(conn, msg) do
            {:ok, conn, received} -> {conn, process_responses(responses, received)}
            {:error, conn, _reason, received} -> {conn, process_responses(responses, received)}
            :unknown -> {conn, responses}
          end
      after
        wait_ms -> {conn, responses}
      end

    {conn, bodies, responses}
  end

  defp send_one_request(
         {req_port, method, path, body, i},
         {conn, pending, errors, deferred},
         worker_id,
         port,
         mode
       ) do
    headers = build_h2_request_headers(req_port, body)
    req_start = System.monotonic_time(:millisecond)

    case start_request(conn, method, path, headers, body) do
      {:ok, conn, ref, pending_body} ->
        Tracker.increment_requests()

        {conn, [{ref, "#{method} #{path}", i, req_start, pending_body} | pending], errors,
         deferred}

      {:error, conn, %Mint.HTTPError{reason: :too_many_concurrent_requests}} ->
        {conn, pending, errors, [{method, path, headers, body, i} | deferred]}

      {:error, conn, reason} ->
        error_result =
          send_error_result(reason, method, path, port, worker_id, i, mode)

        {conn, pending, [error_result | errors], deferred}
    end
  end

  defp build_h2_request_headers(req_port, body) do
    h2c_target_port = Process.get(:h2c_target_port)
    target_port = h2c_target_port || req_port

    base_headers = Common.get_test_headers()

    # At the reverse door the :authority is the site host (Mint's `hostname`);
    # a host header naming the mock would contradict it.
    base_headers =
      if target_port && LoadTest.Setup.reverse_site() == nil,
        do: [{"host", "#{Common.target_host()}:#{target_port}"} | base_headers],
        else: base_headers

    if body, do: [{"content-type", "application/json"} | base_headers], else: base_headers
  end

  defp send_error_result(reason, method, path, port, worker_id, i, mode) do
    %{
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
  end

  # Unified loop that streams pending bodies, sends deferred requests, and collects responses.
  # This handles HTTP/2's bidirectional nature properly.
  # deferred_requests: requests that couldn't be sent due to max_concurrent_streams limit.
  #   They'll be sent as stream slots free up (from completed responses or SETTINGS updates).
  defp stream_and_collect(
         conn,
         pending_bodies,
         pending_responses,
         deferred_requests,
         worker_id,
         port,
         mode,
         stop_at
       ) do
    deadline = next_deadline(stop_at)

    {final_conn, _final_bodies, final_responses, unsent} =
      stream_and_collect_loop(
        conn,
        pending_bodies,
        pending_responses,
        deferred_requests,
        deadline
      )

    results =
      Enum.map(final_responses, fn {_ref, info} ->
        response_to_result(info, port, worker_id, mode)
      end)

    unsent_results =
      Enum.map(unsent, fn {method, path, _headers, _body, i} ->
        send_error_result(:not_sent, method, path, port, worker_id, i, mode)
      end)

    {final_conn, unsent_results ++ results}
  end

  # `{give_up_at, stop_at}`: the first moves on with every answer, the second
  # stays.
  defp next_deadline(stop_at),
    do: {min(System.monotonic_time(:millisecond) + @answer_wait_ms, stop_at), stop_at}

  # Only what the server sends on a stream counts, not a ping or a settings frame.
  defp renew_deadline(deadline, []), do: deadline
  defp renew_deadline({_give_up_at, stop_at}, _responses), do: next_deadline(stop_at)

  defp build_pending_bodies(pending_requests) do
    pending_requests
    |> Enum.filter(fn {_ref, _path, _i, _start, pending} -> pending != nil end)
    |> Map.new(fn {ref, _path, _i, _start, {body, offset}} -> {ref, {body, offset}} end)
  end

  defp build_pending_responses(pending_requests) do
    Map.new(pending_requests, fn {ref, path, i, start, _pending} ->
      {ref,
       %{
         path: path,
         request_id: i,
         start_time: start,
         end_time: nil,
         status: nil,
         done: false,
         bytes_received: 0,
         stream_error: nil
       }}
    end)
  end

  defp response_to_result(%{done: true, stream_error: err} = info, port, worker_id, mode)
       when not is_nil(err) do
    Tracker.increment_errors()
    end_time = info.end_time || System.monotonic_time(:millisecond)

    %{
      status: :error,
      response_time: end_time - info.start_time,
      error: inspect(err),
      error_type: :stream_refused,
      bytes_received: 0,
      port: port,
      path: info.path,
      worker_id: worker_id,
      request_id: info.request_id,
      mode: mode
    }
  end

  defp response_to_result(%{done: true} = info, port, worker_id, mode) do
    end_time = info.end_time || System.monotonic_time(:millisecond)
    Tracker.increment_requests()
    Tracker.add_request_time((end_time - info.start_time) * 1_000_000)
    success_or_error_result(info, end_time, port, worker_id, mode)
  end

  defp response_to_result(info, port, worker_id, mode) do
    end_time = info.end_time || System.monotonic_time(:millisecond)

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

  defp success_or_error_result(info, end_time, port, worker_id, mode) do
    status_code = info.status

    if is_integer(status_code) and status_code >= 200 and status_code < 300 do
      %{
        status: :success,
        ended_at: end_time,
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
  end

  # NOTE: refused streams (RST_STREAM(REFUSED_STREAM)) are deliberately NOT
  # retried here, even though RFC 7540 §8.1.4 permits it. This client is a
  # regression detector: a proxy that refuses streams must show up as errors
  # in the report, not be silently absorbed by retries.
  defp stream_and_collect_loop(conn, pending_bodies, pending_responses, deferred, deadline) do
    {give_up_at, _stop_at} = deadline
    remaining = max(give_up_at - System.monotonic_time(:millisecond), 0)

    if collect_done?(pending_responses, deferred) or remaining <= 0 do
      {conn, pending_bodies, pending_responses, deferred}
    else
      {conn, pending_responses, deadline} =
        drain_all_messages(conn, pending_responses, deadline)

      {conn, pending_bodies, pending_responses, deferred} =
        try_send_deferred(conn, pending_bodies, pending_responses, deferred)

      {conn, pending_bodies} = try_send_body_chunks(conn, pending_bodies, pending_responses)

      bodies_pending? = map_size(pending_bodies) > 0

      responses_pending? =
        deferred != [] or Enum.any?(pending_responses, fn {_ref, info} -> not info.done end)

      if bodies_pending? or responses_pending? do
        wait_for_messages(conn, pending_bodies, pending_responses, deferred, deadline,
          bodies_pending?: bodies_pending?,
          remaining: remaining
        )
      else
        {conn, pending_bodies, pending_responses, deferred}
      end
    end
  end

  defp collect_done?(pending_responses, deferred) do
    deferred == [] and Enum.all?(pending_responses, fn {_ref, info} -> info.done end)
  end

  defp wait_for_messages(conn, pending_bodies, pending_responses, deferred, deadline, opts) do
    bodies_pending? = Keyword.fetch!(opts, :bodies_pending?)
    remaining = Keyword.fetch!(opts, :remaining)

    # Wait longer for WINDOW_UPDATE if we have pending bodies
    wait_time = if bodies_pending?, do: min(remaining, 100), else: min(remaining, 10)

    receive do
      msg ->
        handle_stream_message(
          msg,
          conn,
          pending_bodies,
          pending_responses,
          deferred,
          deadline
        )
    after
      wait_time ->
        if System.get_env("H2_CLIENT_DEBUG") do
          done_count = Enum.count(pending_responses, fn {_r, i} -> i.done end)

          IO.puts(
            "DBG loop: open=#{Mint.HTTP2.open_request_count(conn)} pending=#{map_size(pending_responses)} " <>
              "done=#{done_count} deferred=#{length(deferred)}"
          )
        end

        stream_and_collect_loop(conn, pending_bodies, pending_responses, deferred, deadline)
    end
  end

  defp handle_stream_message(msg, conn, pending_bodies, pending_responses, deferred, deadline) do
    case Mint.HTTP.stream(conn, msg) do
      {:ok, conn, responses} ->
        pending_responses = process_responses(pending_responses, responses)
        deadline = renew_deadline(deadline, responses)
        stream_and_collect_loop(conn, pending_bodies, pending_responses, deferred, deadline)

      {:error, conn, _reason, _responses} ->
        {conn, pending_bodies, pending_responses, deferred}

      :unknown ->
        stream_and_collect_loop(conn, pending_bodies, pending_responses, deferred, deadline)
    end
  end

  # Try to send as many deferred requests as possible (until hitting max_concurrent_streams again)
  defp try_send_deferred(conn, pending_bodies, pending_responses, []),
    do: {conn, pending_bodies, pending_responses, []}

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
        # Record the error as this request's result and try the next
        IO.puts("⚠️  Deferred request ##{i} failed: #{inspect(reason)}")
        now = System.monotonic_time(:millisecond)

        failed = %{
          path: "#{method} #{path}",
          request_id: i,
          start_time: now,
          end_time: now,
          status: nil,
          done: true,
          bytes_received: 0,
          stream_error: reason
        }

        pending_responses = Map.put(pending_responses, make_ref(), failed)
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
    Enum.reduce(pending_bodies, {conn, %{}}, fn {ref, body_state}, {conn, acc} ->
      if request_active?(pending_responses, ref) do
        send_body_for_active_request(conn, ref, body_state, acc)
      else
        # Request already completed, drop this body
        {conn, acc}
      end
    end)
  end

  defp request_active?(pending_responses, ref) do
    case Map.get(pending_responses, ref) do
      %{done: true} -> false
      nil -> false
      _ -> true
    end
  end

  defp send_body_for_active_request(conn, ref, {body, offset}, acc) do
    if offset >= byte_size(body) do
      send_body_eof(conn, ref, acc)
    else
      send_body_next_chunk(conn, ref, body, offset, acc)
    end
  end

  defp send_body_eof(conn, ref, acc) do
    case Mint.HTTP2.stream_request_body(conn, ref, :eof) do
      {:ok, conn} -> {conn, acc}
      {:error, conn, _} -> {conn, acc}
    end
  end

  defp send_body_next_chunk(conn, ref, body, offset, acc) do
    case try_send_one_chunk(conn, ref, body, offset) do
      {:ok, conn, new_offset} ->
        if new_offset >= byte_size(body) do
          send_body_eof(conn, ref, acc)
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

  # Drain all pending socket messages to process WINDOW_UPDATE and responses
  defp drain_all_messages(conn, pending_responses, deadline) do
    receive do
      msg ->
        case Mint.HTTP.stream(conn, msg) do
          {:ok, conn, responses} ->
            pending_responses = process_responses(pending_responses, responses)
            drain_all_messages(conn, pending_responses, renew_deadline(deadline, responses))

          {:error, conn, _reason, _responses} ->
            {conn, pending_responses, deadline}

          :unknown ->
            drain_all_messages(conn, pending_responses, deadline)
        end
    after
      0 -> {conn, pending_responses, deadline}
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
          # wait until the deadline. This includes REFUSED_STREAM from budget
          # exhaustion and other stream-level errors.
          update_pending_map(acc, ref, fn info ->
            %{
              info
              | done: true,
                stream_error: reason,
                end_time: System.monotonic_time(:millisecond)
            }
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
    # Wraps in implicit try/rescue as the request may have been closed by the server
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

  defp connect(mode, port, scheme)

  defp connect(:direct, port, scheme) do
    bind_opts = LoadTest.Setup.bind_opts()

    transport_opts =
      if scheme == :https do
        bind_opts ++ [verify: :verify_none]
      else
        bind_opts
      end

    if scheme == :http do
      # Force h2c (HTTP/2 cleartext over plain TCP) with prior knowledge.
      # Mint.HTTP.connect/4 would default to HTTP/1.1 for plain HTTP, which
      # would mismatch h2c mock servers. Mint.HTTP2.connect bypasses ALPN
      # and speaks the HTTP/2 preface directly.
      case Mint.HTTP2.connect(:http, "localhost", port,
             mode: :active,
             transport_opts: transport_opts,
             timeout: 5_000
           ) do
        {:ok, conn} -> process_initial_settings(conn)
        error -> error
      end
    else
      case Mint.HTTP.connect(scheme, "localhost", port,
             mode: :active,
             transport_opts: transport_opts,
             timeout: 5_000
           ) do
        {:ok, conn} ->
          # HTTPS: HTTP/2 via ALPN.
          process_initial_settings(conn)

        error ->
          error
      end
    end
  end

  defp connect(:proxy, port, scheme) do
    cond do
      LoadTest.Setup.reverse_site() != nil ->
        connect_reverse(LoadTest.Setup.reverse_site())

      scheme == :https and LoadTest.Setup.proxy_ingress() != :none ->
        connect_proxy_secure_tunnel(port)

      scheme == :https ->
        connect_proxy_connect_tunnel(port)

      true ->
        connect_proxy_h2c(port)
    end
  end

  # The reverse door (047): HTTP/2 over TLS to the reverse listener, ALPN h2,
  # SNI and :authority the site host. The site decides the upstream.
  defp connect_reverse(site) do
    case Mint.HTTP.connect(:https, {127, 0, 0, 1}, site.tls_port,
           mode: :active,
           hostname: site.host,
           protocols: [:http2],
           transport_opts:
             LoadTest.Setup.bind_opts() ++
               [verify: :verify_none, server_name_indication: String.to_charlist(site.host)],
           timeout: 5_000
         ) do
      {:ok, %Mint.HTTP2{} = conn} ->
        process_initial_settings(conn)

      {:ok, conn} ->
        Mint.HTTP.close(conn)
        {:error, :not_http2}

      error ->
        error
    end
  end

  # TLS/mTLS ingress: the tunnel rides inside the proxy leg's TLS, which
  # Mint cannot dial. SecureTunnelClient drives the nested handshake and
  # asserts that ALPN really selected h2 before Mint adopts the socket.
  defp connect_proxy_secure_tunnel(port) do
    case LoadTest.SecureTunnelClient.connect(Common.target_host(), port,
           protocols: [:http2],
           mode: :active
         ) do
      {:ok, conn} -> process_initial_settings(conn)
      error -> error
    end
  end

  # For HTTPS targets: use HTTP CONNECT to proxy, then TLS/HTTP/2 inside tunnel
  # The proxy listens on plaintext HTTP/1.1 port 8888.
  # ip mode: bind to the load test IP so the proxy sees requests from this
  # source. basic mode: no bind; auth rides the CONNECT (proxy_headers).
  defp connect_proxy_connect_tunnel(port) do
    proxy =
      {:http, @proxy_host, @proxy_port,
       [
         transport_opts: LoadTest.Setup.bind_opts()
       ]}

    case Mint.HTTP.connect(:https, Common.target_host(), port,
           mode: :active,
           proxy: proxy,
           proxy_headers: LoadTest.Setup.proxy_auth_headers(),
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

  # For HTTP targets: use h2c (HTTP/2 cleartext) to proxy.
  # NOTE: h2c prior-knowledge has NO credential path — source-IP auth only.
  # Basic-auth identity mode never reaches this branch (the harness skips
  # h2c-to-proxy protocols at startup in load_test.exs).
  defp connect_proxy_h2c(port) do
    case Mint.HTTP2.connect(:http, @proxy_host, @proxy_port,
           mode: :active,
           transport_opts: LoadTest.Setup.bind_opts(),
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

  # Process any pending messages after connection to receive SETTINGS frame
  # This ensures we know the server's max_concurrent_streams before sending requests
  # Wait (bounded) until the SERVER's SETTINGS has actually been processed —
  # detected by the observed server settings changing from Mint's pre-SETTINGS
  # default assumptions. The whole point of this wait is to know the server's
  # real stream limit before bursting requests; the previous fixed 100ms
  # timeout silently gave up under load (a 200-connection TLS storm pushes
  # the server's SETTINGS past 100ms), so workers blasted requests at Mint's
  # default limit (100/conn) against a server that had advertised 16 —
  # 20k instant streams → tenant-cap REFUSED_STREAM storm at scenario start.
  #
  # Detection watches BOTH max_concurrent_streams AND initial_window_size:
  # MCS alone is blind when the server advertises exactly Mint's assumed
  # default (100), stalling every connection for the full deadline. The proxy
  # always sends SETTINGS_INITIAL_WINDOW_SIZE (4 MiB, nothing like Mint's
  # 65535 default), so the pair makes detection deterministic.
  @initial_settings_wait_ms 3_000

  defp process_initial_settings(conn) do
    deadline = System.monotonic_time(:millisecond) + @initial_settings_wait_ms
    await_server_settings(conn, server_settings_snapshot(conn), deadline)
  end

  defp server_settings_snapshot(conn) do
    {
      Mint.HTTP2.get_server_setting(conn, :max_concurrent_streams),
      Mint.HTTP2.get_server_setting(conn, :initial_window_size)
    }
  end

  defp await_server_settings(conn, pre_settings, deadline) do
    cond do
      server_settings_snapshot(conn) != pre_settings ->
        {:ok, conn}

      System.monotonic_time(:millisecond) >= deadline ->
        {:ok, conn}

      true ->
        receive do
          message ->
            case Mint.HTTP.stream(conn, message) do
              {:ok, conn, _responses} ->
                await_server_settings(conn, pre_settings, deadline)

              {:error, conn, reason, _responses} ->
                IO.puts(
                  "⚠️  connection error while waiting for server SETTINGS " <>
                    "(proceeding with defaults): #{inspect(reason)}"
                )

                {:ok, conn}

              :unknown ->
                await_server_settings(conn, pre_settings, deadline)
            end
        after
          50 -> await_server_settings(conn, pre_settings, deadline)
        end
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
    configs =
      Enum.flat_map([:get, :post, :put, :patch, :delete], fn method ->
        if method in http_methods,
          do: configs_for_method(method, request_index, payload_mode),
          else: []
      end)

    if configs == [], do: [{"GET", "/fast", nil}], else: configs
  end

  defp configs_for_method(:get, _idx, :small) do
    [
      {"GET", "/fast", nil},
      {"GET", "/json", nil},
      {"GET", "/list", nil}
    ]
  end

  defp configs_for_method(:get, _idx, :medium) do
    [
      {"GET", "/medium", nil},
      {"GET", "/medium", nil},
      {"GET", "/json", nil}
    ]
  end

  defp configs_for_method(:post, _idx, :small) do
    [
      {"POST", "/small", small_json_body()},
      {"POST", "/small", small_json_body()}
    ]
  end

  defp configs_for_method(:post, _idx, :medium) do
    [
      {"POST", "/medium", medium_json_body()},
      {"POST", "/medium", medium_json_body()}
    ]
  end

  defp configs_for_method(:put, idx, :small) do
    [{"PUT", "/small/#{idx}", update_json_body(idx)}]
  end

  defp configs_for_method(:put, idx, :medium) do
    [{"PUT", "/medium/#{idx}", medium_json_body()}]
  end

  defp configs_for_method(:patch, idx, :small) do
    [{"PATCH", "/small/#{idx}", patch_json_body()}]
  end

  defp configs_for_method(:patch, idx, :medium) do
    [{"PATCH", "/medium/#{idx}", medium_json_body()}]
  end

  defp configs_for_method(:delete, idx, _payload_mode) do
    [{"DELETE", "/small/#{idx}", nil}]
  end

  # Every body is a JSON array (spec 047): the pipeline profiles' body
  # steps stream over a root array.

  # Small JSON body for POST requests (two records, ~150 bytes)
  defp small_json_body do
    now = System.system_time(:millisecond)

    Jason.encode!([
      %{id: 1, name: "Test User", email: "test@example.com", timestamp: now},
      %{id: 2, name: "Other User", email: "other@example.com", timestamp: now}
    ])
  end

  # Medium JSON body for POST/PUT/PATCH requests (~73KB)
  defp medium_json_body do
    Jason.encode!(Enum.map(1..100, &%{id: &1, content: String.duplicate("x", 700)}))
  end

  # Update body for PUT requests
  defp update_json_body(id) do
    Jason.encode!([
      %{
        id: id,
        name: "Updated User #{id}",
        email: "updated#{id}@example.com",
        updated_at: System.system_time(:millisecond)
      }
    ])
  end

  # Partial update body for PATCH requests
  defp patch_json_body do
    Jason.encode!([%{id: 1, status: "active", modified: true}])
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

    IO.puts(
      Common.format_row(["H2 connections", h2_field(direct, :h2_connections), "N/A", "N/A"])
    )

    IO.puts(Common.format_row(["H2 streams", h2_field(direct, :h2_requests), "N/A", "N/A"]))

    IO.puts(
      Common.format_row([
        "Multiplex ratio",
        h2_field(direct, :h2_multiplex_ratio, "x"),
        "N/A",
        "N/A"
      ])
    )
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
    IO.puts("   - small: /fast, /json, /list (JSON arrays, ~100B-700B)")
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

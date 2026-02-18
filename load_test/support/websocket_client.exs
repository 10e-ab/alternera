# WebSocket client for load testing
# Uses raw TCP with manual WebSocket frame encoding
# This file is loaded via Code.require_file from the main load_test.exs

defmodule LoadTest.WebSocketClient do
  @moduledoc """
  WebSocket client for load testing with support for both direct and proxy modes.
  Uses raw TCP connections with manual WebSocket frame encoding.
  """

  alias LoadTest.Common
  alias LoadTest.ConnectionTracker.WebSocket, as: Tracker

  # Environment variable support for remote testing
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  @default_timeout 10_000

  def run_scenario(
        concurrency,
        messages_per_conn,
        num_ports,
        iterations,
        mode,
        ports,
        delay_ms \\ 0
      ) do
    # Reset telemetry counters before this scenario
    Tracker.reset()

    start_time = System.monotonic_time(:millisecond)

    # Calculate available ports for this scenario
    active_ports = Enum.take(ports, num_ports)

    # Calculate messages per worker per iteration
    messages_per_task = div(messages_per_conn, concurrency)
    actual_total = concurrency * messages_per_task * iterations

    IO.puts("      Running #{iterations} iteration(s) of #{messages_per_task} messages/worker...")
    IO.puts("      Connection reuse: each worker maintains connection across all iterations")

    # Create long-lived worker tasks that handle ALL iterations
    # This allows connection reuse across iterations (sockets are process-owned)
    tasks =
      for i <- 1..concurrency do
        # Assign worker to a specific port (round-robin)
        assigned_port = Enum.at(active_ports, rem(i - 1, length(active_ports)))

        Task.async(fn ->
          # Each worker establishes connection ONCE and reuses across all iterations
          run_worker_with_connection_reuse(
            messages_per_task,
            iterations,
            i,
            assigned_port,
            mode,
            delay_ms
          )
        end)
      end

    # Wait for all workers to complete all iterations
    all_results = Enum.flat_map(tasks, &Task.await(&1, 120_000 * iterations))

    end_time = System.monotonic_time(:millisecond)
    duration = end_time - start_time

    # Get WebSocket connection statistics
    ws_stats = Tracker.get_stats()

    IO.puts(
      "      Completed #{length(all_results)} message round-trips in #{iterations} iteration(s)"
    )

    Common.analyze_results([all_results], duration, actual_total, ws_stats)
  end

  # Worker that maintains WebSocket connection across all iterations
  defp run_worker_with_connection_reuse(
         messages_per_iteration,
         iterations,
         worker_id,
         port,
         mode,
         delay_ms
       ) do
    conn_start = System.monotonic_time(:millisecond)

    case connect(port, mode) do
      {:ok, conn} ->
        conn_end = System.monotonic_time(:millisecond)
        conn_time = conn_end - conn_start
        Tracker.add_connect_time(conn_time * 1_000_000)
        Tracker.increment_connections()

        # Run all iterations on this single connection
        {results, final_conn} =
          Enum.reduce(1..iterations, {[], conn}, fn iteration, {acc_results, conn} ->
            # Log progress for long-running workers
            if iterations > 1 and worker_id == 1 and rem(iteration, 5) == 0 do
              IO.puts("        Worker 1: iteration #{iteration}/#{iterations}...")
            end

            # Send and receive messages for this iteration
            {iter_results, conn} =
              send_receive_messages(conn, messages_per_iteration, worker_id, port, mode, delay_ms)

            {acc_results ++ iter_results, conn}
          end)

        # Close connection only after ALL iterations complete
        close_connection(final_conn)

        results

      {:error, reason} ->
        Tracker.increment_failed()

        # Return error results for all messages across all iterations
        total_messages = messages_per_iteration * iterations

        for i <- 1..total_messages do
          %{
            status: :error,
            response_time: 0,
            error: inspect(reason),
            error_type: :connect_failed,
            endpoint: "ws://localhost:#{port}",
            worker_id: worker_id,
            request_id: i,
            mode: mode
          }
        end
    end
  end

  defp send_receive_messages(conn, count, worker_id, port, mode, delay_ms) do
    Enum.reduce(1..count, {[], conn}, fn i, {results, conn} ->
      # Apply pacing delay between messages (except the first)
      if delay_ms > 0 and i > 1, do: Process.sleep(delay_ms)

      message = "ping-#{worker_id}-#{i}"
      start_time = System.monotonic_time(:millisecond)

      case send_and_receive(conn, message) do
        {:ok, conn, _response} ->
          end_time = System.monotonic_time(:millisecond)
          rtt = end_time - start_time
          Tracker.add_rtt(rtt * 1_000_000)
          Tracker.increment_messages()

          result = %{
            status: :success,
            response_time: rtt,
            status_code: 200,
            endpoint: "ws://localhost:#{port}",
            worker_id: worker_id,
            request_id: i
          }

          {[result | results], conn}

        {:error, conn, reason} ->
          end_time = System.monotonic_time(:millisecond)

          result = %{
            status: :error,
            response_time: end_time - start_time,
            error: inspect(reason),
            error_type: :message_failed,
            endpoint: "ws://localhost:#{port}",
            worker_id: worker_id,
            request_id: i,
            mode: mode
          }

          {[result | results], conn}
      end
    end)
    |> then(fn {results, conn} -> {Enum.reverse(results), conn} end)
  end

  # Connect directly to WebSocket server
  defp connect(port, :direct) do
    local_ip = LoadTest.Setup.load_test_ip_tuple()
    tcp_opts = [:binary, active: false, ip: local_ip]

    with {:ok, socket} <- :gen_tcp.connect(~c"localhost", port, tcp_opts, @default_timeout),
         {:ok, conn} <- upgrade_to_websocket(socket, "localhost", port, "/") do
      {:ok, conn}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  # Connect through proxy using CONNECT tunnel
  defp connect(port, :proxy) do
    local_ip = LoadTest.Setup.load_test_ip_tuple()
    tcp_opts = [:binary, active: false, ip: local_ip]

    with {:ok, socket} <-
           :gen_tcp.connect(~c"#{@proxy_host}", @proxy_port, tcp_opts, @default_timeout),
         :ok <- send_connect_request(socket, "localhost", port),
         {:ok, _response} <- receive_connect_response(socket),
         {:ok, conn} <- upgrade_to_websocket(socket, "localhost", port, "/") do
      {:ok, conn}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  # Send HTTP CONNECT request to proxy
  defp send_connect_request(socket, host, port) do
    request = "CONNECT #{host}:#{port} HTTP/1.1\r\nHost: #{host}:#{port}\r\n\r\n"
    :gen_tcp.send(socket, request)
  end

  # Receive and parse CONNECT response
  defp receive_connect_response(socket) do
    case :gen_tcp.recv(socket, 0, @default_timeout) do
      {:ok, data} ->
        response = IO.iodata_to_binary(data)

        if String.starts_with?(response, "HTTP/1.1 200") do
          {:ok, response}
        else
          {:error, {:connect_rejected, response}}
        end

      {:error, reason} ->
        {:error, {:recv_error, reason}}
    end
  end

  # Upgrade the connection to WebSocket
  defp upgrade_to_websocket(socket, host, port, path) do
    # Generate WebSocket key
    key = :crypto.strong_rand_bytes(16) |> Base.encode64()

    # Phase 2: Build test headers
    test_headers =
      Common.get_test_headers()
      |> Enum.map(fn {key, value} -> "#{key}: #{value}\r\n" end)
      |> Enum.join()

    # Send WebSocket upgrade request with test headers
    request = """
    GET #{path} HTTP/1.1\r
    Host: #{host}:#{port}\r
    #{test_headers}Upgrade: websocket\r
    Connection: Upgrade\r
    Sec-WebSocket-Key: #{key}\r
    Sec-WebSocket-Version: 13\r
    \r
    """

    with :ok <- :gen_tcp.send(socket, request),
         {:ok, response} <- :gen_tcp.recv(socket, 0, @default_timeout) do
      response_str = IO.iodata_to_binary(response)

      if String.contains?(response_str, "101") do
        # Parse accept key from response
        accept_key = extract_accept_key(response_str)
        expected_accept = compute_accept_key(key)

        if accept_key == expected_accept do
          {:ok, %{socket: socket, host: host, port: port, path: path, buffer: <<>>}}
        else
          {:error, {:invalid_accept_key, accept_key, expected_accept}}
        end
      else
        {:error, {:upgrade_failed, response_str}}
      end
    end
  end

  defp extract_accept_key(response) do
    case Regex.run(~r/Sec-WebSocket-Accept:\s*([^\r\n]+)/i, response) do
      [_, key] -> String.trim(key)
      _ -> nil
    end
  end

  defp compute_accept_key(key) do
    guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    :crypto.hash(:sha, key <> guid) |> Base.encode64()
  end

  # Send a text message and wait for echo response
  defp send_and_receive(conn, message) do
    frame = encode_text_frame(message)

    case :gen_tcp.send(conn.socket, frame) do
      :ok ->
        case receive_frame(conn) do
          {:ok, conn, {:text, _data}} ->
            {:ok, conn, :ok}

          {:ok, conn, {:binary, _data}} ->
            {:ok, conn, :ok}

          {:ok, conn, frame} ->
            {:error, conn, {:unexpected_frame, frame}}

          {:error, reason} ->
            {:error, conn, reason}
        end

      {:error, reason} ->
        {:error, conn, reason}
    end
  end

  # Receive a single WebSocket frame
  defp receive_frame(conn, timeout \\ 5000) do
    buffer = Map.get(conn, :buffer, <<>>)

    case :gen_tcp.recv(conn.socket, 0, timeout) do
      {:ok, data} ->
        combined = buffer <> data

        case decode_frame(combined) do
          {:ok, frame, remaining} ->
            {:ok, %{conn | buffer: remaining}, frame}

          :incomplete ->
            # Need more data
            receive_frame(%{conn | buffer: combined}, timeout)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Close the WebSocket connection
  defp close_connection(conn) do
    # Send close frame
    close_frame = encode_close_frame()
    :gen_tcp.send(conn.socket, close_frame)
    :gen_tcp.close(conn.socket)
    :ok
  end

  # WebSocket frame encoding (client must mask frames)
  defp encode_text_frame(text) do
    data = :erlang.iolist_to_binary(text)
    encode_frame(0x81, data)
  end

  defp encode_close_frame do
    encode_frame(0x88, <<>>)
  end

  defp encode_frame(opcode, data) do
    len = byte_size(data)
    mask_key = :crypto.strong_rand_bytes(4)
    masked_data = mask_data(data, mask_key)

    length_bytes =
      cond do
        len < 126 ->
          <<len::7>>

        len < 65536 ->
          <<126::7, len::16>>

        true ->
          <<127::7, len::64>>
      end

    <<opcode, 1::1, length_bytes::bits, mask_key::binary-size(4), masked_data::binary>>
  end

  defp mask_data(data, <<m1, m2, m3, m4>>) do
    mask_data(data, [m1, m2, m3, m4], 0, [])
  end

  defp mask_data(<<>>, _mask, _i, acc), do: :erlang.iolist_to_binary(Enum.reverse(acc))

  defp mask_data(<<byte, rest::binary>>, mask, i, acc) do
    mask_byte = Enum.at(mask, rem(i, 4))
    masked = Bitwise.bxor(byte, mask_byte)
    mask_data(rest, mask, i + 1, [masked | acc])
  end

  # WebSocket frame decoding (server frames are not masked)
  # Small payload (< 126 bytes)
  defp decode_frame(<<_fin::1, _rsv::3, opcode::4, 0::1, len::7, rest::binary>>)
       when len < 126 and byte_size(rest) >= len do
    <<payload::binary-size(len), remaining::binary>> = rest
    {:ok, decode_opcode(opcode, payload), remaining}
  end

  # Medium payload (126-65535 bytes)
  defp decode_frame(<<_fin::1, _rsv::3, opcode::4, 0::1, 126::7, len::16, rest::binary>>)
       when byte_size(rest) >= len do
    <<payload::binary-size(len), remaining::binary>> = rest
    {:ok, decode_opcode(opcode, payload), remaining}
  end

  # Large payload (> 65535 bytes)
  defp decode_frame(<<_fin::1, _rsv::3, opcode::4, 0::1, 127::7, len::64, rest::binary>>)
       when byte_size(rest) >= len do
    <<payload::binary-size(len), remaining::binary>> = rest
    {:ok, decode_opcode(opcode, payload), remaining}
  end

  # Incomplete frame
  defp decode_frame(_data) do
    :incomplete
  end

  defp decode_opcode(0x1, data), do: {:text, data}
  defp decode_opcode(0x2, data), do: {:binary, data}
  defp decode_opcode(0x8, data), do: {:close, data}
  defp decode_opcode(0x9, data), do: {:ping, data}
  defp decode_opcode(0xA, data), do: {:pong, data}
  defp decode_opcode(op, data), do: {:unknown, op, data}

  # =============================================================================
  # Display functions for WebSocket specific metrics
  # =============================================================================

  def display_websocket_stats(direct, proxy) do
    IO.puts(String.duplicate("-", 80))
    IO.puts("🔌 WebSocket Statistics (Client-side):")
    IO.puts(String.duplicate("-", 80))

    IO.puts(
      Common.format_row([
        "Connections",
        "#{direct.ws_connections}",
        "#{proxy.ws_connections}",
        "-"
      ])
    )

    IO.puts(
      Common.format_row([
        "Failed conns",
        "#{direct.ws_failed}",
        "#{proxy.ws_failed}",
        "-"
      ])
    )

    IO.puts(
      Common.format_row([
        "Messages sent",
        "#{direct.ws_messages}",
        "#{proxy.ws_messages}",
        "-"
      ])
    )

    IO.puts(
      Common.format_row([
        "Connect avg",
        "#{direct.ws_connect_avg}ms",
        "#{proxy.ws_connect_avg}ms",
        Common.format_overhead(direct.ws_connect_avg, proxy.ws_connect_avg)
      ])
    )

    IO.puts(
      Common.format_row([
        "Connect p95",
        "#{direct.ws_connect_p95}ms",
        "#{proxy.ws_connect_p95}ms",
        Common.format_overhead(direct.ws_connect_p95, proxy.ws_connect_p95)
      ])
    )

    IO.puts(
      Common.format_row([
        "RTT avg",
        "#{direct.ws_rtt_avg}ms",
        "#{proxy.ws_rtt_avg}ms",
        Common.format_overhead(direct.ws_rtt_avg, proxy.ws_rtt_avg)
      ])
    )

    IO.puts(
      Common.format_row([
        "RTT p95",
        "#{direct.ws_rtt_p95}ms",
        "#{proxy.ws_rtt_p95}ms",
        Common.format_overhead(direct.ws_rtt_p95, proxy.ws_rtt_p95)
      ])
    )

    # Display proxy telemetry metrics if available (only shows proxy-side view)
    display_proxy_telemetry_stats(proxy)
  end

  def display_proxy_telemetry_stats(proxy_stats) do
    # Only display if proxy telemetry captured any data
    if proxy_stats[:proxy_upgrades] && proxy_stats.proxy_upgrades > 0 do
      IO.puts("")
      IO.puts("📡 Proxy Telemetry (server-side view):")
      IO.puts(String.duplicate("-", 80))

      IO.puts(
        Common.format_row([
          "Proxy upgrades",
          "-",
          "#{proxy_stats.proxy_upgrades}",
          "-"
        ])
      )

      if proxy_stats.proxy_upgrade_avg > 0 do
        IO.puts(
          Common.format_row([
            "Upgrade avg",
            "-",
            "#{proxy_stats.proxy_upgrade_avg}ms",
            "-"
          ])
        )

        IO.puts(
          Common.format_row([
            "Upgrade p95",
            "-",
            "#{proxy_stats.proxy_upgrade_p95}ms",
            "-"
          ])
        )
      end

      if proxy_stats.proxy_upgrade_failed > 0 do
        IO.puts(
          Common.format_row([
            "Upgrade failed",
            "-",
            "#{proxy_stats.proxy_upgrade_failed}",
            "-"
          ])
        )
      end

      total_msgs = proxy_stats.proxy_messages_in + proxy_stats.proxy_messages_out

      if total_msgs > 0 do
        IO.puts(
          Common.format_row([
            "Messages (in/out)",
            "-",
            "#{proxy_stats.proxy_messages_in}/#{proxy_stats.proxy_messages_out}",
            "-"
          ])
        )

        IO.puts(
          Common.format_row([
            "Bytes (in/out)",
            "-",
            "#{Common.format_bytes(proxy_stats.proxy_bytes_in)}/#{Common.format_bytes(proxy_stats.proxy_bytes_out)}",
            "-"
          ])
        )
      end

      if proxy_stats.proxy_closed > 0 do
        IO.puts(
          Common.format_row([
            "Connections closed",
            "-",
            "#{proxy_stats.proxy_closed}",
            "-"
          ])
        )
      end

      if proxy_stats.proxy_rejected > 0 do
        IO.puts(
          Common.format_row([
            "Rejected",
            "-",
            "#{proxy_stats.proxy_rejected}",
            "⚠️"
          ])
        )
      end

      # Display proxy overhead (forward latency per message)
      display_proxy_overhead_stats(proxy_stats)
    end
  end

  defp display_proxy_overhead_stats(proxy_stats) do
    # Check if we have overhead data (values > 0)
    has_overhead =
      (proxy_stats[:proxy_overhead_combined_avg] || 0) > 0

    if has_overhead do
      IO.puts("")
      IO.puts("⚡ Proxy Overhead (forward latency per message):")
      IO.puts(String.duplicate("-", 80))

      # Format microseconds as readable string
      format_us = fn us ->
        cond do
          us >= 1000 -> "#{Float.round(us / 1000, 2)}ms"
          us > 0 -> "#{Float.round(us / 1, 1)}µs"
          true -> "0µs"
        end
      end

      if (proxy_stats[:proxy_overhead_c2s_avg] || 0) > 0 do
        IO.puts(
          Common.format_row([
            "Client→Server avg",
            "-",
            format_us.(proxy_stats.proxy_overhead_c2s_avg),
            "-"
          ])
        )

        IO.puts(
          Common.format_row([
            "Client→Server p95",
            "-",
            format_us.(proxy_stats.proxy_overhead_c2s_p95),
            "-"
          ])
        )
      end

      if (proxy_stats[:proxy_overhead_s2c_avg] || 0) > 0 do
        IO.puts(
          Common.format_row([
            "Server→Client avg",
            "-",
            format_us.(proxy_stats.proxy_overhead_s2c_avg),
            "-"
          ])
        )

        IO.puts(
          Common.format_row([
            "Server→Client p95",
            "-",
            format_us.(proxy_stats.proxy_overhead_s2c_p95),
            "-"
          ])
        )
      end

      IO.puts(
        Common.format_row([
          "Combined avg",
          "-",
          format_us.(proxy_stats.proxy_overhead_combined_avg),
          "-"
        ])
      )

      IO.puts(
        Common.format_row([
          "Combined p95",
          "-",
          format_us.(proxy_stats.proxy_overhead_combined_p95),
          "-"
        ])
      )
    end
  end

  def display_no_proxy_websocket_stats(direct) do
    IO.puts(String.duplicate("-", 80))
    IO.puts("🔌 WebSocket Statistics:")
    IO.puts(Common.format_row(["Connections", "#{direct.ws_connections}", "N/A", "N/A"]))
    IO.puts(Common.format_row(["Messages sent", "#{direct.ws_messages}", "N/A", "N/A"]))
    IO.puts(Common.format_row(["Connect avg", "#{direct.ws_connect_avg}ms", "N/A", "N/A"]))
    IO.puts(Common.format_row(["RTT avg", "#{direct.ws_rtt_avg}ms", "N/A", "N/A"]))
  end

  def display_summary(base_port, num_ports) do
    IO.puts("\n💡 WEBSOCKET PROTOCOL FLOW:")
    IO.puts("   Direct: Client ──TCP──> WebSocket Server (localhost)")
    IO.puts("   Proxy:  Client ──TCP──> Proxy ──CONNECT tunnel──> WebSocket Server")
    IO.puts("")
    IO.puts("   ✅ Uses raw TCP with manual WebSocket frame encoding")
    IO.puts("   ✅ CONNECT tunnel for proxy mode (HTTP/1.1 CONNECT)")
    IO.puts("   ✅ Mock servers run on ports #{base_port}-#{base_port + num_ports - 1}")
    IO.puts("")
    IO.puts("   📌 Key WebSocket metrics:")
    IO.puts("   - Connect time = TCP connect + (CONNECT tunnel) + WebSocket upgrade")
    IO.puts("   - RTT = message send + echo receive (round-trip time)")
    IO.puts("   - Messages/sec = throughput over connection lifetime")
  end
end

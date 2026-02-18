# Large file client for load testing (throughput testing - MB/s)
# Uses Mint library directly for connection control and byte tracking
# This file is loaded via Code.require_file from the main load_test.exs

defmodule LoadTest.LargeFileClient do
  @moduledoc """
  HTTP client optimized for large file download testing.
  Tracks bytes transferred and calculates MB/s throughput.
  Works with HTTP, HTTPS, and HTTP/2 protocols.

  Includes payload integrity verification using SHA256 streaming hash
  to detect data corruption without storing the entire payload in memory.
  """

  # The mock server generates this repeating 16-byte pattern
  @payload_pattern <<0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15>>

  alias LoadTest.Common
  alias LoadTest.ConnectionTracker.Http1, as: Http1Tracker
  alias LoadTest.ConnectionTracker.Http2, as: Http2Tracker

  # Environment variable support for remote testing
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))

  @doc """
  Run a large file download scenario.
  Returns results with bytes_transferred and mb_per_sec metrics.

  Options:
  - verify_integrity: boolean (default: true) - compute SHA256 hash to verify payload integrity
  """
  def run_scenario(
        protocol,
        file_size_mb,
        concurrency,
        num_requests,
        num_ports,
        iterations,
        mode,
        ports,
        delay_ms \\ 0,
        opts \\ []
      ) do
    verify_integrity = Keyword.get(opts, :verify_integrity, true)
    # Reset telemetry counters before this scenario
    reset_tracker(protocol)

    start_time = System.monotonic_time(:millisecond)

    # Calculate available ports for this scenario
    active_ports = Enum.take(ports, num_ports)

    # Calculate requests per worker per iteration
    requests_per_task = max(1, div(num_requests, concurrency))
    actual_total = concurrency * requests_per_task * iterations
    expected_bytes = file_size_mb * 1024 * 1024 * actual_total

    IO.puts(
      "      Downloading #{file_size_mb}MB files, #{actual_total} total requests (#{concurrency} concurrent)..."
    )

    # Run iterations
    all_results =
      Enum.flat_map(1..iterations, fn iteration ->
        if iterations > 1 and rem(iteration, 2) == 0 do
          IO.puts("        Iteration #{iteration}/#{iterations}...")
        end

        # Create tasks for concurrent downloads
        tasks =
          for i <- 1..concurrency do
            # Assign worker to a specific port (round-robin)
            assigned_port = Enum.at(active_ports, rem(i - 1, length(active_ports)))

            Task.async(fn ->
              run_downloads(
                protocol,
                file_size_mb,
                requests_per_task,
                i,
                assigned_port,
                mode,
                delay_ms,
                verify_integrity
              )
            end)
          end

        # Wait for all tasks - use longer timeout for large files
        timeout = max(300_000, file_size_mb * 10_000 * requests_per_task)
        Enum.flat_map(tasks, &Task.await(&1, timeout))
      end)

    end_time = System.monotonic_time(:millisecond)
    duration = end_time - start_time

    # Calculate bytes transferred and throughput
    total_bytes =
      all_results
      |> Enum.filter(&(&1.status == :success))
      |> Enum.map(&Map.get(&1, :bytes_received, 0))
      |> Enum.sum()

    success_count = Enum.count(all_results, &(&1.status == :success))
    error_count = Enum.count(all_results, &(&1.status == :error))

    # Integrity verification stats
    verified_results = Enum.filter(all_results, & &1[:integrity_verified])
    integrity_valid_count = Enum.count(verified_results, & &1[:hash_valid])
    integrity_invalid_count = Enum.count(verified_results, &(&1[:hash_valid] == false))

    # Calculate MB/s throughput
    duration_sec = max(duration / 1000, 0.001)
    mb_per_sec = total_bytes / 1_048_576 / duration_sec

    # Calculate time to first byte stats
    ttfb_times =
      all_results
      |> Enum.filter(&(&1.status == :success))
      |> Enum.map(&Map.get(&1, :time_to_first_byte, 0))
      |> Enum.sort()

    ttfb_stats = Common.calculate_percentiles(ttfb_times)

    # Get connection stats
    conn_stats = get_tracker_stats(protocol)

    IO.puts(
      "      Completed: #{success_count} successful, #{error_count} errors, #{Float.round(total_bytes / 1_048_576, 1)}MB transferred"
    )

    # Build error breakdown
    errors = Enum.filter(all_results, &(&1.status == :error))

    error_breakdown =
      if error_count > 0 do
        errors
        |> Enum.group_by(fn e ->
          type = e[:error_type] || :unknown
          msg = e[:error] || e[:reason] || "unspecified"
          {type, msg}
        end)
        |> Enum.map(fn {{type, msg}, instances} ->
          %{
            type: type,
            message: msg,
            count: length(instances),
            ports: instances |> Enum.map(&Map.get(&1, :port)) |> Enum.uniq() |> Enum.take(3)
          }
        end)
        |> Enum.sort_by(& &1.count, :desc)
      else
        []
      end

    success_rate =
      if actual_total > 0 do
        Float.round(success_count / actual_total * 100.0, 1)
      else
        0.0
      end

    %{
      duration: duration,
      success_rate: success_rate,
      success_count: success_count,
      error_count: error_count,
      error_breakdown: error_breakdown,
      # Large file specific metrics
      bytes_transferred: total_bytes,
      expected_bytes: expected_bytes,
      mb_per_sec: Float.round(mb_per_sec, 2),
      file_size_mb: file_size_mb,
      # Time to first byte
      ttfb_avg: ttfb_stats.avg,
      ttfb_min: ttfb_stats.min,
      ttfb_max: ttfb_stats.max,
      ttfb_p95: ttfb_stats.p95,
      # Connection stats
      conn_reuse_rate: conn_stats.conn_reuse_rate,
      conn_reused: conn_stats.conn_reused,
      conn_new: conn_stats.conn_new,
      # Integrity verification stats
      integrity_verified: verify_integrity,
      integrity_valid_count: integrity_valid_count,
      integrity_invalid_count: integrity_invalid_count
    }
  end

  defp run_downloads(protocol, file_size_mb, count, worker_id, assigned_port, mode, delay_ms, verify_integrity) do
    # Establish connection once and reuse for all downloads
    case connect(protocol, assigned_port, mode) do
      {:ok, conn} ->
        {results, conn} =
          run_downloads_on_conn(
            conn,
            protocol,
            file_size_mb,
            count,
            worker_id,
            assigned_port,
            mode,
            delay_ms,
            verify_integrity
          )

        # Close connection when done
        if conn && Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)
        results

      {:error, reason} ->
        # Return error results for all downloads
        for i <- 1..count do
          %{
            status: :error,
            bytes_received: 0,
            time_to_first_byte: 0,
            error: inspect(reason),
            error_type: :connect_failed,
            endpoint: "#{protocol}://localhost:#{assigned_port}",
            worker_id: worker_id,
            request_id: i,
            mode: mode,
            hash_valid: false,
            integrity_verified: false
          }
        end
    end
  end

  defp run_downloads_on_conn(
         conn,
         protocol,
         file_size_mb,
         count,
         worker_id,
         assigned_port,
         mode,
         delay_ms,
         verify_integrity
       ) do
    # Pre-compute expected hash for this file size (only if verifying)
    expected_hash = if verify_integrity, do: get_expected_hash(file_size_mb), else: nil

    Enum.reduce(1..count, {[], conn}, fn i, {results, conn} ->
      # Apply pacing delay before each request (except the first)
      if delay_ms > 0 and i > 1, do: Process.sleep(delay_ms)

      path = "/payload/#{file_size_mb}"
      start_time = System.monotonic_time(:millisecond)

      case download_file(conn, path, start_time, verify_integrity) do
        {:ok, conn, bytes_received, ttfb, actual_hash} ->
          end_time = System.monotonic_time(:millisecond)
          increment_reused(protocol)

          # Verify payload integrity (only if enabled)
          {hash_valid, integrity_verified} =
            if verify_integrity do
              {actual_hash == expected_hash, true}
            else
              {nil, false}
            end

          result = %{
            status: :success,
            bytes_received: bytes_received,
            time_to_first_byte: ttfb,
            total_time: end_time - start_time,
            endpoint: "#{protocol}://localhost:#{assigned_port}#{path}",
            worker_id: worker_id,
            request_id: i,
            # Integrity verification
            hash_valid: hash_valid,
            integrity_verified: integrity_verified
          }

          {[result | results], conn}

        {:error, conn, reason, _hash} ->
          end_time = System.monotonic_time(:millisecond)

          result = %{
            status: :error,
            bytes_received: 0,
            time_to_first_byte: 0,
            total_time: end_time - start_time,
            error: inspect(reason),
            error_type: :download_failed,
            endpoint: "#{protocol}://localhost:#{assigned_port}#{path}",
            worker_id: worker_id,
            request_id: i,
            port: assigned_port,
            mode: mode,
            hash_valid: false,
            integrity_verified: false
          }

          # Try to reconnect if connection closed
          conn =
            if conn && Mint.HTTP.open?(conn) do
              conn
            else
              case connect(protocol, assigned_port, mode) do
                {:ok, new_conn} ->
                  increment_new(protocol)
                  new_conn

                {:error, _} ->
                  nil
              end
            end

          {[result | results], conn}
      end
    end)
    |> then(fn {results, conn} -> {Enum.reverse(results), conn} end)
  end

  defp connect(:http, port, :direct) do
    local_ip = LoadTest.Setup.load_test_ip_tuple()
    increment_new(:http)

    Mint.HTTP.connect(:http, "localhost", port,
      mode: :passive,
      transport_opts: [ip: local_ip]
    )
  end

  defp connect(:http, port, :proxy) do
    local_ip = LoadTest.Setup.load_test_ip_tuple()
    increment_new(:http)

    Mint.HTTP.connect(:http, "localhost", port,
      mode: :passive,
      proxy: {:http, @proxy_host, @proxy_port, [transport_opts: [ip: local_ip]]}
    )
  end

  defp connect(:https, port, :direct) do
    local_ip = LoadTest.Setup.load_test_ip_tuple()
    increment_new(:https)

    Mint.HTTP.connect(:https, "localhost", port,
      mode: :passive,
      protocols: [:http1],
      transport_opts: [ip: local_ip, verify: :verify_none]
    )
  end

  defp connect(:https, port, :proxy) do
    local_ip = LoadTest.Setup.load_test_ip_tuple()
    increment_new(:https)

    Mint.HTTP.connect(:https, "localhost", port,
      mode: :passive,
      protocols: [:http1],
      proxy: {:http, @proxy_host, @proxy_port, [transport_opts: [ip: local_ip]]},
      transport_opts: [
        verify: :verify_none,
        verify_fun: {fn _, _, state -> {:valid, state} end, []}
      ]
    )
  end

  # HTTP/2 connections
  defp connect(:http2, port, :direct) do
    local_ip = LoadTest.Setup.load_test_ip_tuple()
    increment_new(:http2)

    Mint.HTTP.connect(:https, "localhost", port,
      mode: :passive,
      protocols: [:http2],
      transport_opts: [ip: local_ip, verify: :verify_none]
    )
  end

  defp connect(:http2, port, :proxy) do
    local_ip = LoadTest.Setup.load_test_ip_tuple()
    increment_new(:http2)

    Mint.HTTP.connect(:https, "localhost", port,
      mode: :passive,
      protocols: [:http2],
      proxy: {:http, @proxy_host, @proxy_port, [transport_opts: [ip: local_ip]]},
      transport_opts: [
        verify: :verify_none,
        verify_fun: {fn _, _, state -> {:valid, state} end, []}
      ]
    )
  end

  defp download_file(nil, _path, _start_time, _verify), do: {:error, nil, :no_connection, nil}

  defp download_file(conn, path, start_time, verify_integrity) do
    # Only include connection header for HTTP/1.x - it's forbidden in HTTP/2
    # Phase 2: Start with test headers
    base_headers = Common.get_test_headers()

    headers =
      case Mint.HTTP.protocol(conn) do
        :http1 -> [{"connection", "keep-alive"} | base_headers]
        :http2 -> base_headers
      end

    case Mint.HTTP.request(conn, "GET", path, headers, nil) do
      {:ok, conn, ref} ->
        # Initialize streaming hash for integrity verification (only if enabled)
        hash_state = if verify_integrity, do: :crypto.hash_init(:sha256), else: nil
        receive_download(conn, ref, start_time, 0, nil, hash_state)

      {:error, conn, reason} ->
        {:error, conn, reason, nil}
    end
  end

  defp receive_download(conn, ref, start_time, bytes_received, ttfb, hash_state, retries \\ 0)

  defp receive_download(conn, _ref, _start_time, _bytes_received, _ttfb, _hash_state, retries)
       when retries > 1000 do
    {:error, conn, :timeout, nil}
  end

  defp receive_download(conn, ref, start_time, bytes_received, ttfb, hash_state, retries) do
    # Use longer timeout for large files (60 seconds)
    case Mint.HTTP.recv(conn, 0, 60_000) do
      {:ok, conn, []} ->
        # No data yet, retry
        receive_download(conn, ref, start_time, bytes_received, ttfb, hash_state, retries + 1)

      {:ok, conn, responses} ->
        {conn, bytes_received, ttfb, hash_state, done?} =
          Enum.reduce(responses, {conn, bytes_received, ttfb, hash_state, false}, fn
            {:status, ^ref, _status}, {conn, bytes, ttfb, hash, done?} ->
              # Record time to first byte on status
              new_ttfb = ttfb || System.monotonic_time(:millisecond) - start_time
              {conn, bytes, new_ttfb, hash, done?}

            {:headers, ^ref, _headers}, {conn, bytes, ttfb, hash, done?} ->
              # Record time to first byte on headers if not already set
              new_ttfb = ttfb || System.monotonic_time(:millisecond) - start_time
              {conn, bytes, new_ttfb, hash, done?}

            {:data, ^ref, data}, {conn, bytes, ttfb, hash, done?} ->
              # Record time to first byte on first data if not already set
              new_ttfb = ttfb || System.monotonic_time(:millisecond) - start_time
              # Update streaming hash with this chunk (only if enabled)
              new_hash = if hash, do: :crypto.hash_update(hash, data), else: nil
              {conn, bytes + byte_size(data), new_ttfb, new_hash, done?}

            {:done, ^ref}, {conn, bytes, ttfb, hash, _} ->
              {conn, bytes, ttfb, hash, true}

            _, acc ->
              acc
          end)

        if done? do
          # Finalize the hash (only if enabled)
          final_hash = if hash_state, do: :crypto.hash_final(hash_state), else: nil
          {:ok, conn, bytes_received, ttfb || 0, final_hash}
        else
          receive_download(conn, ref, start_time, bytes_received, ttfb, hash_state, 0)
        end

      {:error, conn, reason, _responses} ->
        {:error, conn, reason, nil}
    end
  end

  # =============================================================================
  # Display functions for large file specific metrics
  # =============================================================================

  def display_throughput_metrics(direct, proxy) do
    # Format MB/s values (use :erlang.float_to_binary to avoid scientific notation)
    direct_mbps = "#{:erlang.float_to_binary(direct.mb_per_sec / 1, [decimals: 2])} MB/s"
    proxy_mbps = "#{:erlang.float_to_binary(proxy.mb_per_sec / 1, [decimals: 2])} MB/s"

    # Calculate overhead percentage
    overhead =
      if direct.mb_per_sec > 0 do
        percent = (direct.mb_per_sec - proxy.mb_per_sec) / direct.mb_per_sec * 100

        if percent > 0 do
          "#{Float.round(percent, 1)}% slower"
        else
          "#{Float.round(abs(percent), 1)}% faster"
        end
      else
        "-"
      end

    IO.puts(Common.format_row(["Throughput", direct_mbps, proxy_mbps, overhead]))

    IO.puts(
      Common.format_row([
        "Bytes transferred",
        Common.format_bytes(direct.bytes_transferred),
        Common.format_bytes(proxy.bytes_transferred),
        "-"
      ])
    )

    IO.puts(
      Common.format_row([
        "Success rate",
        "#{direct.success_rate}%",
        "#{proxy.success_rate}%",
        "-"
      ])
    )

    IO.puts(
      Common.format_row([
        "Total duration",
        "#{direct.duration}ms",
        "#{proxy.duration}ms",
        Common.format_duration_overhead(direct.duration, proxy.duration)
      ])
    )
  end

  def display_integrity_metrics(direct, proxy) do
    if direct[:integrity_verified] or proxy[:integrity_verified] do
      IO.puts(String.duplicate("-", 80))
      IO.puts("Payload Integrity Verification (SHA256):")

      direct_status =
        if direct[:integrity_verified] do
          if direct.integrity_invalid_count == 0 do
            "✅ #{direct.integrity_valid_count}/#{direct.integrity_valid_count} valid"
          else
            "❌ #{direct.integrity_invalid_count} CORRUPTED"
          end
        else
          "Not verified"
        end

      proxy_status =
        if proxy[:integrity_verified] do
          if proxy.integrity_invalid_count == 0 do
            "✅ #{proxy.integrity_valid_count}/#{proxy.integrity_valid_count} valid"
          else
            "❌ #{proxy.integrity_invalid_count} CORRUPTED"
          end
        else
          "Not verified"
        end

      IO.puts(Common.format_row(["Integrity check", direct_status, proxy_status, "-"]))
    end
  end

  def display_ttfb_metrics(direct, proxy) do
    IO.puts(String.duplicate("-", 80))
    IO.puts("Time to First Byte (TTFB):")

    IO.puts(
      Common.format_row([
        "TTFB avg",
        "#{direct.ttfb_avg}ms",
        "#{proxy.ttfb_avg}ms",
        Common.format_overhead(direct.ttfb_avg, proxy.ttfb_avg)
      ])
    )

    IO.puts(
      Common.format_row([
        "TTFB min",
        "#{direct.ttfb_min}ms",
        "#{proxy.ttfb_min}ms",
        Common.format_overhead(direct.ttfb_min, proxy.ttfb_min)
      ])
    )

    IO.puts(
      Common.format_row([
        "TTFB p95",
        "#{direct.ttfb_p95}ms",
        "#{proxy.ttfb_p95}ms",
        Common.format_overhead(direct.ttfb_p95, proxy.ttfb_p95)
      ])
    )

    IO.puts(
      Common.format_row([
        "TTFB max",
        "#{direct.ttfb_max}ms",
        "#{proxy.ttfb_max}ms",
        Common.format_overhead(direct.ttfb_max, proxy.ttfb_max)
      ])
    )
  end

  def display_no_proxy_throughput_metrics(direct) do
    formatted_mbps = :erlang.float_to_binary(direct.mb_per_sec / 1, decimals: 2)
    IO.puts(Common.format_row(["Throughput", "#{formatted_mbps} MB/s", "N/A", "N/A"]))

    IO.puts(
      Common.format_row([
        "Bytes transferred",
        Common.format_bytes(direct.bytes_transferred),
        "N/A",
        "N/A"
      ])
    )

    IO.puts(Common.format_row(["Success rate", "#{direct.success_rate}%", "N/A", "N/A"]))
    IO.puts(Common.format_row(["Total duration", "#{direct.duration}ms", "N/A", "N/A"]))
  end

  def display_summary(protocol) do
    IO.puts("\n💡 LARGE FILE TRANSFER SUMMARY:")
    IO.puts("   Primary metric: Throughput (MB/s)")
    IO.puts("   Secondary metric: Time to First Byte (TTFB)")

    case protocol do
      :http ->
        IO.puts("\n   HTTP large file transfer includes:")
        IO.puts("   - Request/response processing overhead")
        IO.puts("   - Body streaming and recording")

      :https ->
        IO.puts("\n   HTTPS large file transfer includes:")
        IO.puts("   - SSL termination overhead")
        IO.puts("   - Certificate generation (first request per domain)")
        IO.puts("   - Encryption/decryption of all data")

      :http2 ->
        IO.puts("\n   HTTP/2 large file transfer includes:")
        IO.puts("   - Stream multiplexing")
        IO.puts("   - Flow control management")
        IO.puts("   - Header compression (HPACK)")

      _ ->
        :ok
    end

    IO.puts("\n   📌 Key observations:")
    IO.puts("   - TTFB shows streaming latency (when data starts flowing)")
    IO.puts("   - MB/s shows sustained throughput")
    IO.puts("   - Large overhead indicates store-and-forward vs true streaming")
  end

  # =============================================================================
  # Payload integrity verification
  # =============================================================================

  @doc """
  Computes the expected SHA256 hash for a payload of given size.
  The payload is a repeating 16-byte pattern: <<0, 1, 2, ..., 15>>.
  Uses streaming hash to avoid memory issues with large payloads.
  """
  def compute_expected_hash(size_bytes) do
    chunk_size = 64 * 1024
    pattern_chunk = :binary.copy(@payload_pattern, div(chunk_size, 16))

    num_full_chunks = div(size_bytes, chunk_size)
    remaining = rem(size_bytes, chunk_size)

    # Compute hash in chunks
    hash_state = :crypto.hash_init(:sha256)

    hash_state =
      Enum.reduce(1..num_full_chunks, hash_state, fn _, state ->
        :crypto.hash_update(state, pattern_chunk)
      end)

    hash_state =
      if remaining > 0 do
        :crypto.hash_update(hash_state, binary_part(pattern_chunk, 0, remaining))
      else
        hash_state
      end

    :crypto.hash_final(hash_state)
  end

  # Cache expected hashes for common sizes to avoid recomputation
  @expected_hashes %{}

  defp get_expected_hash(size_mb) do
    size_bytes = size_mb * 1024 * 1024

    case Map.get(@expected_hashes, size_mb) do
      nil -> compute_expected_hash(size_bytes)
      hash -> hash
    end
  end

  # =============================================================================
  # Protocol-aware tracker helpers
  # =============================================================================

  defp reset_tracker(:http2), do: Http2Tracker.reset()
  defp reset_tracker(_protocol), do: Http1Tracker.reset()

  defp get_tracker_stats(:http2) do
    stats = Http2Tracker.get_stats()
    # Normalize HTTP/2 stats to same format as HTTP/1.1
    %{
      conn_reuse_rate: stats.h2_multiplex_ratio,
      conn_reused: stats.h2_requests,
      conn_new: stats.h2_connections
    }
  end

  defp get_tracker_stats(_protocol), do: Http1Tracker.get_stats()

  # HTTP/2 uses different terminology: connections instead of "new", requests instead of "reused"
  defp increment_new(:http2), do: Http2Tracker.increment_connections()
  defp increment_new(_protocol), do: Http1Tracker.increment_new()

  defp increment_reused(:http2), do: Http2Tracker.increment_requests()
  defp increment_reused(_protocol), do: Http1Tracker.increment_reused()
end

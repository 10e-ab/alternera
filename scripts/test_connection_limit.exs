#!/usr/bin/env elixir

# Test connection limit and handling under load

IO.puts("\n=== Connection Handling Test ===\n")

# Get proxy status
status = ReactiveProxy.Proxy.HttpProxyServer.get_status()
IO.puts("Proxy status: #{inspect(status)}")

# Test concurrent connections
IO.puts("\n1. Testing concurrent connections...")

num_connections = 100
port = 8080

tasks =
  for i <- 1..num_connections do
    Task.async(fn ->
      start_time = System.monotonic_time(:millisecond)

      case :gen_tcp.connect('localhost', port, [:binary, active: false], 5000) do
        {:ok, socket} ->
          # Send a simple HTTP request
          request = "GET http://httpbin.org/delay/1 HTTP/1.1\r\nHost: httpbin.org\r\n\r\n"
          :gen_tcp.send(socket, request)

          # Try to receive response
          case :gen_tcp.recv(socket, 0, 10_000) do
            {:ok, _data} ->
              :gen_tcp.close(socket)
              end_time = System.monotonic_time(:millisecond)
              {:ok, i, end_time - start_time}

            {:error, reason} ->
              :gen_tcp.close(socket)
              {:error, i, reason}
          end

        {:error, reason} ->
          {:error, i, reason}
      end
    end)
  end

IO.puts("Launched #{num_connections} concurrent connections...")

# Wait for results with timeout
results = Task.await_many(tasks, 30_000)

successful =
  Enum.filter(results, fn
    {:ok, _, _} -> true
    _ -> false
  end)

failed =
  Enum.filter(results, fn
    {:error, _, _} -> true
    _ -> false
  end)

IO.puts("\nResults:")
IO.puts("  Successful: #{length(successful)}")
IO.puts("  Failed: #{length(failed)}")

if length(successful) > 0 do
  times = Enum.map(successful, fn {:ok, _, time} -> time end)
  avg_time = Enum.sum(times) / length(times)
  max_time = Enum.max(times)
  min_time = Enum.min(times)

  IO.puts("  Average time: #{Float.round(avg_time, 2)}ms")
  IO.puts("  Min time: #{min_time}ms")
  IO.puts("  Max time: #{max_time}ms")
end

if length(failed) > 0 do
  IO.puts("\nFailed connections:")

  failed
  |> Enum.take(5)
  |> Enum.each(fn {:error, i, reason} ->
    IO.puts("  Connection #{i}: #{inspect(reason)}")
  end)
end

# Check proxy status after load
IO.puts("\n2. Checking proxy status after load...")
Process.sleep(1000)
final_status = ReactiveProxy.Proxy.HttpProxyServer.get_status()
IO.puts("Final status: #{inspect(final_status)}")

# Test connection limit
IO.puts("\n3. Testing connection limit enforcement...")
IO.puts("Attempting to exceed max_connections...")

# Try to open many connections without closing them
persistent_sockets =
  for i <- 1..50 do
    case :gen_tcp.connect('localhost', port, [:binary, active: false], 1000) do
      {:ok, socket} ->
        # Send request but don't close
        :gen_tcp.send(socket, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
        socket

      {:error, _} ->
        nil
    end
  end
  |> Enum.filter(&(&1 != nil))

IO.puts("Opened #{length(persistent_sockets)} persistent connections")

# Check if new connections are throttled
case :gen_tcp.connect('localhost', port, [:binary, active: false], 1000) do
  {:ok, socket} ->
    IO.puts("✓ Still accepting new connections")
    :gen_tcp.close(socket)

  {:error, reason} ->
    IO.puts("✗ Connection rejected: #{inspect(reason)}")
end

# Clean up
Enum.each(persistent_sockets, &:gen_tcp.close/1)

IO.puts("\n=== Test Complete ===\n")

#!/usr/bin/env elixir

# Test multiple connections to see if failures are consistent

:ssl.start()

defmodule MultiTest do
  def test_connection(host, proxy_port, attempt) do
    IO.puts("\n=== Attempt #{attempt} ===")

    case :gen_tcp.connect(
           ~c"localhost",
           proxy_port,
           [:binary, active: false, packet: :line],
           5000
         ) do
      {:ok, socket} ->
        # Send CONNECT
        :ok = :gen_tcp.send(socket, "CONNECT #{host}:443 HTTP/1.1\r\nHost: #{host}:443\r\n\r\n")

        case :gen_tcp.recv(socket, 0, 5000) do
          {:ok, response} ->
            if String.contains?(response, "200") do
              IO.puts("✓ CONNECT successful")
              :inet.setopts(socket, packet: :raw)

              # Clear buffer
              case :gen_tcp.recv(socket, 0, 100) do
                {:ok, _} -> :ok
                _ -> :ok
              end

              # SSL handshake
              case :ssl.connect(
                     socket,
                     [
                       verify: :verify_none,
                       server_name_indication: String.to_charlist(host),
                       versions: [:"tlsv1.2", :"tlsv1.3"],
                       middlebox_comp_mode: true
                     ],
                     10000
                   ) do
                {:ok, ssl_socket} ->
                  IO.puts("✓ SSL handshake successful")

                  # Send request
                  :ssl.send(
                    ssl_socket,
                    "GET / HTTP/1.1\r\nHost: #{host}\r\nConnection: close\r\n\r\n"
                  )

                  case :ssl.recv(ssl_socket, 0, 5000) do
                    {:ok, data} ->
                      status = data |> to_string() |> String.split("\r\n") |> List.first()
                      IO.puts("✓ Response: #{status}")
                      :ssl.close(ssl_socket)
                      :success

                    {:error, reason} ->
                      IO.puts("✗ Failed to read response: #{inspect(reason)}")
                      :ssl.close(ssl_socket)
                      :failed
                  end

                {:error, reason} ->
                  IO.puts("✗ SSL handshake failed: #{inspect(reason)}")
                  :gen_tcp.close(socket)
                  :failed
              end
            else
              IO.puts("✗ CONNECT failed")
              :gen_tcp.close(socket)
              :failed
            end

          {:error, reason} ->
            IO.puts("✗ Failed to read CONNECT response: #{inspect(reason)}")
            :gen_tcp.close(socket)
            :failed
        end

      {:error, reason} ->
        IO.puts("✗ Failed to connect: #{inspect(reason)}")
        :failed
    end
  end

  def run_tests(host, count) do
    results =
      for i <- 1..count do
        result = test_connection(host, 8080, i)
        # Small delay between connections
        Process.sleep(500)
        result
      end

    success_count = Enum.count(results, &(&1 == :success))
    failure_count = Enum.count(results, &(&1 == :failed))

    IO.puts("\n=== Summary ===")
    IO.puts("Total: #{count}")
    IO.puts("Success: #{success_count}")
    IO.puts("Failed: #{failure_count}")
    IO.puts("Success rate: #{Float.round(success_count / count * 100, 1)}%")
  end
end

MultiTest.run_tests("static.bonniernews.se", 5)

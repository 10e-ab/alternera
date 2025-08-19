#!/usr/bin/env elixir

# Test script to connect to static.bonniernews.se through the proxy
# Run with: elixir test_bonnier.exs

defmodule ProxyTest do
  def test_connection(host, proxy_port \\ 8080) do
    IO.puts("\n=== Testing connection to #{host} ===\n")

    # Test 1: Plain HTTP request through proxy
    IO.puts("1. Testing HTTP request through proxy...")
    test_http_raw(host, proxy_port)

    # Test 2: HTTPS through CONNECT
    IO.puts("\n2. Testing HTTPS CONNECT request...")
    test_https_connect(host, proxy_port)

    # Test 3: Direct curl test
    IO.puts("\n3. Testing with curl...")
    test_with_curl(host, proxy_port)
  end

  defp test_http_raw(host, proxy_port) do
    case :gen_tcp.connect(~c"localhost", proxy_port, [:binary, active: false, packet: :raw]) do
      {:ok, socket} ->
        # Send HTTP request through proxy
        request = "GET http://#{host}/ HTTP/1.1\r\nHost: #{host}\r\nConnection: close\r\n\r\n"
        :ok = :gen_tcp.send(socket, request)

        # Read response
        case :gen_tcp.recv(socket, 0, 5000) do
          {:ok, response} ->
            lines = String.split(response, "\r\n")
            status_line = List.first(lines)
            IO.puts("   HTTP Response: #{status_line}")

            # Check for redirect
            if String.contains?(status_line, "301") or String.contains?(status_line, "302") do
              location =
                lines
                |> Enum.find(
                  &(String.starts_with?(&1, "Location:") || String.starts_with?(&1, "location:"))
                )
                |> case do
                  nil -> nil
                  loc -> String.replace(loc, ~r/^[Ll]ocation:\s*/, "")
                end

              if location, do: IO.puts("   → Redirects to: #{location}")
            end

          {:error, reason} ->
            IO.puts("   ✗ Failed to read HTTP response: #{inspect(reason)}")
        end

        :gen_tcp.close(socket)

      {:error, reason} ->
        IO.puts("   ✗ Failed to connect to proxy: #{inspect(reason)}")
    end
  end

  defp test_https_connect(host, proxy_port) do
    # Test HTTPS through proxy using CONNECT method
    case :gen_tcp.connect(~c"localhost", proxy_port, [:binary, active: false, packet: :line]) do
      {:ok, socket} ->
        # Send CONNECT request
        connect_request = "CONNECT #{host}:443 HTTP/1.1\r\nHost: #{host}:443\r\n\r\n"
        :ok = :gen_tcp.send(socket, connect_request)

        # Read response
        case :gen_tcp.recv(socket, 0, 5000) do
          {:ok, response} ->
            response_str = String.trim(response)
            IO.puts("   CONNECT Response: #{response_str}")

            if String.contains?(response_str, "200") do
              # Switch to raw mode for SSL
              :inet.setopts(socket, packet: :raw)
              # Clear any remaining data
              :gen_tcp.recv(socket, 0, 100)

              # Try SSL handshake with different TLS versions
              IO.puts("   Attempting SSL handshake...")

              # First try with both TLS 1.2 and 1.3
              ssl_result =
                :ssl.connect(
                  socket,
                  [
                    verify: :verify_none,
                    server_name_indication: String.to_charlist(host),
                    versions: [:"tlsv1.2", :"tlsv1.3"],
                    log_level: :debug
                  ],
                  10000
                )

              case ssl_result do
                {:ok, ssl_socket} ->
                  IO.puts("   ✓ SSL handshake successful!")

                  # Get connection info
                  case :ssl.connection_information(ssl_socket) do
                    {:ok, info} ->
                      IO.puts("   TLS Version: #{inspect(info[:protocol])}")
                      IO.puts("   Cipher: #{inspect(info[:selected_cipher_suite])}")

                    _ ->
                      :ok
                  end

                  # Send a simple HTTP request over SSL
                  http_request = "GET / HTTP/1.1\r\nHost: #{host}\r\nConnection: close\r\n\r\n"
                  :ssl.send(ssl_socket, http_request)

                  # Read first line of response
                  case :ssl.recv(ssl_socket, 0, 5000) do
                    {:ok, data} ->
                      first_line = data |> to_string() |> String.split("\r\n") |> List.first()
                      IO.puts("   ✓ HTTPS Response: #{first_line}")

                    {:error, reason} ->
                      IO.puts("   ✗ Failed to read HTTPS response: #{inspect(reason)}")
                  end

                  :ssl.close(ssl_socket)

                {:error, {:tls_alert, alert}} ->
                  IO.puts("   ✗ SSL handshake failed with TLS alert: #{inspect(alert)}")

                  # Try with TLS 1.2 only
                  IO.puts("   Retrying with TLS 1.2 only...")
                  :gen_tcp.close(socket)
                  retry_with_tls12_only(host, proxy_port)

                {:error, reason} ->
                  IO.puts("   ✗ SSL handshake failed: #{inspect(reason)}")
              end
            else
              IO.puts("   ✗ CONNECT failed")
            end

          {:error, reason} ->
            IO.puts("   ✗ Failed to read CONNECT response: #{inspect(reason)}")
        end

        :gen_tcp.close(socket)

      {:error, reason} ->
        IO.puts("   ✗ Failed to connect to proxy: #{inspect(reason)}")
    end
  end

  defp retry_with_tls12_only(host, proxy_port) do
    case :gen_tcp.connect(~c"localhost", proxy_port, [:binary, active: false, packet: :line]) do
      {:ok, socket} ->
        connect_request = "CONNECT #{host}:443 HTTP/1.1\r\nHost: #{host}:443\r\n\r\n"
        :ok = :gen_tcp.send(socket, connect_request)

        case :gen_tcp.recv(socket, 0, 5000) do
          {:ok, response} ->
            if String.contains?(response, "200") do
              :inet.setopts(socket, packet: :raw)
              :gen_tcp.recv(socket, 0, 100)

              case :ssl.connect(
                     socket,
                     [
                       verify: :verify_none,
                       server_name_indication: String.to_charlist(host),
                       versions: [:"tlsv1.2"]
                     ],
                     10000
                   ) do
                {:ok, ssl_socket} ->
                  IO.puts("   ✓ TLS 1.2 handshake successful!")
                  :ssl.close(ssl_socket)

                {:error, reason} ->
                  IO.puts("   ✗ TLS 1.2 handshake also failed: #{inspect(reason)}")
              end
            end

          _ ->
            :ok
        end

        :gen_tcp.close(socket)

      _ ->
        :ok
    end
  end

  defp test_with_curl(host, proxy_port) do
    # Test with curl command
    cmd =
      "curl -s -o /dev/null -w '%{http_code}' -x http://localhost:#{proxy_port} https://#{host}/ 2>&1"

    case System.cmd("sh", ["-c", cmd]) do
      {output, 0} ->
        IO.puts("   curl HTTPS status code: #{String.trim(output)}")

      {output, _} ->
        IO.puts("   curl failed: #{output}")
    end

    # Test with curl -k (ignore cert validation)
    cmd_insecure =
      "curl -k -s -o /dev/null -w '%{http_code}' -x http://localhost:#{proxy_port} https://#{host}/ 2>&1"

    case System.cmd("sh", ["-c", cmd_insecure]) do
      {output, 0} ->
        IO.puts("   curl -k HTTPS status code: #{String.trim(output)}")

      {output, _} ->
        IO.puts("   curl -k failed: #{output}")
    end
  end
end

# First ensure the proxy is running
IO.puts("Checking if proxy is running on port 8080...")

case :gen_tcp.connect(~c"localhost", 8080, [], 1000) do
  {:ok, socket} ->
    :gen_tcp.close(socket)
    IO.puts("✓ Proxy is running\n")

    # Run the test
    ProxyTest.test_connection("static.bonniernews.se")

    # Also test a known working domain for comparison
    IO.puts("\n" <> String.duplicate("=", 50))
    IO.puts("For comparison, testing httpbin.dev:")
    ProxyTest.test_connection("httpbin.dev")

  {:error, _} ->
    IO.puts("✗ Proxy is not running on port 8080")
    IO.puts("Please start the proxy with: mix phx.server")
end

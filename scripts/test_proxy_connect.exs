#!/usr/bin/env elixir

# Test connecting to static.bonniernews.se through the proxy using gen_tcp

# Start SSL
:ssl.start()

host = "static.bonniernews.se"
proxy_port = 8080

IO.puts("Testing connection to #{host} through proxy on port #{proxy_port}...")

# Connect to proxy
case :gen_tcp.connect(~c"localhost", proxy_port, [:binary, active: false, packet: :line]) do
  {:ok, socket} ->
    IO.puts("✓ Connected to proxy")

    # Send CONNECT request
    connect_request = "CONNECT #{host}:443 HTTP/1.1\r\nHost: #{host}:443\r\n\r\n"
    :ok = :gen_tcp.send(socket, connect_request)
    IO.puts("✓ Sent CONNECT request")

    # Read response
    case :gen_tcp.recv(socket, 0, 5000) do
      {:ok, response} ->
        response_str = String.trim(response)
        IO.puts("✓ Proxy response: #{response_str}")

        if String.contains?(response_str, "200") do
          IO.puts("✓ CONNECT successful, tunnel established")

          # Switch to raw mode for SSL
          :inet.setopts(socket, packet: :raw)

          # Clear any remaining data
          case :gen_tcp.recv(socket, 0, 100) do
            {:ok, _} -> :ok
            _ -> :ok
          end

          # Now do SSL handshake with same options as HttpProxyServer
          IO.puts("Starting SSL handshake with HttpProxyServer options...")

          ssl_client_opts = [
            verify: :verify_none,
            server_name_indication: String.to_charlist(host),
            versions: [:"tlsv1.2", :"tlsv1.3"],
            # middlebox_comp_mode for TLS 1.3 compatibility
            middlebox_comp_mode: true
          ]

          IO.puts("SSL options: #{inspect(ssl_client_opts)}")

          case :ssl.connect(socket, ssl_client_opts, 10000) do
            {:ok, ssl_socket} ->
              IO.puts("✓ SSL handshake successful!")

              # Get connection info
              case :ssl.connection_information(ssl_socket) do
                {:ok, info} ->
                  IO.puts("  TLS Version: #{inspect(info[:protocol])}")
                  IO.puts("  Cipher: #{inspect(info[:selected_cipher_suite])}")

                _ ->
                  :ok
              end

              # Send HTTP request
              http_request = "GET / HTTP/1.1\r\nHost: #{host}\r\nConnection: close\r\n\r\n"
              :ssl.send(ssl_socket, http_request)
              IO.puts("✓ Sent HTTP request")

              # Read response
              case :ssl.recv(ssl_socket, 0, 5000) do
                {:ok, data} ->
                  lines = data |> to_string() |> String.split("\r\n")
                  status_line = List.first(lines)
                  IO.puts("✓ HTTP Response: #{status_line}")

                  # Show a few headers
                  lines
                  |> Enum.take(10)
                  |> Enum.each(&IO.puts("  #{&1}"))

                {:error, reason} ->
                  IO.puts("✗ Failed to read HTTP response: #{inspect(reason)}")
              end

              :ssl.close(ssl_socket)

            {:error, reason} ->
              IO.puts("✗ SSL handshake failed: #{inspect(reason)}")
          end
        else
          IO.puts("✗ CONNECT failed with: #{response_str}")
        end

      {:error, reason} ->
        IO.puts("✗ Failed to read CONNECT response: #{inspect(reason)}")
    end

    :gen_tcp.close(socket)

  {:error, reason} ->
    IO.puts("✗ Failed to connect to proxy: #{inspect(reason)}")
end

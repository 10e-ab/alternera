#!/usr/bin/env elixir

# Test HTTP/2 fix directly through the proxy
defmodule TestHttp2Fix do
  require Logger

  def run do
    IO.puts("\n=== Testing HTTP/2 Fix with Google ===\n")

    # Test URL - Google which supports HTTP/2
    url = "https://www.google.com"

    IO.puts("Testing direct connection with Mint to verify HTTP/2 works...")
    test_direct_mint(url)

    IO.puts("\n\nTesting through proxy's TenantHttp2Client...")
    test_proxy_http2(url)

    IO.puts("\n\nTesting through proxy's Http2ConnectionWorker...")
    test_connection_worker(url)
  end

  defp test_direct_mint(url) do
    uri = URI.parse(url)

    conn_opts = [
      protocols: [:http2, :http1],
      transport_opts: [
        verify: :verify_none,
        versions: [:"tlsv1.2", :"tlsv1.3"]
      ],
      mode: :active
    ]

    case Mint.HTTP.connect(:https, uri.host, 443, conn_opts) do
      {:ok, conn} ->
        IO.puts("Initial state: #{inspect(conn.state)}")

        # Complete handshake if needed
        conn = complete_handshake(conn)

        if conn do
          IO.puts("✓ Direct connection successful - Protocol: #{Mint.HTTP.protocol(conn)}")
          Mint.HTTP.close(conn)
        else
          IO.puts("✗ Direct connection failed - handshake issue")
        end

      {:error, reason} ->
        IO.puts("✗ Direct connection failed: #{inspect(reason)}")
    end
  end

  defp test_proxy_http2(url) do
    # Use the proxy's TenantHttp2Client directly
    case ReactiveProxy.Proxy.TenantHttp2Client.request(
           :get,
           url,
           [],
           nil,
           tenant_id: "test",
           timeout: 10_000
         ) do
      {:ok, response} ->
        IO.puts("✓ TenantHttp2Client request successful")
        IO.puts("  Status: #{response.status}")
        IO.puts("  Protocol: #{response.protocol || "unknown"}")

      {:error, :http2_not_supported} ->
        IO.puts("✗ Server reported as not supporting HTTP/2")

      {:error, reason} ->
        IO.puts("✗ TenantHttp2Client request failed: #{inspect(reason)}")
    end
  end

  defp test_connection_worker(url) do
    uri = URI.parse(url)

    # Start a connection worker directly
    opts = [
      tenant_id: "test",
      scheme: :https,
      host: uri.host,
      port: 443,
      conn_opts: [
        protocols: [:http2, :http1],
        transport_opts: [
          verify: :verify_none,
          versions: [:"tlsv1.2", :"tlsv1.3"]
        ],
        mode: :active
      ]
    ]

    case GenServer.start_link(ReactiveProxy.Proxy.Http2ConnectionWorker, opts) do
      {:ok, worker} ->
        case ReactiveProxy.Proxy.Http2ConnectionWorker.request(
               worker,
               "GET",
               "/",
               [],
               nil,
               timeout: 10_000
             ) do
          {:ok, response} ->
            IO.puts("✓ Http2ConnectionWorker request successful")
            IO.puts("  Status: #{response.status}")
            IO.puts("  Protocol: #{response.protocol || "unknown"}")
            GenServer.stop(worker)

          {:error, reason} ->
            IO.puts("✗ Http2ConnectionWorker request failed: #{inspect(reason)}")
            GenServer.stop(worker)
        end

      {:error, reason} ->
        IO.puts("✗ Failed to start Http2ConnectionWorker: #{inspect(reason)}")
    end
  end

  defp complete_handshake(conn) do
    case conn do
      %Mint.HTTP2{state: :handshaking} ->
        receive do
          message ->
            case Mint.HTTP.stream(conn, message) do
              {:ok, conn, _} ->
                if conn.state == :open do
                  conn
                else
                  complete_handshake(conn)
                end

              {:error, _conn, reason, _} ->
                IO.puts("Handshake error: #{inspect(reason)}")
                nil

              :unknown ->
                complete_handshake(conn)
            end
        after
          5000 ->
            IO.puts("Handshake timeout")
            nil
        end

      _ ->
        conn
    end
  end
end

TestHttp2Fix.run()

#!/usr/bin/env elixir

# Test HTTP/2 proxy functionality
# This script connects to the proxy using HTTP/2 cleartext (h2c) and makes a request

Mix.install([
  {:mint, "~> 1.7"}
])

defmodule HTTP2ProxyTest do
  def run do
    IO.puts("🧪 Testing HTTP/2 Proxy with real upstream...")
    IO.puts("")

    # Connect to proxy with HTTP/2 prior knowledge
    {:ok, conn} = Mint.HTTP.connect(:http, "localhost", 8888, protocols: [:http2])
    IO.puts("✅ Connected to proxy via HTTP/2")

    # Make a request to httpbin.org through the proxy
    # Note: For HTTP/2, we send the full URL in the pseudo-headers
    {:ok, conn, request_ref} =
      Mint.HTTP.request(
        conn,
        "GET",
        "https://httpbin.org/get",
        [
          {"user-agent", "HTTP2ProxyTest/1.0"}
        ],
        nil
      )

    IO.puts("📤 Sent GET request to https://httpbin.org via HTTP/2 proxy")

    # Receive the response
    response = receive_response(conn, request_ref, %{status: nil, headers: [], body: ""})

    IO.puts("")
    IO.puts("📥 Response received:")
    IO.puts("   Status: #{response.status}")
    IO.puts("   Headers: #{length(response.headers)} headers")
    IO.puts("   Body size: #{byte_size(response.body)} bytes")
    IO.puts("")

    if response.status == 200 do
      IO.puts("✅ HTTP/2 proxy test PASSED!")
    else
      IO.puts("❌ HTTP/2 proxy test FAILED - expected 200, got #{response.status}")
      IO.puts("   Body: #{response.body}")
    end

    Mint.HTTP.close(conn)
  end

  defp receive_response(conn, request_ref, response) do
    receive do
      message ->
        case Mint.HTTP.stream(conn, message) do
          {:ok, conn, responses} ->
            response = process_responses(responses, request_ref, response)

            if response[:done] do
              response
            else
              receive_response(conn, request_ref, response)
            end

          {:error, _conn, error, _responses} ->
            IO.puts("❌ Error: #{inspect(error)}")
            response
        end
    after
      30_000 ->
        IO.puts("❌ Timeout waiting for response")
        response
    end
  end

  defp process_responses([], _request_ref, response), do: response

  defp process_responses([response_part | rest], request_ref, acc) do
    acc =
      case response_part do
        {:status, ^request_ref, status} ->
          Map.put(acc, :status, status)

        {:headers, ^request_ref, headers} ->
          Map.put(acc, :headers, acc.headers ++ headers)

        {:data, ^request_ref, data} ->
          Map.put(acc, :body, acc.body <> data)

        {:done, ^request_ref} ->
          Map.put(acc, :done, true)

        _ ->
          acc
      end

    process_responses(rest, request_ref, acc)
  end
end

HTTP2ProxyTest.run()

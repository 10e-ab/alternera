# Debug script to test POST requests through the proxy
Code.require_file("system_tests/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

require Logger

defmodule DebugPostTest do
  @proxy_port 8888
  @local_ip {127, 0, 0, 3}

  def run do
    IO.puts("\n=== Debug POST Test ===\n")

    {:ok, _} = Application.ensure_all_started(:test_server)
    {:ok, test_server} = TestServer.start()
    port = TestServer.port(test_server)
    IO.puts("TestServer running on port #{port}")

    TestServer.add(test_server, "/test-post",
      via: :post,
      to: fn conn ->
        IO.puts("TestServer received POST request!")
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        IO.puts("Body received: #{inspect(body)}")
        Plug.Conn.send_resp(conn, 200, "OK")
      end
    )

    url = "http://localhost:#{port}/test-post"
    body = "test body content"

    IO.puts("\n1. Testing POST with body via Mint through proxy...")
    IO.puts("   URL: #{url}")
    IO.puts("   Body: #{inspect(body)}")

    uri = URI.parse(url)
    host = uri.host
    port = uri.port

    headers = [
      {"host", "#{host}:#{port}"},
      {"content-type", "text/plain"},
      {"content-length", to_string(byte_size(body))}
    ]

    IO.puts("   Headers: #{inspect(headers)}")

    case Mint.HTTP.connect(:http, host, port,
           mode: :passive,
           proxy: {:http, "127.0.0.1", @proxy_port, [transport_opts: [ip: @local_ip]]}
         ) do
      {:ok, conn} ->
        IO.puts("   Connected to proxy!")

        case Mint.HTTP.request(conn, "POST", "/test-post", headers, body) do
          {:ok, conn, ref} ->
            IO.puts("   Request sent, waiting for response...")
            result = receive_response(conn, ref, %{status: nil, headers: [], body: []}, 0)
            IO.puts("   Response: #{inspect(result)}")
            Mint.HTTP.close(conn)

          {:error, _conn, reason} ->
            IO.puts("   Request failed: #{inspect(reason)}")
        end

      {:error, reason} ->
        IO.puts("   Connection failed: #{inspect(reason)}")
    end

    IO.puts("\n2. Testing POST directly to TestServer (no proxy)...")

    case Mint.HTTP.connect(:http, host, port, mode: :passive) do
      {:ok, conn} ->
        IO.puts("   Connected directly!")

        TestServer.add(test_server, "/direct-test",
          via: :post,
          to: fn conn ->
            IO.puts("TestServer received direct POST!")
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            IO.puts("Direct body: #{inspect(body)}")
            Plug.Conn.send_resp(conn, 200, "Direct OK")
          end
        )

        case Mint.HTTP.request(conn, "POST", "/direct-test", headers, body) do
          {:ok, conn, ref} ->
            IO.puts("   Direct request sent, waiting...")
            result = receive_response(conn, ref, %{status: nil, headers: [], body: []}, 0)
            IO.puts("   Direct response: #{inspect(result)}")
            Mint.HTTP.close(conn)

          {:error, _conn, reason} ->
            IO.puts("   Direct request failed: #{inspect(reason)}")
        end

      {:error, reason} ->
        IO.puts("   Direct connection failed: #{inspect(reason)}")
    end

    IO.puts("\n=== Done ===")
    TestServer.stop(test_server)
  end

  defp receive_response(_conn, _ref, _result, retries) when retries > 10 do
    IO.puts("   Timeout after 10 retries")
    %{error: :timeout}
  end

  defp receive_response(conn, ref, result, retries) do
    case Mint.HTTP.recv(conn, 0, 2_000) do
      {:ok, conn, []} ->
        IO.puts("   Empty response, retry #{retries + 1}...")
        receive_response(conn, ref, result, retries + 1)

      {:ok, _conn, responses} ->
        IO.puts("   Got responses: #{length(responses)} items")

        {result, done?} =
          Enum.reduce(responses, {result, false}, fn
            {:status, ^ref, status}, {r, _} ->
              IO.puts("   Status: #{status}")
              {%{r | status: status}, false}

            {:headers, ^ref, hdrs}, {r, _} ->
              IO.puts("   Headers: #{length(hdrs)} items")
              {%{r | headers: r.headers ++ hdrs}, false}

            {:data, ^ref, data}, {r, _} ->
              IO.puts("   Data: #{byte_size(data)} bytes")
              {%{r | body: [data | r.body]}, false}

            {:done, ^ref}, {r, _} ->
              IO.puts("   Done!")
              {r, true}

            other, acc ->
              IO.puts("   Other: #{inspect(other)}")
              acc
          end)

        if done? do
          %{result | body: IO.iodata_to_binary(Enum.reverse(result.body))}
        else
          receive_response(conn, ref, result, 0)
        end

      {:error, _conn, reason, _} ->
        IO.puts("   Error: #{inspect(reason)}")
        %{error: reason}
    end
  end
end

DebugPostTest.run()

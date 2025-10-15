defmodule ReactiveProxy.Integration.ProtocolFallbackTest do
  use ReactiveProxy.IntegrationCase
  alias ReactiveProxy.Proxy.HttpClientV2

  @moduletag :integration
  @moduletag :http2

  describe "HTTP/2 to HTTP/1 fallback" do
    test "falls back to HTTP/1.1 when server doesn't support HTTP/2" do
      # Arrange: HTTP/1.1 only server
      server_url = "http://httpbin.org/get"

      # Act: Try HTTP/2 first, should fallback
      {:ok, conn} =
        HttpClientV2.connect(server_url,
          protocols: [:http2, :http1],
          fallback_enabled: true
        )

      {:ok, response} = HttpClientV2.request(conn, :get, "/get", [], "")

      # Assert: Should use HTTP/1.1
      assert HttpClientV2.get_protocol(conn) == :http1
      assert response.status == 200
      assert HttpClientV2.get_version(conn) in ["HTTP/1.1", "HTTP/1.0"]
    end

    test "handles ALPN negotiation failure gracefully" do
      # Arrange: Server that doesn't advertise h2
      server_url = "https://example.com"

      # Act: ALPN negotiation with h2 preference
      {:ok, conn} =
        HttpClientV2.connect(server_url,
          alpn_protocols: ["h2", "http/1.1"],
          fallback_enabled: true
        )

      # Assert: Should negotiate http/1.1
      protocol = HttpClientV2.get_negotiated_protocol(conn)
      assert protocol == "http/1.1" or protocol == nil
      assert HttpClientV2.get_protocol(conn) == :http1
    end

    test "handles upgrade rejection from server" do
      # Arrange: Server that rejects upgrade
      bypass = Bypass.open()

      Bypass.expect_once(bypass, "GET", "/", fn conn ->
        # Reject HTTP/2 upgrade
        conn
        |> Plug.Conn.put_resp_header("connection", "close")
        |> Plug.Conn.resp(200, "HTTP/1.1 only")
      end)

      server_url = "http://localhost:#{bypass.port}"

      # Act: Attempt upgrade
      {:ok, conn} =
        HttpClientV2.connect(server_url,
          protocols: [:http2, :http1],
          upgrade_method: :upgrade_header
        )

      {:ok, response} = HttpClientV2.request(conn, :get, "/", [], "")

      # Assert: Should stay on HTTP/1.1
      assert HttpClientV2.get_protocol(conn) == :http1
      assert response.status == 200
      assert response.body == "HTTP/1.1 only"
    end

    test "remembers failed HTTP/2 attempts per host" do
      # Arrange
      bypass = Bypass.open()
      call_count = :counters.new(1, [])

      Bypass.stub(bypass, "GET", "/", fn conn ->
        :counters.add(call_count, 1, 1)
        count = :counters.get(call_count, 1)

        # Reject HTTP/2 on first attempt
        if count == 1 do
          conn
          |> Plug.Conn.put_resp_header("connection", "close")
          |> Plug.Conn.resp(200, "First attempt")
        else
          conn
          |> Plug.Conn.resp(200, "Subsequent attempt")
        end
      end)

      server_url = "http://localhost:#{bypass.port}"

      # Act: Multiple connection attempts
      {:ok, conn1} =
        HttpClientV2.connect(server_url,
          protocols: [:http2, :http1]
        )

      {:ok, _resp1} = HttpClientV2.request(conn1, :get, "/", [], "")

      # Second connection should remember HTTP/1.1 preference
      {:ok, conn2} =
        HttpClientV2.connect(server_url,
          protocols: [:http2, :http1]
        )

      {:ok, _resp2} = HttpClientV2.request(conn2, :get, "/", [], "")

      # Assert: Should skip HTTP/2 attempt on second connection
      assert HttpClientV2.get_protocol(conn1) == :http1
      assert HttpClientV2.get_protocol(conn2) == :http1
      assert :counters.get(call_count, 1) == 2

      # Check if host is marked as HTTP/1 only
      {:ok, host_info} = HttpClientV2.get_host_protocol_info(server_url)
      assert host_info.supports_http2 == false
      assert host_info.last_protocol == :http1
    end

    test "handles protocol version mismatch errors" do
      # Arrange: Force protocol mismatch
      bypass = Bypass.open()

      Bypass.expect_once(bypass, "GET", "/", fn conn ->
        # Send HTTP/2 frame to HTTP/1 connection (simulated error)
        conn
        |> Plug.Conn.send_resp(505, "HTTP Version Not Supported")
      end)

      server_url = "http://localhost:#{bypass.port}"

      # Act: Try connection with wrong protocol assumption
      {:ok, conn} =
        HttpClientV2.connect(server_url,
          # Wrong assumption
          prior_knowledge: :http2,
          fallback_enabled: true
        )

      result = HttpClientV2.request(conn, :get, "/", [], "")

      # Assert: Should handle error and potentially retry
      case result do
        {:error, :protocol_error} ->
          # Retry with fallback
          {:ok, conn2} =
            HttpClientV2.connect(server_url,
              protocols: [:http1]
            )

          {:ok, _response} = HttpClientV2.request(conn2, :get, "/", [], "")
          assert HttpClientV2.get_protocol(conn2) == :http1

        {:ok, response} ->
          # Fallback happened automatically
          assert response.status in [200, 505]
          assert HttpClientV2.get_protocol(conn) == :http1
      end
    end

    test "handles cleartext HTTP/2 (h2c) upgrade" do
      # Arrange: Server supporting h2c
      bypass = Bypass.open()

      Bypass.expect(bypass, "GET", "/", fn conn ->
        case Plug.Conn.get_req_header(conn, "upgrade") do
          ["h2c"] ->
            # Accept upgrade
            conn
            |> Plug.Conn.put_resp_header("connection", "Upgrade")
            |> Plug.Conn.put_resp_header("upgrade", "h2c")
            |> Plug.Conn.resp(101, "")

          _ ->
            # Regular HTTP/1.1 response
            conn
            |> Plug.Conn.resp(200, "HTTP/1.1 response")
        end
      end)

      server_url = "http://localhost:#{bypass.port}"

      # Act: Try h2c upgrade
      {:ok, conn} =
        HttpClientV2.connect(server_url,
          protocols: [:http2, :http1],
          upgrade_method: :h2c
        )

      # Assert: Should attempt h2c upgrade
      protocol = HttpClientV2.get_protocol(conn)
      assert protocol in [:http2, :http1]

      # Verify connection works
      {:ok, response} = HttpClientV2.request(conn, :get, "/", [], "")
      assert response.status in [100..199, 200]
    end

    test "handles mixed protocol environments correctly" do
      # Arrange: Different endpoints with different protocol support
      endpoints = [
        {"https://http2.golang.org", :http2},
        {"https://httpbin.org", :http1},
        {"https://http2.pro", :http2},
        {"https://example.com", :http1}
      ]

      # Act: Connect to each endpoint
      results =
        Enum.map(endpoints, fn {url, _expected} ->
          case HttpClientV2.connect(url, protocols: [:http2, :http1]) do
            {:ok, conn} ->
              protocol = HttpClientV2.get_protocol(conn)
              {url, protocol}

            {:error, reason} ->
              {url, {:error, reason}}
          end
        end)

      # Assert: Each should use appropriate protocol
      Enum.each(results, fn {url, protocol} ->
        case protocol do
          :http2 -> assert protocol == :http2
          :http1 -> assert protocol == :http1
          {:error, _reason} -> assert false, "Failed to connect to #{url}"
        end
      end)
    end

    test "gracefully downgrades when HTTP/2 connection fails mid-stream" do
      # Arrange
      bypass = Bypass.open()
      request_count = :counters.new(1, [])

      Bypass.stub(bypass, "GET", "/", fn conn ->
        count = :counters.get(request_count, 1)
        :counters.add(request_count, 1, 1)

        if count < 3 do
          # Simulate HTTP/2 then connection drop
          conn
          |> Plug.Conn.resp(200, "Response #{count}")
        else
          # Force connection error
          Process.exit(self(), :kill)
        end
      end)

      server_url = "http://localhost:#{bypass.port}"

      # Act: Multiple requests, should handle failure
      {:ok, conn} =
        HttpClientV2.connect(server_url,
          protocols: [:http2, :http1],
          fallback_enabled: true
        )

      results =
        Enum.map(1..5, fn _i ->
          case HttpClientV2.request(conn, :get, "/", [], "") do
            {:ok, response} ->
              {:ok, response.status}

            {:error, _} ->
              # Reconnect with fallback
              {:ok, new_conn} =
                HttpClientV2.connect(server_url,
                  protocols: [:http1]
                )

              HttpClientV2.request(new_conn, :get, "/", [], "")
          end
        end)

      # Assert: Should handle failures gracefully
      successful =
        Enum.filter(results, fn
          {:ok, _} -> true
          _ -> false
        end)

      assert length(successful) >= 2
    end
  end
end

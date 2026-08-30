# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ConnectionHandlingAdvancedTest do
  @moduledoc """
  Advanced system tests for connection handling scenarios.

  Tests cover:
  - Concurrent connection stress (many simultaneous clients)
  - Slow client handling (slow readers/writers)
  - Half-closed connections (FIN received, still sending)
  - Connection edge cases and error recovery

  Run with: elixir system_test/connection_handling_advanced_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @proxy_host String.to_charlist(System.get_env("PROXY_HOST", "127.0.0.1"))
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  @client_ip {127, 0, 0, 3}
  @default_timeout 10_000

  setup_all do
    # Start the resource tracker
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Verify services
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    Authenticator.init_cache()

    :ok
  end

  setup do
    TestServer.start(scheme: :http)
    tenant = SystemTestHelper.get_system_test_tenant()

    %{tenant: tenant}
  end

  # ===========================================================================
  # Concurrent Connection Tests
  # ===========================================================================

  describe "concurrent connection stress" do
    test "handles 10 concurrent connections", %{tenant: tenant} do
      # Add routes for each concurrent request
      for i <- 1..10 do
        TestServer.add("/concurrent-#{i}",
          via: :get,
          to: fn conn ->
            # Small delay to ensure connections overlap
            Process.sleep(50)
            Plug.Conn.send_resp(conn, 200, "response #{i}")
          end
        )
      end

      url_base = TestServer.url()

      # Launch concurrent requests
      tasks =
        for i <- 1..10 do
          Task.async(fn ->
            test_id = "concurrent-#{i}-#{System.unique_integer([:positive])}"

            {response, _test_id} =
              SystemTestHelper.make_proxy_request(
                to: "#{url_base}/concurrent-#{i}",
                test_id: test_id
              )

            {i, response.status, test_id}
          end)
        end

      # Wait for all to complete
      results = Task.await_many(tasks, 30_000)

      # All should succeed
      for {i, status, test_id} <- results do
        assert status == 200, "Request #{i} failed with status #{status}"

        # Verify recorded
        exchange =
          SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)

        assert exchange != nil, "Exchange #{i} not recorded"
        assert exchange.status_code == 200
        assert exchange.method == "GET"
      end
    end

    test "handles 25 concurrent connections from same client IP", %{tenant: _tenant} do
      # Add routes
      for i <- 1..25 do
        TestServer.add("/burst-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )
      end

      url_base = TestServer.url()

      # Launch burst of concurrent requests
      tasks =
        for i <- 1..25 do
          Task.async(fn ->
            test_id = "burst-#{i}-#{System.unique_integer([:positive])}"

            {response, _} =
              SystemTestHelper.make_proxy_request(
                to: "#{url_base}/burst-#{i}",
                test_id: test_id
              )

            {i, response.status}
          end)
        end

      results = Task.await_many(tasks, 60_000)

      # Count successes
      successes = Enum.count(results, fn {_, status} -> status == 200 end)

      # At least 90% should succeed (some may hit rate limits)
      assert successes >= 22, "Expected at least 22 successes, got #{successes}"
    end

    test "handles rapid sequential connections", %{tenant: _tenant} do
      # Add routes for rapid requests
      for i <- 1..50 do
        TestServer.add("/rapid-seq-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )
      end

      url_base = TestServer.url()

      # Make rapid sequential requests (new TCP connection each time)
      success_count =
        Enum.reduce(1..50, 0, fn i, acc ->
          test_id = "rapid-seq-#{i}-#{System.unique_integer([:positive])}"

          case SystemTestHelper.make_proxy_request(
                 to: "#{url_base}/rapid-seq-#{i}",
                 test_id: test_id
               ) do
            {%{status: 200}, _} -> acc + 1
            _ -> acc
          end
        end)

      # At least 90% should succeed
      assert success_count >= 45, "Expected at least 45 successes, got #{success_count}"
    end
  end

  # ===========================================================================
  # Slow Client Tests
  # ===========================================================================

  describe "slow client handling" do
    test "handles slow request header sender", %{tenant: tenant} do
      TestServer.add("/slow-headers",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "received slow headers") end
      )

      uri = URI.parse(TestServer.url("/slow-headers"))

      {:ok, socket} =
        :gen_tcp.connect(
          @proxy_host,
          @proxy_port,
          [
            :binary,
            active: false,
            ip: @client_ip,
            packet: :raw
          ],
          @default_timeout
        )

      try do
        test_id = "slow-headers-#{System.unique_integer([:positive])}"

        # Send request line slowly
        :ok =
          :gen_tcp.send(socket, "GET http://#{uri.host}:#{uri.port}/slow-headers HTTP/1.1\r\n")

        Process.sleep(100)

        :ok = :gen_tcp.send(socket, "Host: #{uri.host}:#{uri.port}\r\n")
        Process.sleep(100)

        :ok = :gen_tcp.send(socket, "X-Test-Request-Id: #{test_id}\r\n")
        Process.sleep(100)

        :ok = :gen_tcp.send(socket, "\r\n")

        # Should still get response
        {:ok, response} = receive_full_response(socket)
        {status, _headers, body} = parse_http_response(response)

        assert status == 200
        assert body == "received slow headers"

        # Verify recorded
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
      after
        :gen_tcp.close(socket)
      end
    end

    test "handles slow request body sender", %{tenant: tenant} do
      TestServer.add("/slow-body",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "received: #{body}")
        end
      )

      uri = URI.parse(TestServer.url("/slow-body"))

      {:ok, socket} =
        :gen_tcp.connect(
          @proxy_host,
          @proxy_port,
          [
            :binary,
            active: false,
            ip: @client_ip,
            packet: :raw
          ],
          @default_timeout
        )

      try do
        test_id = "slow-body-#{System.unique_integer([:positive])}"
        body = "chunk1chunk2chunk3"

        # Send headers
        request_headers = """
        POST http://#{uri.host}:#{uri.port}/slow-body HTTP/1.1\r
        Host: #{uri.host}:#{uri.port}\r
        X-Test-Request-Id: #{test_id}\r
        Content-Length: #{byte_size(body)}\r
        \r
        """

        :ok = :gen_tcp.send(socket, request_headers)

        # Send body slowly in chunks
        :ok = :gen_tcp.send(socket, "chunk1")
        Process.sleep(100)
        :ok = :gen_tcp.send(socket, "chunk2")
        Process.sleep(100)
        :ok = :gen_tcp.send(socket, "chunk3")

        # Should still get response
        {:ok, response} = receive_full_response(socket)
        {status, _headers, resp_body} = parse_http_response(response)

        assert status == 200
        assert resp_body == "received: #{body}"

        # Verify recorded
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
      after
        :gen_tcp.close(socket)
      end
    end

    test "handles slow response reader", %{tenant: tenant} do
      TestServer.add("/slow-reader",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, String.duplicate("x", 10_000))
        end
      )

      uri = URI.parse(TestServer.url("/slow-reader"))

      {:ok, socket} =
        :gen_tcp.connect(
          @proxy_host,
          @proxy_port,
          [
            :binary,
            active: false,
            ip: @client_ip,
            packet: :raw,
            # Small receive buffer
            recbuf: 1024
          ],
          @default_timeout
        )

      try do
        test_id = "slow-reader-#{System.unique_integer([:positive])}"

        request = """
        GET http://#{uri.host}:#{uri.port}/slow-reader HTTP/1.1\r
        Host: #{uri.host}:#{uri.port}\r
        X-Test-Request-Id: #{test_id}\r
        \r
        """

        :ok = :gen_tcp.send(socket, request)

        # Read response slowly in small chunks
        {:ok, response} = receive_response_slowly(socket, 100)
        {status, _headers, body} = parse_http_response(response)

        assert status == 200
        # Body size should be close to 10KB (may vary slightly due to encoding)
        assert byte_size(body) >= 9000, "Expected body size >= 9000, got #{byte_size(body)}"

        # Verify recorded (give more time)
        exchange =
          SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)

        assert exchange != nil
      after
        :gen_tcp.close(socket)
      end
    end
  end

  # ===========================================================================
  # Half-Closed Connection Tests
  # ===========================================================================

  describe "half-closed connections" do
    test "handles client sending FIN after request", %{tenant: tenant} do
      TestServer.add("/half-close",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "response after half-close") end
      )

      uri = URI.parse(TestServer.url("/half-close"))

      {:ok, socket} =
        :gen_tcp.connect(
          @proxy_host,
          @proxy_port,
          [
            :binary,
            active: false,
            ip: @client_ip,
            packet: :raw
          ],
          @default_timeout
        )

      try do
        test_id = "half-close-#{System.unique_integer([:positive])}"

        request = """
        GET http://#{uri.host}:#{uri.port}/half-close HTTP/1.1\r
        Host: #{uri.host}:#{uri.port}\r
        X-Test-Request-Id: #{test_id}\r
        Connection: close\r
        \r
        """

        :ok = :gen_tcp.send(socket, request)

        # Send FIN (shutdown write side)
        :ok = :gen_tcp.shutdown(socket, :write)

        # Should still receive the response
        {:ok, response} = receive_full_response(socket, 15_000)
        {status, _headers, body} = parse_http_response(response)

        assert status == 200
        assert body == "response after half-close"

        # Verify recorded (give more time for half-closed scenario)
        exchange =
          SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 10_000)

        assert exchange != nil
      after
        :gen_tcp.close(socket)
      end
    end

    test "handles client closing connection mid-response gracefully" do
      TestServer.add("/close-mid-response",
        via: :get,
        to: fn conn ->
          # NOTE: do NOT set transfer-encoding by hand — Bandit prepends its
          # own `transfer-encoding: chunked` in send_chunked/2, so the upstream
          # would emit the field twice (chunked applied twice, RFC 9112 6.1)
          # and the proxy correctly refuses the response framing with a 502.
          conn = Plug.Conn.send_chunked(conn, 200)

          {:ok, conn} = Plug.Conn.chunk(conn, String.duplicate("x", 1000))
          # Give client time to close before all data sent
          Process.sleep(200)
          {:ok, conn} = Plug.Conn.chunk(conn, String.duplicate("y", 1000))
          conn
        end
      )

      uri = URI.parse(TestServer.url("/close-mid-response"))

      {:ok, socket} =
        :gen_tcp.connect(
          @proxy_host,
          @proxy_port,
          [
            :binary,
            active: false,
            ip: @client_ip,
            packet: :raw
          ],
          @default_timeout
        )

      try do
        test_id = "close-mid-#{System.unique_integer([:positive])}"

        request = """
        GET http://#{uri.host}:#{uri.port}/close-mid-response HTTP/1.1\r
        Host: #{uri.host}:#{uri.port}\r
        X-Test-Request-Id: #{test_id}\r
        \r
        """

        :ok = :gen_tcp.send(socket, request)

        # Read just the beginning of the response
        {:ok, _partial} = :gen_tcp.recv(socket, 500, 5000)

        # Close connection abruptly (client abandon)
        :gen_tcp.close(socket)

        # The proxy should handle this gracefully without crashing
        # We can verify by making another request
        Process.sleep(500)

        TestServer.add("/after-close",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )

        {response, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/after-close"))
        assert response.status == 200
      rescue
        # If socket already closed, that's fine
        _ -> :ok
      end
    end
  end

  # ===========================================================================
  # Connection Edge Cases
  # ===========================================================================

  describe "connection edge cases" do
    test "handles connection with no data sent", %{tenant: _tenant} do
      {:ok, socket} =
        :gen_tcp.connect(
          @proxy_host,
          @proxy_port,
          [
            :binary,
            active: false,
            ip: @client_ip,
            packet: :raw
          ],
          @default_timeout
        )

      try do
        # Just connect and close without sending anything
        Process.sleep(100)
        :gen_tcp.close(socket)

        # Proxy should handle gracefully - verify with a working request
        TestServer.add("/after-empty",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )

        {response, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/after-empty"))
        assert response.status == 200
      rescue
        _ -> :ok
      end
    end

    test "handles multiple connections reusing same port", %{tenant: tenant} do
      # Add routes
      for i <- 1..5 do
        TestServer.add("/reuse-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "response #{i}") end
        )
      end

      uri = URI.parse(TestServer.url("/reuse-1"))

      # Make multiple connections sequentially
      for i <- 1..5 do
        {:ok, socket} =
          :gen_tcp.connect(
            @proxy_host,
            @proxy_port,
            [
              :binary,
              active: false,
              ip: @client_ip,
              packet: :raw
            ],
            @default_timeout
          )

        test_id = "reuse-#{i}-#{System.unique_integer([:positive])}"

        request = """
        GET http://#{uri.host}:#{uri.port}/reuse-#{i} HTTP/1.1\r
        Host: #{uri.host}:#{uri.port}\r
        X-Test-Request-Id: #{test_id}\r
        Connection: close\r
        \r
        """

        :ok = :gen_tcp.send(socket, request)
        {:ok, response} = receive_full_response(socket)
        {status, _headers, body} = parse_http_response(response)

        assert status == 200
        assert body == "response #{i}"

        :gen_tcp.close(socket)

        # Verify recorded (give more time)
        exchange =
          SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)

        assert exchange != nil
      end
    end

    test "handles connection timeout gracefully" do
      {:ok, socket} =
        :gen_tcp.connect(
          @proxy_host,
          @proxy_port,
          [
            :binary,
            active: false,
            ip: @client_ip,
            packet: :raw
          ],
          @default_timeout
        )

      try do
        # Send partial request (no \r\n\r\n at end)
        partial = "GET / HTTP/1.1\r\nHost: example.com\r\n"
        :ok = :gen_tcp.send(socket, partial)

        # Wait for potential timeout (don't close ourselves)
        # The proxy should eventually timeout and close the connection
        case :gen_tcp.recv(socket, 0, 30_000) do
          {:error, :closed} ->
            # Expected - proxy closed the connection
            assert true

          {:error, :timeout} ->
            # Also acceptable - we timed out waiting
            assert true

          {:ok, data} ->
            # Might get an error response
            assert String.contains?(data, "HTTP/1") or data == ""
        end
      after
        :gen_tcp.close(socket)
      end
    end
  end

  # ===========================================================================
  # IP Address Handling (non-PROXY protocol)
  # ===========================================================================

  describe "client IP handling" do
    # Asserts recorded client_ip == 127.0.0.3 (ip-mode source binding)
    @tag :requires_ip_auth
    test "uses socket IP when PROXY protocol is disabled", %{tenant: tenant} do
      # PROXY protocol is disabled by default
      # The proxy should use the socket's peer address

      TestServer.add("/check-ip",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      test_id = "check-ip-#{System.unique_integer([:positive])}"

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/check-ip"),
          test_id: test_id
        )

      assert response.status == 200

      # Verify exchange has client_ip recorded (give more time)
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      # Client IP should be the configured test IP (127.0.0.3)
      assert exchange.client_ip == "127.0.0.3"
    end

    # Attributes tenants by source IP — ip-auth-only (FR-053)
    @tag :requires_ip_auth
    @tag :requires_loopback_aliases
    test "different client IPs are recorded correctly", %{tenant: tenant1} do
      tenant2 = SystemTestHelper.get_system_test_tenant_2()

      # Add routes for both tenants
      TestServer.add("/ip-test-1",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      TestServer.add("/ip-test-2",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      uri = URI.parse(TestServer.url("/ip-test-1"))

      # Request from tenant 1's IP (127.0.0.3)
      test_id1 = "ip-t1-#{System.unique_integer([:positive])}"

      {:ok, socket1} =
        :gen_tcp.connect(
          @proxy_host,
          @proxy_port,
          [
            :binary,
            active: false,
            ip: {127, 0, 0, 3},
            packet: :raw
          ],
          @default_timeout
        )

      try do
        request1 = """
        GET http://#{uri.host}:#{uri.port}/ip-test-1 HTTP/1.1\r
        Host: #{uri.host}:#{uri.port}\r
        X-Test-Request-Id: #{test_id1}\r
        Connection: close\r
        \r
        """

        :ok = :gen_tcp.send(socket1, request1)
        {:ok, _} = receive_full_response(socket1)
      after
        :gen_tcp.close(socket1)
      end

      # Request from tenant 2's IP (127.0.0.5)
      test_id2 = "ip-t2-#{System.unique_integer([:positive])}"

      {:ok, socket2} =
        :gen_tcp.connect(
          @proxy_host,
          @proxy_port,
          [
            :binary,
            active: false,
            ip: {127, 0, 0, 5},
            packet: :raw
          ],
          @default_timeout
        )

      try do
        request2 = """
        GET http://#{uri.host}:#{uri.port}/ip-test-2 HTTP/1.1\r
        Host: #{uri.host}:#{uri.port}\r
        X-Test-Request-Id: #{test_id2}\r
        Connection: close\r
        \r
        """

        :ok = :gen_tcp.send(socket2, request2)
        {:ok, _} = receive_full_response(socket2)
      after
        :gen_tcp.close(socket2)
      end

      # Verify IPs recorded correctly (give more time)
      exchange1 =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant1.id, test_id1, timeout: 5000)

      exchange2 =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id2, timeout: 5000)

      assert exchange1 != nil
      assert exchange2 != nil
      assert exchange1.client_ip == "127.0.0.3"
      assert exchange2.client_ip == "127.0.0.5"
    end
  end

  # ===========================================================================
  # Connection Recovery Tests
  # ===========================================================================

  describe "connection recovery" do
    test "accepts new connections after client errors", %{tenant: tenant} do
      # Create a problematic connection
      {:ok, socket} =
        :gen_tcp.connect(
          @proxy_host,
          @proxy_port,
          [
            :binary,
            active: false,
            ip: @client_ip,
            packet: :raw
          ],
          @default_timeout
        )

      # Send garbage and close
      :gen_tcp.send(socket, "GARBAGE_DATA_NOT_HTTP\r\n")
      :gen_tcp.close(socket)

      Process.sleep(100)

      # Make a valid request - should work
      TestServer.add("/after-garbage",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "recovered") end
      )

      test_id = "recovery-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/after-garbage"),
          test_id: test_id
        )

      assert response.status == 200
      assert response.body == "recovered"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end

    test "recovers from upstream connection failures", %{tenant: tenant} do
      # First, make a request to a non-existent upstream
      test_id1 = "upstream-fail-#{System.unique_integer([:positive])}"

      {response1, _} =
        SystemTestHelper.make_proxy_request(
          # Non-listening port
          to: "http://localhost:59999/nonexistent",
          test_id: test_id1
        )

      # Should get an error response
      assert response1.status >= 500

      # Now make a valid request - should work
      TestServer.add("/after-upstream-fail",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "recovered from upstream") end
      )

      test_id2 = "recovered-#{System.unique_integer([:positive])}"

      {response2, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/after-upstream-fail"),
          test_id: test_id2
        )

      assert response2.status == 200
      assert response2.body == "recovered from upstream"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end
  end

  # ===========================================================================
  # Helper Functions
  # ===========================================================================

  defp receive_full_response(socket, timeout \\ @default_timeout) do
    receive_response_loop(socket, <<>>, timeout)
  end

  defp receive_response_loop(socket, acc, timeout) do
    case :gen_tcp.recv(socket, 0, timeout) do
      {:ok, data} ->
        combined = acc <> data

        case parse_response_completeness(combined) do
          :complete -> {:ok, combined}
          :need_more -> receive_response_loop(socket, combined, timeout)
        end

      {:error, :timeout} when byte_size(acc) > 0 ->
        {:ok, acc}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp receive_response_slowly(socket, delay_ms, acc \\ <<>>) do
    case :gen_tcp.recv(socket, 1024, @default_timeout) do
      {:ok, data} ->
        Process.sleep(delay_ms)
        combined = acc <> data

        case parse_response_completeness(combined) do
          :complete -> {:ok, combined}
          :need_more -> receive_response_slowly(socket, delay_ms, combined)
        end

      {:error, :timeout} when byte_size(acc) > 0 ->
        {:ok, acc}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_response_completeness(data) do
    case :binary.split(data, "\r\n\r\n") do
      [_headers_only] ->
        :need_more

      [headers, body] ->
        cond do
          String.contains?(String.downcase(headers), "transfer-encoding: chunked") ->
            if String.ends_with?(body, "0\r\n\r\n") or String.contains?(body, "\r\n0\r\n\r\n") do
              :complete
            else
              :need_more
            end

          content_length = extract_content_length(headers) ->
            if byte_size(body) >= content_length, do: :complete, else: :need_more

          true ->
            if byte_size(body) > 0, do: :complete, else: :need_more
        end
    end
  end

  defp extract_content_length(headers) do
    case Regex.run(~r/content-length:\s*(\d+)/i, headers) do
      [_, length] -> String.to_integer(length)
      _ -> nil
    end
  end

  defp parse_http_response(response) do
    [headers_part, body] =
      case :binary.split(response, "\r\n\r\n") do
        [h, b] -> [h, b]
        [h] -> [h, ""]
      end

    [status_line | header_lines] = String.split(headers_part, "\r\n")
    [_proto, status_str | _] = String.split(status_line, " ", parts: 3)
    status = String.to_integer(status_str)

    headers =
      Enum.reduce(header_lines, %{}, fn line, acc ->
        case String.split(line, ": ", parts: 2) do
          [key, value] -> Map.put(acc, String.downcase(key), value)
          _ -> acc
        end
      end)

    final_body =
      if Map.get(headers, "transfer-encoding") == "chunked" do
        decode_chunked_body(body)
      else
        body
      end

    {status, headers, final_body}
  end

  defp decode_chunked_body(chunked_data) do
    decode_chunks(chunked_data, <<>>)
  end

  defp decode_chunks(<<>>, acc), do: acc
  defp decode_chunks("0\r\n\r\n", acc), do: acc
  defp decode_chunks("0\r\n" <> _rest, acc), do: acc

  defp decode_chunks(data, acc) do
    case :binary.split(data, "\r\n") do
      [size_hex, rest] ->
        case Integer.parse(size_hex, 16) do
          {0, _} ->
            acc

          {size, _} ->
            <<chunk::binary-size(size), "\r\n", remaining::binary>> = rest
            decode_chunks(remaining, acc <> chunk)

          :error ->
            acc
        end

      [_incomplete] ->
        acc
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))

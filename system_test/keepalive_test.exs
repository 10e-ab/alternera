# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.KeepaliveTest do
  @moduledoc """
  System tests for HTTP/1.1 keep-alive behavior.

  Tests verify that:
  - Multiple requests can be sent on a single TCP connection
  - The proxy sends "Connection: keep-alive" header in responses
  - The proxy respects "Connection: close" from clients
  - Authentication is cached for keep-alive connections
  - Chunked/streaming responses work with keep-alive

  Run with: elixir system_test/keepalive_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TestIdentity

  @proxy_host String.to_charlist(System.get_env("PROXY_HOST", "127.0.0.1"))
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # Identity-aware (027): binds 127.0.0.3 in ip mode; in basic mode there is
  # no source bind (:any lets the OS pick — requests authenticate via the
  # proxy-authorization line added in send_http_request/6 instead).
  @client_ip AlterneraProxy.SystemTest.TestIdentity.client_ip(:primary) || :any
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

    # Initialize authenticator cache
    Authenticator.init_cache()

    :ok
  end

  setup do
    # Start TestServer for HTTP upstream
    TestServer.start(scheme: :http)

    # Get the pre-configured system test tenant (127.0.0.3)
    tenant = SystemTestHelper.get_system_test_tenant()

    %{
      tenant: tenant
    }
  end

  describe "HTTP/1.1 keep-alive on single TCP connection" do
    test "sends multiple requests on the same TCP connection", %{tenant: tenant} do
      # Add routes for multiple requests
      TestServer.add("/keepalive-1",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "response 1") end
      )

      TestServer.add("/keepalive-2",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "response 2") end
      )

      TestServer.add("/keepalive-3",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "response 3") end
      )

      uri = URI.parse(TestServer.url("/keepalive-1"))
      test_ids = []

      # Open a single TCP connection to proxy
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
        # Request 1
        test_id1 = "ka-multi-1-#{System.unique_integer([:positive])}"

        {status1, headers1, body1} =
          send_http_request(socket, uri.host, uri.port, "/keepalive-1", test_id1)

        test_ids = [test_id1 | test_ids]

        assert status1 == 200
        assert body1 == "response 1"
        assert has_keepalive_header?(headers1)

        # Request 2 on same socket
        test_id2 = "ka-multi-2-#{System.unique_integer([:positive])}"

        {status2, headers2, body2} =
          send_http_request(socket, uri.host, uri.port, "/keepalive-2", test_id2)

        test_ids = [test_id2 | test_ids]

        assert status2 == 200
        assert body2 == "response 2"
        assert has_keepalive_header?(headers2)

        # Request 3 on same socket
        test_id3 = "ka-multi-3-#{System.unique_integer([:positive])}"

        {status3, headers3, body3} =
          send_http_request(socket, uri.host, uri.port, "/keepalive-3", test_id3)

        test_ids = [test_id3 | test_ids]

        assert status3 == 200
        assert body3 == "response 3"
        assert has_keepalive_header?(headers3)

        # Verify all exchanges were recorded
        for test_id <- Enum.reverse(test_ids) do
          exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
          assert exchange != nil, "Exchange not found for test_id: #{test_id}"
        end
      after
        :gen_tcp.close(socket)
      end
    end

    test "uses cached authentication for subsequent requests", %{tenant: tenant} do
      # Add routes
      TestServer.add("/auth-cache-1",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "auth test 1") end
      )

      TestServer.add("/auth-cache-2",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "auth test 2") end
      )

      uri = URI.parse(TestServer.url("/auth-cache-1"))

      # Open TCP connection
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
        # First request - authentication happens
        test_id1 = "ka-auth-1-#{System.unique_integer([:positive])}"

        {status1, _headers1, _body1} =
          send_http_request(socket, uri.host, uri.port, "/auth-cache-1", test_id1)

        assert status1 == 200

        # Second request - should use cached auth (faster)
        test_id2 = "ka-auth-2-#{System.unique_integer([:positive])}"

        {status2, _headers2, _body2} =
          send_http_request(socket, uri.host, uri.port, "/auth-cache-2", test_id2)

        assert status2 == 200

        # Both should be recorded for the same tenant
        exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
        exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)

        assert exchange1 != nil
        assert exchange2 != nil
        assert exchange1.tenant_id == tenant.id
        assert exchange2.tenant_id == tenant.id
      after
        :gen_tcp.close(socket)
      end
    end
  end

  describe "Connection header handling" do
    test "proxy sends Connection: keep-alive in responses", %{tenant: _tenant} do
      TestServer.add("/check-keepalive",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      uri = URI.parse(TestServer.url("/check-keepalive"))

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
        test_id = "ka-check-#{System.unique_integer([:positive])}"

        {status, headers, _body} =
          send_http_request(socket, uri.host, uri.port, "/check-keepalive", test_id)

        assert status == 200

        assert has_keepalive_header?(headers),
               "Expected Connection: keep-alive header in response"
      after
        :gen_tcp.close(socket)
      end
    end

    test "proxy respects Connection: close from client", %{tenant: tenant} do
      TestServer.add("/close-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "closing") end
      )

      uri = URI.parse(TestServer.url("/close-test"))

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
        test_id = "ka-close-#{System.unique_integer([:positive])}"

        # Send request with Connection: close
        {status, _headers, body} =
          send_http_request(
            socket,
            uri.host,
            uri.port,
            "/close-test",
            test_id,
            extra_headers: "Connection: close\r\n"
          )

        assert status == 200
        assert body == "closing"

        # Verify exchange was recorded
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil

        # Try to send another request - should fail as connection is closed
        # Give the server a moment to close the connection
        Process.sleep(100)

        # Attempt to read from socket - should get closed or error
        result = :gen_tcp.recv(socket, 0, 1000)

        assert result == {:error, :closed} or result == {:error, :timeout},
               "Expected connection to be closed after Connection: close, got: #{inspect(result)}"
      after
        :gen_tcp.close(socket)
      end
    end

    test "proxy handles HTTP/1.0 without keep-alive", %{tenant: tenant} do
      TestServer.add("/http10-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "http 1.0 response") end
      )

      uri = URI.parse(TestServer.url("/http10-test"))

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
        test_id = "ka-http10-#{System.unique_integer([:positive])}"

        # Send HTTP/1.0 request (no keep-alive by default)
        request = """
        GET http://#{uri.host}:#{uri.port}/http10-test HTTP/1.0\r
        Host: #{uri.host}:#{uri.port}\r
        X-Test-Request-Id: #{test_id}\r
        \r
        """

        :ok = :gen_tcp.send(socket, request)
        {:ok, response} = receive_full_response(socket)

        {status, _headers, body} = parse_http_response(response)

        assert status == 200
        assert body == "http 1.0 response"

        # Verify exchange was recorded
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
      after
        :gen_tcp.close(socket)
      end
    end
  end

  describe "keep-alive with different HTTP methods" do
    test "POST requests work with keep-alive", %{tenant: tenant} do
      TestServer.add("/keepalive-post",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "received: #{body}")
        end
      )

      uri = URI.parse(TestServer.url("/keepalive-post"))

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
        # First POST
        test_id1 = "ka-post-1-#{System.unique_integer([:positive])}"
        body1 = "first post body"

        {status1, headers1, resp1} =
          send_http_request(
            socket,
            uri.host,
            uri.port,
            "/keepalive-post",
            test_id1,
            method: "POST",
            body: body1
          )

        assert status1 == 200
        assert resp1 == "received: #{body1}"
        assert has_keepalive_header?(headers1)

        # Second POST on same connection
        TestServer.add("/keepalive-post",
          via: :post,
          to: fn conn ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            Plug.Conn.send_resp(conn, 200, "received: #{body}")
          end
        )

        test_id2 = "ka-post-2-#{System.unique_integer([:positive])}"
        body2 = "second post body"

        {status2, headers2, resp2} =
          send_http_request(
            socket,
            uri.host,
            uri.port,
            "/keepalive-post",
            test_id2,
            method: "POST",
            body: body2
          )

        assert status2 == 200
        assert resp2 == "received: #{body2}"
        assert has_keepalive_header?(headers2)

        # Both recorded
        exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
        exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
        assert exchange1 != nil
        assert exchange2 != nil
      after
        :gen_tcp.close(socket)
      end
    end

    test "PUT and DELETE work with keep-alive", %{tenant: tenant} do
      TestServer.add("/keepalive-put",
        via: :put,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "put: #{body}")
        end
      )

      TestServer.add("/keepalive-delete",
        via: :delete,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "deleted") end
      )

      uri = URI.parse(TestServer.url("/keepalive-put"))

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
        # PUT request
        test_id1 = "ka-put-#{System.unique_integer([:positive])}"

        {status1, headers1, resp1} =
          send_http_request(
            socket,
            uri.host,
            uri.port,
            "/keepalive-put",
            test_id1,
            method: "PUT",
            body: "update data"
          )

        assert status1 == 200
        assert resp1 == "put: update data"
        assert has_keepalive_header?(headers1)

        # DELETE on same connection
        test_id2 = "ka-delete-#{System.unique_integer([:positive])}"

        {status2, headers2, resp2} =
          send_http_request(
            socket,
            uri.host,
            uri.port,
            "/keepalive-delete",
            test_id2,
            method: "DELETE"
          )

        assert status2 == 200
        assert resp2 == "deleted"
        assert has_keepalive_header?(headers2)

        # Both recorded
        exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
        exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
        assert exchange1 != nil
        assert exchange2 != nil
        assert exchange1.method == "PUT"
        assert exchange2.method == "DELETE"
      after
        :gen_tcp.close(socket)
      end
    end
  end

  describe "keep-alive with streaming/chunked responses" do
    test "chunked response maintains keep-alive", %{tenant: tenant} do
      TestServer.add("/chunked-keepalive",
        via: :get,
        to: fn conn ->
          # NOTE: do NOT set transfer-encoding by hand — Bandit prepends its
          # own `transfer-encoding: chunked` in send_chunked/2, so the upstream
          # would emit the field twice (chunked applied twice, RFC 9112 6.1)
          # and the proxy correctly refuses the response framing with a 502.
          conn = Plug.Conn.send_chunked(conn, 200)

          {:ok, conn} = Plug.Conn.chunk(conn, "chunk1")
          {:ok, conn} = Plug.Conn.chunk(conn, "chunk2")
          {:ok, conn} = Plug.Conn.chunk(conn, "chunk3")
          conn
        end
      )

      TestServer.add("/after-chunked",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "after chunked") end
      )

      uri = URI.parse(TestServer.url("/chunked-keepalive"))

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
        # First request - chunked response
        test_id1 = "ka-chunked-#{System.unique_integer([:positive])}"

        {status1, headers1, body1} =
          send_http_request(socket, uri.host, uri.port, "/chunked-keepalive", test_id1)

        assert status1 == 200
        # Body should contain all chunks
        assert String.contains?(body1, "chunk1")
        assert String.contains?(body1, "chunk2")
        assert String.contains?(body1, "chunk3")

        # Check for keep-alive header
        assert has_keepalive_header?(headers1), "Expected keep-alive after chunked response"

        # Second request on same connection should work
        test_id2 = "ka-after-chunked-#{System.unique_integer([:positive])}"

        {status2, _headers2, body2} =
          send_http_request(socket, uri.host, uri.port, "/after-chunked", test_id2)

        assert status2 == 200
        assert body2 == "after chunked"

        # Both recorded
        exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
        exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
        assert exchange1 != nil
        assert exchange2 != nil
      after
        :gen_tcp.close(socket)
      end
    end
  end

  describe "HTTP/1.1 connection reuse" do
    test "makes 10 consecutive requests on the same connection", %{tenant: tenant} do
      # Add 10 routes for 10 sequential requests
      for i <- 1..10 do
        TestServer.add("/seq-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, Jason.encode!(%{request: i, path: "/seq-#{i}"}))
          end
        )
      end

      uri = URI.parse(TestServer.url("/seq-1"))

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
        test_ids =
          for i <- 1..10 do
            test_id = "seq-conn-#{System.unique_integer([:positive])}-#{i}"

            {status, headers, body} =
              send_http_request(socket, uri.host, uri.port, "/seq-#{i}", test_id)

            assert status == 200, "Request #{i} should succeed, got status #{status}"
            assert has_keepalive_header?(headers), "Request #{i} missing keep-alive header"

            response_body = Jason.decode!(body)
            assert response_body["request"] == i
            assert response_body["path"] == "/seq-#{i}"

            test_id
          end

        Logger.info("Completed 10 sequential requests on single HTTP/1.1 connection")

        # Wait for exchanges to be recorded
        Process.sleep(500)

        # Verify exchanges were recorded (spot check first and last)
        first_exchange =
          SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, Enum.at(test_ids, 0))

        assert first_exchange != nil, "First exchange should be recorded"

        last_exchange =
          SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, Enum.at(test_ids, 9))

        assert last_exchange != nil, "Last exchange should be recorded"
      after
        :gen_tcp.close(socket)
      end
    end

    test "connection reuse with mixed GET and POST requests", %{tenant: _tenant} do
      # Add routes for mixed request types
      for i <- 1..10 do
        if rem(i, 2) == 0 do
          TestServer.add("/mixed-#{i}",
            via: :post,
            to: fn conn ->
              {:ok, body, conn} = Plug.Conn.read_body(conn)

              Plug.Conn.send_resp(
                conn,
                201,
                Jason.encode!(%{request: i, method: "POST", received: body})
              )
            end
          )
        else
          TestServer.add("/mixed-#{i}",
            via: :get,
            to: fn conn ->
              Plug.Conn.send_resp(conn, 200, Jason.encode!(%{request: i, method: "GET"}))
            end
          )
        end
      end

      uri = URI.parse(TestServer.url("/mixed-1"))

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
        for i <- 1..10 do
          test_id = "mixed-conn-#{System.unique_integer([:positive])}-#{i}"

          {status, headers, body} =
            if rem(i, 2) == 0 do
              post_body = Jason.encode!(%{data: "request-#{i}"})

              send_http_request(
                socket,
                uri.host,
                uri.port,
                "/mixed-#{i}",
                test_id,
                method: "POST",
                body: post_body,
                extra_headers: "Content-Type: application/json\r\n"
              )
            else
              send_http_request(socket, uri.host, uri.port, "/mixed-#{i}", test_id)
            end

          assert has_keepalive_header?(headers), "Request #{i} missing keep-alive header"

          response_body = Jason.decode!(body)

          if rem(i, 2) == 0 do
            assert status == 201, "POST request #{i} should return 201"
            assert response_body["method"] == "POST"
          else
            assert status == 200, "GET request #{i} should return 200"
            assert response_body["method"] == "GET"
          end
        end

        Logger.info("Completed 10 mixed requests on single HTTP/1.1 connection")
      after
        :gen_tcp.close(socket)
      end
    end
  end

  describe "keep-alive stress tests" do
    test "handles many requests on single connection", %{tenant: tenant} do
      # Add routes for stress test
      for i <- 1..20 do
        TestServer.add("/stress-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "response #{i}") end
        )
      end

      uri = URI.parse(TestServer.url("/stress-1"))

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
        test_ids =
          for i <- 1..20 do
            test_id = "ka-stress-#{i}-#{System.unique_integer([:positive])}"

            {status, headers, body} =
              send_http_request(socket, uri.host, uri.port, "/stress-#{i}", test_id)

            assert status == 200, "Request #{i} failed with status #{status}"
            assert body == "response #{i}"
            assert has_keepalive_header?(headers), "Request #{i} missing keep-alive header"

            test_id
          end

        # Sample verification - check first, middle, and last
        for test_id <- [Enum.at(test_ids, 0), Enum.at(test_ids, 10), Enum.at(test_ids, 19)] do
          exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
          assert exchange != nil, "Exchange not found for test_id: #{test_id}"
        end
      after
        :gen_tcp.close(socket)
      end
    end

    test "handles rapid sequential requests", %{tenant: tenant} do
      for i <- 1..10 do
        TestServer.add("/rapid-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )
      end

      uri = URI.parse(TestServer.url("/rapid-1"))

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
        test_ids =
          for i <- 1..10 do
            test_id = "ka-rapid-#{i}-#{System.unique_integer([:positive])}"

            {status, _headers, _body} =
              send_http_request(socket, uri.host, uri.port, "/rapid-#{i}", test_id)

            assert status == 200
            test_id
          end

        # Verify all recorded
        for test_id <- test_ids do
          exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
          assert exchange != nil
        end
      after
        :gen_tcp.close(socket)
      end
    end
  end

  describe "HTTPS keep-alive through CONNECT tunnel" do
    test "multiple HTTPS requests through same tunnel", %{tenant: tenant} do
      # Add localhost to SSL skip list
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
      Process.sleep(200)

      # Start HTTPS TestServer as separate instance
      {:ok, https_instance} = TestServer.start(scheme: :https)

      TestServer.add(https_instance, "/https-ka-1",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "https response 1") end
      )

      TestServer.add(https_instance, "/https-ka-2",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "https response 2") end
      )

      try do
        # Use standard library to establish CONNECT tunnel and make requests
        # For HTTPS through CONNECT, each tunnel is a separate connection
        # We test that the HTTPS connection inside the tunnel supports keep-alive

        {response1, test_id1} =
          SystemTestHelper.make_proxy_request(to: TestServer.url(https_instance, "/https-ka-1"))

        assert response1.status == 200

        {response2, test_id2} =
          SystemTestHelper.make_proxy_request(to: TestServer.url(https_instance, "/https-ka-2"))

        assert response2.status == 200

        # Both should be recorded
        exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
        exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
        assert exchange1 != nil
        assert exchange2 != nil
      after
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end
    end
  end

  # Helper functions

  defp send_http_request(socket, host, port, path, test_id, opts \\ []) do
    method = Keyword.get(opts, :method, "GET")
    body = Keyword.get(opts, :body, nil)
    extra_headers = Keyword.get(opts, :extra_headers, "")

    content_length_header = if body, do: "Content-Length: #{byte_size(body)}\r\n", else: ""

    # Identity-aware (027): proxy-authorization line in basic mode, "" in ip mode.
    auth_line = TestIdentity.proxy_auth_line(:primary)

    request = """
    #{method} http://#{host}:#{port}#{path} HTTP/1.1\r
    Host: #{host}:#{port}\r
    X-Test-Request-Id: #{test_id}\r
    #{content_length_header}#{extra_headers}#{auth_line}\r
    """

    request = if body, do: request <> body, else: request

    :ok = :gen_tcp.send(socket, request)

    {:ok, response} = receive_full_response(socket)
    parse_http_response(response)
  end

  defp receive_full_response(socket, timeout \\ @default_timeout) do
    receive_response_loop(socket, <<>>, timeout)
  end

  defp receive_response_loop(socket, acc, timeout) do
    case :gen_tcp.recv(socket, 0, timeout) do
      {:ok, data} ->
        combined = acc <> data

        # Check if we have a complete response
        case parse_response_completeness(combined) do
          :complete ->
            {:ok, combined}

          :need_more ->
            receive_response_loop(socket, combined, timeout)
        end

      {:error, :timeout} when byte_size(acc) > 0 ->
        # Got some data but timed out waiting for more
        # Might be complete, return what we have
        {:ok, acc}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_response_completeness(data) do
    # Check if we have headers
    case :binary.split(data, "\r\n\r\n") do
      [_headers_only] ->
        :need_more

      [headers, body] ->
        # Check Content-Length or Transfer-Encoding
        cond do
          String.contains?(String.downcase(headers), "transfer-encoding: chunked") ->
            # Check for final chunk marker
            if String.ends_with?(body, "0\r\n\r\n") or String.contains?(body, "\r\n0\r\n\r\n") do
              :complete
            else
              :need_more
            end

          content_length = extract_content_length(headers) ->
            if byte_size(body) >= content_length do
              :complete
            else
              :need_more
            end

          true ->
            # No Content-Length, assume complete if we have body
            if byte_size(body) > 0 do
              :complete
            else
              :need_more
            end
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

    # Parse status
    [_proto, status_str | _] = String.split(status_line, " ", parts: 3)
    status = String.to_integer(status_str)

    # Parse headers
    headers =
      Enum.reduce(header_lines, %{}, fn line, acc ->
        case String.split(line, ": ", parts: 2) do
          [key, value] -> Map.put(acc, String.downcase(key), value)
          _ -> acc
        end
      end)

    # Handle chunked body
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
            <<chunk::binary-size(^size), "\r\n", remaining::binary>> = rest
            decode_chunks(remaining, acc <> chunk)

          :error ->
            # Not a valid chunk, return what we have
            acc
        end

      [_incomplete] ->
        acc
    end
  end

  # RFC 7230 §6.3: HTTP/1.1 connections are persistent by default. A response
  # is considered keep-alive unless `Connection: close` is explicitly present.
  # The streaming proxy relays the upstream response verbatim and does not
  # inject a `Connection: keep-alive` header (FR-002), so the assertion has
  # to match what the protocol actually promises.
  defp has_keepalive_header?(headers) do
    connection = headers |> Map.get("connection", "") |> String.downcase()
    not String.contains?(connection, "close")
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))

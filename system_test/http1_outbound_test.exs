# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.HTTP1OutboundTest do
  @moduledoc """
  System tests for outbound HTTP/1.1 protocol support.
  Tests HTTP/1.1 connections from proxy to upstream servers (proxy -> upstream).

  Covers both HTTP and HTTPS upstream servers to verify:
  - HTTP upstream: Direct HTTP/1.1 forwarding
  - HTTPS upstream: SSL termination with HTTP/1.1 to upstream

  Run with: elixir system_test/http1_outbound_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # Forward-proxy destination — honors PROXY_HOST for non-loopback targets (027)
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TestIdentity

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

    # Ensure HTTP/1.1 only mode for outbound
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _updated} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
    Logger.info("Set outbound HTTP/1.1 only mode for tenant #{tenant.id}")

    # Add localhost to SSL skip verification list for TestServer HTTPS tests
    {:ok, _updated} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
    Logger.info("Added localhost to SSL skip verification hosts for tenant #{tenant.id}")

    on_exit(fn ->
      # Clean up: restore empty skip hosts list
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      Logger.info("Restored empty SSL skip verification hosts for tenant #{tenant.id}")
    end)

    :ok
  end

  describe "HTTP/1.1 outbound to HTTP upstream" do
    setup do
      # Start TestServer for HTTP upstream
      TestServer.start(scheme: :http)
      tenant = SystemTestHelper.get_system_test_tenant()
      %{tenant: tenant}
    end

    test "makes HTTP/1.1 requests to upstream", %{tenant: tenant} do
      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/test"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      # Verify outbound protocol is HTTP/1.1
      assert exchange.upstream_protocol == "HTTP/1.1"
    end

    test "forwards request body to upstream", %{tenant: tenant} do
      test_body = Jason.encode!(%{message: "hello upstream"})

      TestServer.add("/echo",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          assert body == test_body
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/echo"),
          method: :post,
          body: test_body,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200
      assert response.body == test_body

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"
      assert exchange.upstream_protocol == "HTTP/1.1"
    end

    test "forwards headers to upstream", %{tenant: tenant} do
      TestServer.add("/headers",
        via: :get,
        to: fn conn ->
          auth = Plug.Conn.get_req_header(conn, "authorization")
          custom = Plug.Conn.get_req_header(conn, "x-custom")

          response =
            Jason.encode!(%{
              authorization: List.first(auth),
              custom: List.first(custom)
            })

          Plug.Conn.send_resp(conn, 200, response)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/headers"),
          headers: [
            {"authorization", "Bearer test-token"},
            {"x-custom", "custom-value"}
          ]
        )

      assert response.status == 200

      body = Jason.decode!(response.body)
      assert body["authorization"] == "Bearer test-token"
      assert body["custom"] == "custom-value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.upstream_protocol == "HTTP/1.1"
    end

    test "handles upstream errors gracefully", %{tenant: tenant} do
      TestServer.add("/error",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 500, "Internal Server Error")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/error"))

      assert response.status == 500

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 500
      assert exchange.upstream_protocol == "HTTP/1.1"
    end

    test "handles upstream 404 responses", %{tenant: tenant} do
      TestServer.add("/not-found",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 404, "Not Found")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/not-found"))

      assert response.status == 404

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 404
      assert exchange.upstream_protocol == "HTTP/1.1"
    end

    test "handles large response bodies", %{tenant: tenant} do
      # Generate a 100KB response
      large_body = String.duplicate("x", 100_000)

      TestServer.add("/large",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, large_body)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/large"))

      assert response.status == 200
      assert byte_size(response.body) == 100_000

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.upstream_protocol == "HTTP/1.1"
    end

    test "handles chunked responses", %{tenant: tenant} do
      TestServer.add("/chunked",
        via: :get,
        to: fn conn ->
          conn = Plug.Conn.send_chunked(conn, 200)
          {:ok, conn} = Plug.Conn.chunk(conn, "chunk1")
          {:ok, conn} = Plug.Conn.chunk(conn, "chunk2")
          {:ok, conn} = Plug.Conn.chunk(conn, "chunk3")
          conn
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/chunked"))

      assert response.status == 200
      assert response.body == "chunk1chunk2chunk3"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.upstream_protocol == "HTTP/1.1"
    end
  end

  describe "HTTP/1.1 outbound to HTTPS upstream" do
    setup do
      # Start TestServer for HTTPS upstream (uses self-signed certs)
      # Using Cowboy for HTTP/1.1 only (no ALPN/HTTP2)
      TestServer.start(scheme: :https)
      tenant = SystemTestHelper.get_system_test_tenant()
      %{tenant: tenant}
    end

    test "makes HTTP/1.1 requests to HTTPS upstream", %{tenant: tenant} do
      TestServer.add("/secure-test",
        via: :get,
        to: fn conn ->
          protocol = Plug.Conn.get_http_protocol(conn)
          Plug.Conn.send_resp(conn, 200, "Secure OK - #{protocol}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/secure-test"))

      assert response.status == 200
      assert response.body =~ "Secure OK"
      # TestServer with Cowboy uses HTTP/1.1
      assert response.body =~ "HTTP/1.1"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      # HTTPS CONNECT tunnel records the protocol of the tunneled request
      assert exchange.upstream_protocol == "HTTP/1.1"
    end

    test "forwards POST body to HTTPS upstream", %{tenant: tenant} do
      test_body = Jason.encode!(%{secure: true, data: "sensitive"})

      TestServer.add("/secure-echo",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/secure-echo"),
          method: :post,
          body: test_body,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200
      assert response.body == test_body

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"
    end

    test "forwards headers to HTTPS upstream", %{tenant: tenant} do
      TestServer.add("/secure-headers",
        via: :get,
        to: fn conn ->
          auth = Plug.Conn.get_req_header(conn, "authorization")
          custom = Plug.Conn.get_req_header(conn, "x-secure-header")

          response =
            Jason.encode!(%{
              authorization: List.first(auth),
              secure_header: List.first(custom)
            })

          Plug.Conn.send_resp(conn, 200, response)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/secure-headers"),
          headers: [
            {"authorization", "Bearer secure-token"},
            {"x-secure-header", "secure-value"}
          ]
        )

      assert response.status == 200

      body = Jason.decode!(response.body)
      assert body["authorization"] == "Bearer secure-token"
      assert body["secure_header"] == "secure-value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end

    test "handles HTTPS upstream errors", %{tenant: tenant} do
      TestServer.add("/secure-error",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 503, "Service Unavailable")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/secure-error"))

      assert response.status == 503

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 503
    end

    test "handles large response from HTTPS upstream", %{tenant: tenant} do
      # Generate a 50KB response
      large_body = String.duplicate("s", 100_000)

      TestServer.add("/secure-large",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, large_body)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/secure-large"))

      assert response.status == 200
      assert byte_size(response.body) == 100_000

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end

    test "records exchange for HTTPS CONNECT tunnel", %{tenant: tenant} do
      TestServer.add("/secure-record",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "recorded")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/secure-record"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.method == "GET"
      assert exchange.status_code == 200
      # URL should show https scheme
      assert exchange.url =~ "https://"
    end
  end

  describe "HTTPS connection reuse through CONNECT tunnel" do
    setup do
      # Start TestServer for HTTPS upstream
      TestServer.start(scheme: :https)
      tenant = SystemTestHelper.get_system_test_tenant()
      %{tenant: tenant}
    end

    test "makes 10 consecutive HTTPS requests through same tunnel", %{tenant: tenant} do
      # Add 10 routes for sequential requests
      for i <- 1..10 do
        TestServer.add("/https-seq-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, Jason.encode!(%{request: i, path: "/https-seq-#{i}"}))
          end
        )
      end

      uri = URI.parse(TestServer.url())

      # Establish CONNECT tunnel to proxy (identity-aware: source bind in
      # ip mode, proxy-authorization on the CONNECT in basic mode)
      {:ok, tcp_socket} =
        :gen_tcp.connect(
          String.to_charlist(@proxy_host),
          @proxy_port,
          [:binary, active: false] ++ TestIdentity.bind_opts(:primary),
          10_000
        )

      # Send CONNECT request
      connect_req =
        "CONNECT #{uri.host}:#{uri.port} HTTP/1.1\r\nHost: #{uri.host}:#{uri.port}\r\n" <>
          TestIdentity.proxy_auth_line(:primary) <> "\r\n"

      :ok = :gen_tcp.send(tcp_socket, connect_req)

      # Read CONNECT response
      {:ok, connect_response} = :gen_tcp.recv(tcp_socket, 0, 10_000)
      assert connect_response =~ "200"

      # Upgrade to TLS (HTTP/1.1 only, no ALPN)
      {:ok, tls_socket} =
        :ssl.connect(tcp_socket,
          verify: :verify_none,
          server_name_indication: String.to_charlist(uri.host)
        )

      try do
        test_ids =
          for i <- 1..10 do
            test_id = "https-seq-#{System.unique_integer([:positive])}-#{i}"

            # Build HTTP/1.1 request
            request =
              "GET /https-seq-#{i} HTTP/1.1\r\n" <>
                "Host: #{uri.host}:#{uri.port}\r\n" <>
                "X-Test-Request-Id: #{test_id}\r\n" <>
                "Connection: keep-alive\r\n" <>
                "\r\n"

            :ok = :ssl.send(tls_socket, request)

            # Read response
            {:ok, response_data} = receive_https_response(tls_socket)
            {status, _headers, body} = parse_http_response(response_data)

            assert status == 200, "Request #{i} should succeed, got status #{status}"

            response_body = Jason.decode!(body)
            assert response_body["request"] == i
            assert response_body["path"] == "/https-seq-#{i}"

            test_id
          end

        Logger.info("Completed 10 sequential HTTPS requests through single CONNECT tunnel")

        # Wait for exchanges to be recorded
        Process.sleep(500)

        # Verify exchanges were recorded
        first_exchange =
          SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, Enum.at(test_ids, 0))

        assert first_exchange != nil, "First exchange should be recorded"

        last_exchange =
          SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, Enum.at(test_ids, 9))

        assert last_exchange != nil, "Last exchange should be recorded"
      after
        :ssl.close(tls_socket)
      end
    end

    test "HTTPS connection reuse with mixed GET and POST requests", %{tenant: _tenant} do
      # Add routes for mixed request types
      for i <- 1..10 do
        if rem(i, 2) == 0 do
          TestServer.add("/https-mixed-#{i}",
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
          TestServer.add("/https-mixed-#{i}",
            via: :get,
            to: fn conn ->
              Plug.Conn.send_resp(conn, 200, Jason.encode!(%{request: i, method: "GET"}))
            end
          )
        end
      end

      uri = URI.parse(TestServer.url())

      # Establish CONNECT tunnel (identity-aware: source bind in ip mode,
      # proxy-authorization on the CONNECT in basic mode)
      {:ok, tcp_socket} =
        :gen_tcp.connect(
          String.to_charlist(@proxy_host),
          @proxy_port,
          [:binary, active: false] ++ TestIdentity.bind_opts(:primary),
          10_000
        )

      connect_req =
        "CONNECT #{uri.host}:#{uri.port} HTTP/1.1\r\nHost: #{uri.host}:#{uri.port}\r\n" <>
          TestIdentity.proxy_auth_line(:primary) <> "\r\n"

      :ok = :gen_tcp.send(tcp_socket, connect_req)
      {:ok, connect_response} = :gen_tcp.recv(tcp_socket, 0, 10_000)
      assert connect_response =~ "200"

      # Upgrade to TLS
      {:ok, tls_socket} =
        :ssl.connect(tcp_socket,
          verify: :verify_none,
          server_name_indication: String.to_charlist(uri.host)
        )

      try do
        for i <- 1..10 do
          test_id = "https-mixed-#{System.unique_integer([:positive])}-#{i}"

          request =
            if rem(i, 2) == 0 do
              post_body = Jason.encode!(%{data: "request-#{i}"})

              "POST /https-mixed-#{i} HTTP/1.1\r\n" <>
                "Host: #{uri.host}:#{uri.port}\r\n" <>
                "X-Test-Request-Id: #{test_id}\r\n" <>
                "Content-Type: application/json\r\n" <>
                "Content-Length: #{byte_size(post_body)}\r\n" <>
                "Connection: keep-alive\r\n" <>
                "\r\n" <>
                post_body
            else
              "GET /https-mixed-#{i} HTTP/1.1\r\n" <>
                "Host: #{uri.host}:#{uri.port}\r\n" <>
                "X-Test-Request-Id: #{test_id}\r\n" <>
                "Connection: keep-alive\r\n" <>
                "\r\n"
            end

          :ok = :ssl.send(tls_socket, request)

          {:ok, response_data} = receive_https_response(tls_socket)
          {status, _headers, body} = parse_http_response(response_data)

          response_body = Jason.decode!(body)

          if rem(i, 2) == 0 do
            assert status == 201, "POST request #{i} should return 201"
            assert response_body["method"] == "POST"
          else
            assert status == 200, "GET request #{i} should return 200"
            assert response_body["method"] == "GET"
          end
        end

        Logger.info("Completed 10 mixed HTTPS requests through single CONNECT tunnel")
      after
        :ssl.close(tls_socket)
      end
    end
  end

  # Helper functions for HTTPS connection reuse tests

  defp receive_https_response(socket, timeout \\ 10_000) do
    receive_https_response_loop(socket, <<>>, timeout)
  end

  defp receive_https_response_loop(socket, acc, timeout) do
    case :ssl.recv(socket, 0, timeout) do
      {:ok, data} ->
        combined = acc <> data

        case check_response_complete(combined) do
          :complete -> {:ok, combined}
          :need_more -> receive_https_response_loop(socket, combined, timeout)
        end

      {:error, :timeout} when byte_size(acc) > 0 ->
        {:ok, acc}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp check_response_complete(data) do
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

    [status_line | _header_lines] = String.split(headers_part, "\r\n")
    [_proto, status_str | _] = String.split(status_line, " ", parts: 3)
    status = String.to_integer(status_str)

    headers =
      headers_part
      |> String.split("\r\n")
      |> Enum.drop(1)
      |> Enum.reduce(%{}, fn line, acc ->
        case String.split(line, ": ", parts: 2) do
          [key, value] -> Map.put(acc, String.downcase(key), value)
          _ -> acc
        end
      end)

    {status, headers, body}
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))

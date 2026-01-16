# Bootstrap system test environment
Code.require_file("system_tests/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.HTTP1OutboundTest do
  @moduledoc """
  System tests for outbound HTTP/1.1 protocol support.
  Tests HTTP/1.1 connections from proxy to upstream servers (proxy -> upstream).

  Covers both HTTP and HTTPS upstream servers to verify:
  - HTTP upstream: Direct HTTP/1.1 forwarding
  - HTTPS upstream: SSL termination with HTTP/1.1 to upstream

  Run with: elixir system_tests/http1_outbound_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.IntegrationTestHelper
  alias ReactiveProxy.Proxy.Authenticator

  setup_all do
    # Start the resource tracker
    case IntegrationTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Verify services
    {proxy_running, _phoenix_running} = IntegrationTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    Authenticator.init_cache()

    # Ensure HTTP/1.1 only mode for outbound
    tenant = IntegrationTestHelper.get_system_test_tenant()
    {:ok, _updated} = IntegrationTestHelper.update_tenant_outbound_protocol(tenant, :http1)
    Logger.info("Set outbound HTTP/1.1 only mode for tenant #{tenant.id}")

    # Add localhost to SSL skip verification list for TestServer HTTPS tests
    {:ok, _updated} = IntegrationTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
    Logger.info("Added localhost to SSL skip verification hosts for tenant #{tenant.id}")

    on_exit(fn ->
      # Clean up: restore empty skip hosts list
      tenant = IntegrationTestHelper.get_system_test_tenant()
      IntegrationTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      Logger.info("Restored empty SSL skip verification hosts for tenant #{tenant.id}")
    end)

    :ok
  end

  describe "HTTP/1.1 outbound to HTTP upstream" do
    setup do
      # Start TestServer for HTTP upstream
      TestServer.start(scheme: :http)
      tenant = IntegrationTestHelper.get_system_test_tenant()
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
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/test")
        )

      assert response.status == 200

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      # Verify outbound protocol is HTTP/1.1
      assert exchange.protocol_version == "HTTP/1.1"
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
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/echo"),
          method: :post,
          body: test_body,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200
      assert response.body == test_body

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"
      assert exchange.protocol_version == "HTTP/1.1"
    end

    test "forwards headers to upstream", %{tenant: tenant} do
      TestServer.add("/headers",
        via: :get,
        to: fn conn ->
          auth = Plug.Conn.get_req_header(conn, "authorization")
          custom = Plug.Conn.get_req_header(conn, "x-custom")

          response = Jason.encode!(%{
            authorization: List.first(auth),
            custom: List.first(custom)
          })

          Plug.Conn.send_resp(conn, 200, response)
        end
      )

      {response, test_id} =
        IntegrationTestHelper.make_proxy_request(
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

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.protocol_version == "HTTP/1.1"
    end

    test "handles upstream errors gracefully", %{tenant: tenant} do
      TestServer.add("/error",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 500, "Internal Server Error")
        end
      )

      {response, test_id} =
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/error")
        )

      assert response.status == 500

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 500
      assert exchange.protocol_version == "HTTP/1.1"
    end

    test "handles upstream 404 responses", %{tenant: tenant} do
      TestServer.add("/not-found",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 404, "Not Found")
        end
      )

      {response, test_id} =
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/not-found")
        )

      assert response.status == 404

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 404
      assert exchange.protocol_version == "HTTP/1.1"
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
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/large")
        )

      assert response.status == 200
      assert byte_size(response.body) == 100_000

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.protocol_version == "HTTP/1.1"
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
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/chunked")
        )

      assert response.status == 200
      assert response.body == "chunk1chunk2chunk3"

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.protocol_version == "HTTP/1.1"
    end
  end

  describe "HTTP/1.1 outbound to HTTPS upstream" do
    setup do
      # Start TestServer for HTTPS upstream (uses self-signed certs)
      # Using Cowboy for HTTP/1.1 only (no ALPN/HTTP2)
      TestServer.start(scheme: :https)
      tenant = IntegrationTestHelper.get_system_test_tenant()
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
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/secure-test")
        )

      assert response.status == 200
      assert response.body =~ "Secure OK"
      # TestServer with Cowboy uses HTTP/1.1
      assert response.body =~ "HTTP/1.1"

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      # HTTPS CONNECT tunnel records the protocol of the tunneled request
      assert exchange.protocol_version == "HTTP/1.1"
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
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/secure-echo"),
          method: :post,
          body: test_body,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200
      assert response.body == test_body

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"
    end

    test "forwards headers to HTTPS upstream", %{tenant: tenant} do
      TestServer.add("/secure-headers",
        via: :get,
        to: fn conn ->
          auth = Plug.Conn.get_req_header(conn, "authorization")
          custom = Plug.Conn.get_req_header(conn, "x-secure-header")

          response = Jason.encode!(%{
            authorization: List.first(auth),
            secure_header: List.first(custom)
          })

          Plug.Conn.send_resp(conn, 200, response)
        end
      )

      {response, test_id} =
        IntegrationTestHelper.make_proxy_request(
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

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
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
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/secure-error")
        )

      assert response.status == 503

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 503
    end

    test "handles large response from HTTPS upstream", %{tenant: tenant} do
      # Generate a 50KB response
      large_body = String.duplicate("s", 50_000)

      TestServer.add("/secure-large",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, large_body)
        end
      )

      {response, test_id} =
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/secure-large")
        )

      assert response.status == 200
      assert byte_size(response.body) == 50_000

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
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
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/secure-record")
        )

      assert response.status == 200

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.method == "GET"
      assert exchange.status_code == 200
      # URL should show https scheme
      assert exchange.url =~ "https://"
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
exit({:shutdown, min(failures, 1)})

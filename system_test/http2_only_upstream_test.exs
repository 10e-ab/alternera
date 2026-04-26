# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.HTTP2OnlyUpstreamTest do
  @moduledoc """
  System tests for HTTP/2-only upstream servers.

  Tests the proxy's behavior when upstream ONLY supports HTTP/2 (h2c),
  with no HTTP/1.1 fallback available.

  Scenarios:
  1. Proxy with :http2 preference should successfully use h2c
  2. Proxy with :http1 forced should fail gracefully with clear error
  3. Connection pool should not try to reuse HTTP/1.1 connections for h2c-only upstream

  This is the opposite scenario of http1_only_upstream_test.exs (commit 5f21f40).
  That test found a gap where :http2 would unconditionally try h2c on HTTP/1.1-only servers.
  This test ensures the opposite gap doesn't exist: forcing HTTP/1.1 on HTTP/2-only servers.

  Prevents regression of protocol negotiation failures.

  Run with: ./system_test/run_system_test.sh system_test/http2_only_upstream_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  @moduletag :byte_faithful_incompatible
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.{ProtocolAssertion, SystemTestHelper}
  # Helper to read full body in chunks (needed for bodies > default buffer)
  # TestServer's Bandit adapter has some limitations, so we use simple read loop
  defp read_full_body(conn, acc \\ "") do
    case Plug.Conn.read_body(conn, length: 100_000) do
      {:ok, body, _conn} -> acc <> body
      {:more, partial, conn} -> read_full_body(conn, acc <> partial)
    end
  end

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    Authenticator.init_cache()

    :ok
  end

  describe "HTTP/2-only upstream with :http2 preference" do
    setup do
      # Configure TestServer timeout for large payloads (must be set before starting)
      Application.put_env(:test_server, :dispatch_timeout, 120_000)

      # Start TestServer with ONLY HTTP/2 enabled (no HTTP/1.1 fallback)
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: false],
            # Disable HTTP/1.1
            http_2_options: [enabled: true]
            # Only HTTP/2
          ]
        }
      )

      # Give TestServer time to fully start
      Process.sleep(100)

      tenant = SystemTestHelper.get_system_test_tenant()

      # Increase read timeout for large payloads (default is 60s) - must be done FIRST
      SystemTestHelper.update_tenant_via_api(tenant.id, %{read_timeout_ms: 180_000})
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      Logger.info("Set outbound protocol to :http2 for HTTP/2-only upstream test")

      # Give settings cache time to refresh (proxy refreshes every 500ms)
      # Need extra time to ensure both settings propagate - using 2s to be safe
      Process.sleep(2000)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      end)

      %{tenant: tenant}
    end

    test "successfully uses h2c for HTTP/2-only upstream", %{tenant: tenant} do
      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          protocol = Plug.Conn.get_http_protocol(conn)
          Plug.Conn.send_resp(conn, 200, "OK via #{protocol}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test")
        )

      assert response.status == 200,
             "Expected successful h2c negotiation, got #{response.status}"

      assert response.body =~ "HTTP/2",
             "Expected upstream to use HTTP/2, got: #{response.body}"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("""
      ✓ HTTP/2-only upstream test passed:
        Proxy successfully negotiated h2c
        Upstream protocol: #{exchange.protocol_version}
      """)
    end

    @tag timeout: 180_000  # 3 minutes for slow HTTP/2 flow control
    test "handles large request body over h2c", %{tenant: tenant} do
      # 50KB - larger sizes time out waiting for h2c WINDOW_UPDATE from TestServer/Bandit
      large_body = String.duplicate("x", 50_000)

      TestServer.add("/large-post",
        via: :post,
        to: fn conn ->
          # Read body in chunks (large bodies return {:more, ...})
          body = read_full_body(conn)
          size = byte_size(body)
          Plug.Conn.send_resp(conn, 200, "Received #{size} bytes")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/large-post"),
          method: :post,
          body: large_body,
          headers: [{"content-type", "application/octet-stream"}]
        )

      assert response.status == 200
      assert response.body == "Received 50000 bytes"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.request_body_size == 50_000

      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)
    end

    test "handles POST with JSON body", %{tenant: tenant} do
      json_body = Jason.encode!(%{message: "test", data: [1, 2, 3]})

      TestServer.add("/json-post",
        via: :post,
        to: fn conn ->
          # Use large length to work around TestServer Bandit adapter limitation
          {:ok, body, conn} = Plug.Conn.read_body(conn, length: 10_000_000)
          data = Jason.decode!(body)

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(%{received: data}))
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/json-post"),
          method: :post,
          body: json_body,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200

      result = Jason.decode!(response.body)
      assert result["received"]["message"] == "test"
      assert result["received"]["data"] == [1, 2, 3]

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"
    end

    test "handles all HTTP methods", %{tenant: tenant} do
      methods = [
        {:get, "/get", nil, 200},
        {:post, "/post", "body", 200},
        {:put, "/put", "body", 200},
        {:delete, "/delete", nil, 204},
        {:patch, "/patch", "body", 200}
      ]

      for {method, path, body, expected_status} <- methods do
        TestServer.add(path,
          via: method,
          to: fn conn ->
            if method == :delete do
              Plug.Conn.send_resp(conn, 204, "")
            else
              # Use large length to work around TestServer Bandit adapter limitation
              {:ok, req_body, conn} = Plug.Conn.read_body(conn, length: 10_000_000)
              Plug.Conn.send_resp(conn, 200, req_body || "OK")
            end
          end
        )

        {response, test_id} =
          if body do
            SystemTestHelper.make_proxy_request(
              to: TestServer.url(path),
              method: method,
              body: body
            )
          else
            SystemTestHelper.make_proxy_request(
              to: TestServer.url(path),
              method: method
            )
          end

        assert response.status == expected_status,
               "#{method} failed: expected #{expected_status}, got #{response.status}"

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange.method == String.upcase(to_string(method))
      end
    end
  end

  describe "HTTP/2-only upstream with :http1 forced" do
    setup do
      # HTTP/2-only upstream
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: false],
            http_2_options: [enabled: true]
          ]
        }
      )

      # Give TestServer time to fully start
      Process.sleep(100)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      Logger.info("Forced outbound protocol to :http1 for HTTP/2-only upstream")

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "fails gracefully with clear error", %{tenant: tenant} do
      # Note: Not adding route because with :http1 forced and HTTP/2-only upstream,
      # the proxy will return 502 before making a request to TestServer
      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test")
        )

      # Should get 502 Bad Gateway (upstream not reachable via HTTP/1.1)
      assert response.status == 502,
             "Expected 502 for protocol mismatch, got #{response.status}"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 502

      Logger.info("""
      ✓ Protocol mismatch handled correctly:
        Forced HTTP/1.1 to HTTP/2-only upstream → 502 Bad Gateway
      """)
    end

    test "multiple requests all fail with 502", %{tenant: tenant} do
      # Note: Not adding routes because with :http1 forced and HTTP/2-only upstream,
      # all requests will return 502 before reaching TestServer

      # Try multiple times to ensure consistent failure (not intermittent)
      for i <- 1..3 do
        {response, test_id} =
          SystemTestHelper.make_proxy_request(
            to: TestServer.url("/multi-#{i}")
          )

        assert response.status == 502,
               "Attempt #{i}: Expected 502, got #{response.status}"

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange.status_code == 502
      end
    end

    test "POST request also fails with 502", %{tenant: tenant} do
      # Note: Not adding route because with :http1 forced and HTTP/2-only upstream,
      # the proxy will return 502 before making a request to TestServer

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/post-fail"),
          method: :post,
          body: "test body"
        )

      assert response.status == 502

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 502
      assert exchange.method == "POST"
    end
  end

  describe "HTTP/2-only upstream with query parameters and headers" do
    setup do
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: false],
            http_2_options: [enabled: true]
          ]
        }
      )

      # Give TestServer time to fully start
      Process.sleep(100)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      # Give settings cache time to refresh (proxy refreshes every 500ms) - 2s to be safe
      Process.sleep(2000)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      end)

      %{tenant: tenant}
    end

    test "preserves query parameters over h2c", %{tenant: tenant} do
      TestServer.add("/query",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, conn.query_string)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/query?foo=bar&baz=qux")
        )

      assert response.status == 200
      assert response.body =~ "foo=bar"
      assert response.body =~ "baz=qux"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end

    test "forwards custom headers over h2c", %{tenant: tenant} do
      TestServer.add("/headers",
        via: :get,
        to: fn conn ->
          custom = Plug.Conn.get_req_header(conn, "x-custom") |> List.first() || ""
          Plug.Conn.send_resp(conn, 200, custom)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/headers"),
          headers: [{"x-custom", "test-value"}]
        )

      assert response.status == 200
      assert response.body == "test-value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))

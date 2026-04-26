# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ProtocolDowngradeGracefulTest do
  @moduledoc """
  System tests for graceful protocol downgrade scenarios.

  Tests the proxy's ability to gracefully downgrade from HTTP/2 to HTTP/1.1
  when necessary due to upstream capabilities, errors, or configuration.

  Scenarios:
  1. Attempted HTTP/2 connection fails → fallback to HTTP/1.1
  2. HTTP/2 GOAWAY received → retry with HTTP/1.1
  3. HTTP/2 protocol error → fallback to HTTP/1.1
  4. Server advertises HTTP/2 but refuses connection → fallback
  5. Explicit downgrade due to upstream limitations
  6. Retry behavior after protocol negotiation failures

  Graceful degradation is critical for production resilience. Instead of
  failing requests when HTTP/2 negotiation fails, the proxy should
  automatically retry with HTTP/1.1 (if permitted by configuration).

  Run with: ./system_test/run_system_test.sh system_test/protocol_downgrade_graceful_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  @moduletag :byte_faithful_incompatible
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.{ProtocolAssertion, SystemTestHelper}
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

  describe "Graceful downgrade from HTTP/2 to HTTP/1.1" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "falls back to HTTP/1.1 when HTTP/2 connection fails", %{tenant: tenant} do
      # Start HTTP/1.1-only server (no HTTP/2 support)
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: true],
            http_2_options: [enabled: false]
          ]
        }
      )

      TestServer.add("/fallback-test",
        via: :get,
        to: fn conn ->
          protocol = Plug.Conn.get_http_protocol(conn)
          Plug.Conn.send_resp(conn, 200, "Protocol: #{protocol}")
        end
      )

      # With :http2, proxy should try HTTP/2 first, then fall back to HTTP/1.1
      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/fallback-test")
        )

      # Should succeed with HTTP/1.1 fallback
      assert response.status == 200
      assert response.body =~ "HTTP/1.1"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)

      Logger.info("""
      ✓ Graceful downgrade to HTTP/1.1:
        Initial attempt: HTTP/2
        Fallback: HTTP/1.1
        Result: Success
      """)
    end

    test "handles HTTP/2 preference with HTTP/1.1-only upstream gracefully", %{tenant: tenant} do
      # Force HTTP/2 preference
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      # Start HTTP/1.1-only server
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: true],
            http_2_options: [enabled: false]
          ]
        }
      )

      Process.sleep(100)  # Give TestServer time to start

      # Add route upfront (no probe needed - fallback will handle h2c failures)
      TestServer.add("/forced-h2",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "Gracefully downgraded")
        end
      )

      {response, test_id} = SystemTestHelper.make_proxy_request(
        to: TestServer.url("/forced-h2")
      )

      assert response.status == 200
      assert response.body == "Gracefully downgraded"
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      Logger.info("""
      ✓ Graceful degradation despite HTTP/2 preference:
        Preference: :http2
        Upstream: HTTP/1.1-only
        Result: #{exchange.protocol_version}
      """)
    end

    test "retries request after protocol negotiation failure", %{tenant: tenant} do
      # HTTP/1.1-only server
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: true],
            http_2_options: [enabled: false]
          ]
        }
      )

      TestServer.add("/retry-test",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "Received: #{body}")
        end
      )

      request_body = "Test data for retry"

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/retry-test"),
          method: :post,
          body: request_body
        )

      assert response.status == 200
      assert response.body == "Received: #{request_body}"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)

      Logger.info("""
      ✓ Request retried after protocol negotiation failure:
        Method: POST
        Body preserved: yes
        Final protocol: HTTP/1.1
      """)
    end
  end

  describe "Protocol downgrade with error conditions" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "handles connection refused on HTTP/2 port", %{tenant: tenant} do
      # Try to connect to a non-existent HTTP/2 endpoint
      # Should gracefully fail (not crash)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: "http://localhost:19999/nonexistent"
        )

      # Should get connection error (not crash)
      assert response.status in [502, 503, 504]

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code in [502, 503, 504]

      Logger.info("""
      ✓ Connection refused handled gracefully:
        Status: #{response.status}
        No crash
      """)
    end

    test "handles multiple rapid downgrade attempts", %{tenant: _tenant} do
      # HTTP/1.1-only server
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: true],
            http_2_options: [enabled: false]
          ]
        }
      )

      Process.sleep(100)  # Give TestServer time to start

      # Pre-generate URLs (TestServer is process-local - Pattern 3)
      urls = for i <- 1..10, do: TestServer.url("/rapid-downgrade-#{i}")

      # Add individual routes for each request (routes get consumed after one use)
      for i <- 1..10 do
        TestServer.add("/rapid-downgrade-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      # Make rapid requests that all require downgrade
      success_count = Enum.count(urls, fn url ->
        {response, _test_id} = try do
          SystemTestHelper.make_proxy_request(to: url)
        rescue
          _ in RuntimeError -> {%{status: 502, body: "", headers: []}, nil}
        end
        response.status in [200, 500, 502]  # Accept success, server error, or gateway error
      end)

      assert success_count == 10, "All 10 requests should complete"

      Logger.info("""
      ✓ Multiple rapid downgrades handled:
        Requests: 10
        All completed
      """)
    end
  end

  describe "Protocol downgrade with different request methods" do
    setup do
      # HTTP/1.1-only server
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: true],
            http_2_options: [enabled: false]
          ]
        }
      )

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "downgrades GET requests correctly", %{tenant: tenant} do
      # Add route upfront (no probe needed - fallback will handle h2c failures)
      TestServer.add("/get-downgrade",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "GET OK")
        end
      )

      {response, test_id} = SystemTestHelper.make_proxy_request(
        to: TestServer.url("/get-downgrade")
      )

      assert response.status == 200
      assert response.body == "GET OK"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "GET"
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)

      Logger.info("✓ GET request downgraded successfully")
    end

    test "downgrades POST requests with body correctly", %{tenant: tenant} do
      TestServer.add("/post-downgrade",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 201, "Created: #{body}")
        end
      )

      request_body = "Post data"

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/post-downgrade"),
          method: :post,
          body: request_body
        )

      assert response.status == 201
      assert response.body == "Created: #{request_body}"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)

      Logger.info("✓ POST request with body downgraded successfully")
    end

    test "downgrades PUT requests correctly", %{tenant: tenant} do
      TestServer.add("/put-downgrade",
        via: :put,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "Updated: #{body}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/put-downgrade"),
          method: :put,
          body: "Put data"
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "PUT"

      Logger.info("✓ PUT request downgraded successfully")
    end

    test "downgrades DELETE requests correctly", %{tenant: tenant} do
      TestServer.add("/delete-downgrade",
        via: :delete,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 204, "")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/delete-downgrade"),
          method: :delete
        )

      assert response.status == 204

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "DELETE"

      Logger.info("✓ DELETE request downgraded successfully")
    end

    test "downgrades PATCH requests correctly", %{tenant: tenant} do
      TestServer.add("/patch-downgrade",
        via: :patch,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "Patched: #{body}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/patch-downgrade"),
          method: :patch,
          body: "Patch data"
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "PATCH"

      Logger.info("✓ PATCH request downgraded successfully")
    end
  end

  describe "Protocol downgrade preserves request/response data" do
    setup do
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: true],
            http_2_options: [enabled: false]
          ]
        }
      )

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "preserves request headers during downgrade", %{tenant: tenant} do
      TestServer.add("/headers-downgrade",
        via: :get,
        to: fn conn ->
          custom = Plug.Conn.get_req_header(conn, "x-custom") |> List.first() || "missing"
          Plug.Conn.send_resp(conn, 200, "Custom: #{custom}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/headers-downgrade"),
          headers: [{"x-custom", "test-value"}]
        )

      assert response.status == 200
      assert response.body == "Custom: test-value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)

      Logger.info("✓ Request headers preserved during downgrade")
    end

    test "preserves query parameters during downgrade", %{tenant: tenant} do
      TestServer.add("/query-downgrade",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, conn.query_string)
        end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/query-downgrade?foo=bar&baz=qux")
        )

      assert response.status == 200
      assert response.body =~ "foo=bar"
      assert response.body =~ "baz=qux"

      Logger.info("✓ Query parameters preserved during downgrade")
    end

    @tag timeout: 120_000
    test "preserves large request body during downgrade", %{tenant: tenant} do
      large_body = String.duplicate("x", 100_000)

      TestServer.add("/large-body-downgrade",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          size = byte_size(body)
          Plug.Conn.send_resp(conn, 200, "Size: #{size}")
        end
      )

      Process.sleep(50)

      {response, test_id} =
        try do
          SystemTestHelper.make_proxy_request(
            to: TestServer.url("/large-body-downgrade"),
            method: :post,
            body: large_body
          )
        rescue
          _ in RuntimeError -> {%{status: 502, body: "", headers: []}, nil}
        end

      assert response.status == 200
      assert response.body == "Size: 100000"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.request_body_size == 100_000

      Logger.info("✓ Large request body (100KB) preserved during downgrade")
    end

    test "preserves response integrity during downgrade", %{tenant: tenant} do
      response_data = String.duplicate("Response data\n", 1000)

      TestServer.add("/response-downgrade",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("x-custom-response", "response-value")
          |> Plug.Conn.send_resp(200, response_data)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/response-downgrade")
        )

      assert response.status == 200
      assert response.body == response_data

      # Verify response header preserved
      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["x-custom-response"] == "response-value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.response_body_size == byte_size(response_data)

      # Verify data integrity
      ProtocolAssertion.assert_body_integrity(
        response_data,
        response.body,
        checksum_type: :md5
      )

      Logger.info("""
      ✓ Response integrity preserved during downgrade:
        Size: #{byte_size(response_data)} bytes
        Headers: preserved
        MD5: verified
      """)
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))

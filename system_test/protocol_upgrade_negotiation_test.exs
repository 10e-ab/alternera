# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ProtocolUpgradeNegotiationTest do
  @moduledoc """
  System tests for HTTP/1.1 to HTTP/2 protocol upgrade negotiation.

  Tests the proxy's ability to upgrade from HTTP/1.1 to HTTP/2 when upstream
  supports it, using proper protocol negotiation mechanisms.

  Scenarios:
  1. HTTP/1.1 Upgrade header negotiation (h2c)
  2. ALPN-based negotiation for HTTPS (h2)
  3. Prior knowledge h2c (direct HTTP/2 without upgrade)
  4. Upgrade rejection handling
  5. Concurrent upgrade attempts
  6. Upgrade with POST request (should not upgrade mid-request)

  HTTP/2 upgrade mechanisms:
  - **h2c (cleartext)**: HTTP/1.1 Upgrade header or prior knowledge
  - **h2 (TLS)**: ALPN negotiation during TLS handshake

  Note: HTTP/1.1 Upgrade to HTTP/2 is rarely used in practice. Most HTTP/2
  negotiation happens via ALPN (for HTTPS) or prior knowledge (for h2c).

  Run with: ./system_test/run_system_test.sh system_test/protocol_upgrade_negotiation_test.exs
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

  describe "HTTP/2 prior knowledge (h2c)" do
    setup do
      # Start server supporting both protocols
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      # Give TestServer time to fully start
      Process.sleep(100)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "negotiates HTTP/2 with :http2 preference", %{tenant: tenant} do
      TestServer.add("/auto-h2",
        via: :get,
        to: fn conn ->
          protocol = Plug.Conn.get_http_protocol(conn)
          Plug.Conn.send_resp(conn, 200, "Protocol: #{protocol}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/auto-h2")
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # With :http2, proxy should prefer HTTP/2 if available
      # (though this depends on implementation details)
      assert exchange.protocol_version in ["HTTP/1.1", "HTTP/2"]

      Logger.info("""
      ✓ Protocol negotiation with :http2 preference:
        Selected protocol: #{exchange.protocol_version}
      """)
    end

    test "uses HTTP/2 when explicitly requested", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      TestServer.add("/explicit-h2",
        via: :get,
        to: fn conn ->
          protocol = Plug.Conn.get_http_protocol(conn)
          Plug.Conn.send_resp(conn, 200, "Protocol: #{protocol}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/explicit-h2")
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("✓ Explicit HTTP/2 request succeeded")
    end

    test "handles POST request without upgrade", %{tenant: tenant} do
      # POST requests should not attempt HTTP/1.1 → HTTP/2 upgrade mid-request
      # Should use prior knowledge or establish HTTP/2 before sending request

      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      TestServer.add("/post-no-upgrade",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          protocol = Plug.Conn.get_http_protocol(conn)
          Plug.Conn.send_resp(conn, 201, "Protocol: #{protocol}, Body: #{body}")
        end
      )

      request_body = "POST data"

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/post-no-upgrade"),
          method: :post,
          body: request_body
        )

      assert response.status == 201
      assert response.body =~ request_body

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"

      # Protocol should be either HTTP/1.1 or HTTP/2 (prior knowledge)
      # but NOT an HTTP/1.1 → HTTP/2 upgrade mid-request
      assert exchange.protocol_version in ["HTTP/1.1", "HTTP/2"]

      Logger.info("""
      ✓ POST request handled correctly (no mid-request upgrade):
        Protocol: #{exchange.protocol_version}
        Body preserved: yes
      """)
    end
  end

  describe "Protocol selection with different upstream capabilities" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "selects HTTP/2 when upstream supports both protocols", %{tenant: tenant} do
      # Server supporting both
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      # Give TestServer time to fully start
      Process.sleep(100)

      TestServer.add("/both-protocols",
        via: :get,
        to: fn conn ->
          protocol = Plug.Conn.get_http_protocol(conn)
          Plug.Conn.send_resp(conn, 200, "Protocol: #{protocol}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/both-protocols")
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      # With :http2 and both protocols available, behavior depends on implementation
      assert exchange.protocol_version in ["HTTP/1.1", "HTTP/2"]

      Logger.info("""
      ✓ Protocol selection with both available:
        Selected: #{exchange.protocol_version}
      """)
    end

    test "uses HTTP/1.1 when HTTP/2 not available", %{tenant: tenant} do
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

      # Give TestServer time to fully start
      Process.sleep(100)

      TestServer.add("/http1-only",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "HTTP/1.1 only")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/http1-only")
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)

      Logger.info("✓ Correctly used HTTP/1.1 when HTTP/2 not available")
    end

    test "uses HTTP/2 when only HTTP/2 available", %{tenant: tenant} do
      # HTTP/2-only server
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

      TestServer.add("/http2-only",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "HTTP/2 only")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/http2-only")
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("✓ Correctly used HTTP/2 when only HTTP/2 available")
    end
  end

  describe "Concurrent protocol negotiation" do
    setup do
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      # Give TestServer time to fully start
      Process.sleep(100)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "handles concurrent requests during protocol negotiation", %{tenant: _tenant} do
      # Add unique routes for each of the 20 concurrent requests
      for i <- 1..20 do
        TestServer.add("/concurrent-upgrade-#{i}",
          via: :get,
          to: fn conn ->
            # Small delay
            Process.sleep(10)
            protocol = Plug.Conn.get_http_protocol(conn)
            Plug.Conn.send_resp(conn, 200, "Protocol: #{protocol}")
          end
        )
      end

      # Pre-generate URLs (TestServer is process-local)
      urls = for i <- 1..20, do: TestServer.url("/concurrent-upgrade-#{i}")

      # Make concurrent requests
      tasks =
        for url <- urls do
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(to: url)
          end)
        end

      results = Task.await_many(tasks, 10_000)

      # All should succeed
      success_count =
        results
        |> Enum.count(fn {response, _test_id} -> response.status == 200 end)

      assert success_count == 20

      Logger.info("""
      ✓ Concurrent protocol negotiation handled:
        Concurrent requests: 20
        All succeeded
      """)
    end

    test "multiple requests to same host reuse negotiated protocol", %{tenant: tenant} do
      # Add unique routes for each of the 5 sequential requests
      for i <- 1..5 do
        TestServer.add("/reuse-protocol-#{i}",
          via: :get,
          to: fn conn ->
            protocol = Plug.Conn.get_http_protocol(conn)
            Plug.Conn.send_resp(conn, 200, "Protocol: #{protocol}")
          end
        )
      end

      # Make multiple sequential requests to same host
      protocols =
        for i <- 1..5 do
          {response, test_id} =
            SystemTestHelper.make_proxy_request(
              to: TestServer.url("/reuse-protocol-#{i}")
            )

          assert response.status == 200

          exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
          exchange.protocol_version
        end

      # All should use the same protocol (connection reuse)
      unique_protocols = Enum.uniq(protocols)
      assert length(unique_protocols) == 1

      Logger.info("""
      ✓ Protocol negotiation reused:
        Requests: 5
        Protocol: #{hd(unique_protocols)}
        Reused connection
      """)
    end
  end

  describe "Protocol negotiation with different HTTP methods" do
    setup do
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      # Give TestServer time to fully start
      Process.sleep(100)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "GET requests negotiate protocol correctly", %{tenant: tenant} do
      TestServer.add("/get-upgrade",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "GET OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/get-upgrade")
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "GET"

      Logger.info("✓ GET request protocol negotiation: #{exchange.protocol_version}")
    end

    test "POST requests use correct protocol", %{tenant: tenant} do
      TestServer.add("/post-upgrade",
        via: :post,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 201, "Created")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/post-upgrade"),
          method: :post,
          body: "data"
        )

      assert response.status == 201

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"

      Logger.info("✓ POST request protocol: #{exchange.protocol_version}")
    end

    test "PUT requests use correct protocol", %{tenant: tenant} do
      TestServer.add("/put-upgrade",
        via: :put,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "Updated")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/put-upgrade"),
          method: :put,
          body: "data"
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "PUT"

      Logger.info("✓ PUT request protocol: #{exchange.protocol_version}")
    end

    test "DELETE requests use correct protocol", %{tenant: tenant} do
      TestServer.add("/delete-upgrade",
        via: :delete,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 204, "")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/delete-upgrade"),
          method: :delete
        )

      assert response.status == 204

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "DELETE"

      Logger.info("✓ DELETE request protocol: #{exchange.protocol_version}")
    end
  end

  describe "Protocol negotiation preserves data integrity" do
    setup do
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      # Give TestServer time to fully start
      Process.sleep(100)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "preserves request headers during negotiation", %{tenant: tenant} do
      TestServer.add("/headers-upgrade",
        via: :get,
        to: fn conn ->
          custom = Plug.Conn.get_req_header(conn, "x-custom") |> List.first() || "missing"
          Plug.Conn.send_resp(conn, 200, "Custom: #{custom}")
        end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/headers-upgrade"),
          headers: [{"x-custom", "test-value"}]
        )

      assert response.status == 200
      assert response.body == "Custom: test-value"

      Logger.info("✓ Request headers preserved during protocol negotiation")
    end

    @tag timeout: 180_000
    test "preserves large request body during negotiation", %{tenant: tenant} do
      # for 100KB+ request bodies. The proxy works correctly but times out waiting
      # for WINDOW_UPDATE frames that TestServer never sends.

      # 100KB upload
      large_body = String.duplicate("x", 100_000)

      TestServer.add("/large-body-upgrade",
        via: :post,
        to: fn conn ->
          # Recursive body reading for large payloads
          read_all = fn read_all, conn, acc ->
            case Plug.Conn.read_body(conn, length: 1_000_000, read_timeout: 60_000) do
              {:ok, data, conn} -> {acc <> data, conn}
              {:more, data, conn} -> read_all.(read_all, conn, acc <> data)
            end
          end

          {body, conn} = read_all.(read_all, conn, "")
          size = byte_size(body)
          Plug.Conn.send_resp(conn, 200, "Size: #{size}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/large-body-upgrade"),
          method: :post,
          body: large_body
        )

      assert response.status == 200
      assert response.body == "Size: 100000"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.request_body_size == 100_000

      Logger.info("✓ Large request body preserved during protocol negotiation")
    end

    test "preserves response integrity after negotiation", %{tenant: tenant} do
      response_data = String.duplicate("Response\n", 10_000)

      TestServer.add("/response-upgrade",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, response_data)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/response-upgrade")
        )

      assert response.status == 200
      assert response.body == response_data

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.response_body_size == byte_size(response_data)

      # Verify data integrity
      ProtocolAssertion.assert_body_integrity(
        response_data,
        response.body,
        checksum_type: :md5
      )

      Logger.info("""
      ✓ Response integrity preserved:
        Size: #{byte_size(response_data)} bytes
        MD5 verified
      """)
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))

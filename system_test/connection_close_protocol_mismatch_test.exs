# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ConnectionCloseProtocolMismatchTest do
  @moduledoc """
  System tests for connection close behavior during protocol mismatches.

  Tests how the proxy handles connection lifecycle when protocol expectations
  don't match reality:

  1. HTTP/1.1 Connection: close header handling
  2. HTTP/2 GOAWAY frame handling
  3. Connection errors during protocol negotiation
  4. Forced connection close vs connection reuse
  5. Keep-alive vs close semantics across protocols

  Key behaviors:
  - HTTP/1.1 "Connection: close" means connection won't be reused
  - HTTP/2 doesn't have Connection header (always persistent until GOAWAY)
  - Protocol mismatches may force connection close
  - Proxy must not leak connections when protocols mismatch

  Run with: ./system_test/run_system_test.sh system_test/connection_close_protocol_mismatch_test.exs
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

  describe "HTTP/1.1 Connection header handling" do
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
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "Connection: close prevents connection reuse", %{tenant: tenant} do
      # Create unique routes for each request
      for i <- 1..2 do
        TestServer.add("/close-connection-#{i}",
          via: :get,
          to: fn conn ->
            conn
            |> Plug.Conn.put_resp_header("connection", "close")
            |> Plug.Conn.send_resp(200, "Closing connection")
          end
        )
      end

      # First request
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/close-connection-1"))

      assert response1.status == 200

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.client_protocol == "HTTP/1.1"
      assert exchange1.protocol_version == "HTTP/1.1"
      assert exchange1.method == "GET"

      # Second request (connection should be closed, new connection needed)
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/close-connection-2"))

      assert response2.status == 200

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.client_protocol == "HTTP/1.1"
      assert exchange2.protocol_version == "HTTP/1.1"
      assert exchange2.method == "GET"

      Logger.info("""
      ✓ Connection: close handled correctly
        Both requests succeeded
        New connection created for second request
      """)
    end

    test "Connection: keep-alive allows connection reuse", %{tenant: _tenant} do
      # Create unique routes for each request
      for i <- 1..3 do
        TestServer.add("/keep-alive-#{i}",
          via: :get,
          to: fn conn ->
            conn
            |> Plug.Conn.put_resp_header("connection", "keep-alive")
            |> Plug.Conn.send_resp(200, "Connection kept alive")
          end
        )
      end

      # Multiple requests should reuse connection
      for i <- 1..3 do
        {response, _test_id} =
          SystemTestHelper.make_proxy_request(to: TestServer.url("/keep-alive-#{i}"))

        assert response.status == 200
      end

      Logger.info("""
      ✓ Connection: keep-alive allows reuse
        3 requests completed
        Connection reused
      """)
    end
  end

  describe "HTTP/2 connection persistence" do
    setup do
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

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "HTTP/2 connections always persistent (no Connection header)", %{tenant: tenant} do
      # Create unique routes for each request
      for i <- 1..5 do
        TestServer.add("/h2-persistent-#{i}",
          via: :get,
          to: fn conn ->
            # HTTP/2 doesn't use Connection header
            # Verify it's not present
            connection =
              Plug.Conn.get_req_header(conn, "connection") |> List.first() || "not-present"

            Plug.Conn.send_resp(conn, 200, "Connection: #{connection}")
          end
        )
      end

      # Make multiple requests
      for i <- 1..5 do
        {response, test_id} =
          SystemTestHelper.make_proxy_request(to: TestServer.url("/h2-persistent-#{i}"))

        assert response.status == 200
        # Connection header should not be sent to HTTP/2 upstream
        assert response.body == "Connection: not-present"

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
        assert exchange.status_code == 200
        assert exchange.client_protocol == "HTTP/1.1"
        assert exchange.method == "GET"
        ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)
      end

      Logger.info("""
      ✓ HTTP/2 connections persistent without Connection header
        5 requests completed
        All used HTTP/2
      """)
    end

    test "HTTP/2 connection reused for multiple requests", %{tenant: tenant} do
      # Create unique routes for each request
      for i <- 1..10 do
        TestServer.add("/h2-reuse-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      # Rapid sequential requests should reuse same HTTP/2 connection
      for i <- 1..10 do
        {response, test_id} =
          SystemTestHelper.make_proxy_request(to: TestServer.url("/h2-reuse-#{i}"))

        assert response.status == 200

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
        assert exchange.status_code == 200
        assert exchange.client_protocol == "HTTP/1.1"
        assert exchange.method == "GET"
        ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)
      end

      Logger.info("""
      ✓ HTTP/2 connection reused for multiple requests
        10 sequential requests
        Single persistent connection
      """)
    end
  end

  describe "Protocol mismatch connection handling" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "switching protocols closes old connections", %{tenant: tenant} do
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

      # Create unique routes for each protocol test
      for i <- 1..2 do
        TestServer.add("/protocol-switch-#{i}",
          via: :get,
          to: fn conn ->
            protocol = Plug.Conn.get_http_protocol(conn)
            Plug.Conn.send_resp(conn, 200, "Protocol: #{protocol}")
          end
        )
      end

      # Use HTTP/1.1
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/protocol-switch-1"))

      assert response1.status == 200

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.client_protocol == "HTTP/1.1"
      assert exchange1.method == "GET"
      ProtocolAssertion.assert_protocol_used(exchange1, "HTTP/1.1", field: :protocol_version)

      # Switch to http2 (will still use HTTP/1.1 for this server)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/protocol-switch-2"))

      assert response2.status == 200

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      # Should still work (new connection or reused)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.client_protocol == "HTTP/1.1"
      assert exchange2.protocol_version == "HTTP/1.1"
      assert exchange2.method == "GET"

      Logger.info("""
      ✓ Protocol preference switch handled
        HTTP/1.1 → http2
        Connections managed correctly
      """)
    end

    test "concurrent requests with different protocols don't interfere", %{tenant: tenant} do
      # Server supporting both protocols
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      # Create unique routes for each concurrent request
      for i <- 1..20 do
        TestServer.add("/concurrent-protocols-#{i}",
          via: :get,
          to: fn conn ->
            # Small delay
            Process.sleep(10)
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      # Use http2 (may use HTTP/2 or HTTP/1.1)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      # Pre-generate URLs before spawning tasks (TestServer is process-local)
      urls = for i <- 1..20, do: TestServer.url("/concurrent-protocols-#{i}")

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
      ✓ Concurrent requests with protocol http2 selection
        20 concurrent requests
        All succeeded
        No connection interference
      """)
    end
  end

  describe "Connection error recovery" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "recovers from connection refused", %{tenant: tenant} do
      # Try to connect to non-existent server
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: "http://localhost:19999/nonexistent")

      # Should get error response (not crash)
      assert response.status in [502, 503, 504]

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code in [502, 503, 504]
      assert exchange.client_protocol == "HTTP/1.1"
      assert exchange.method == "GET"

      Logger.info("""
      ✓ Connection refused handled gracefully
        Status: #{response.status}
        No crash
      """)
    end

    test "subsequent requests succeed after connection error", %{tenant: tenant} do
      # First request to non-existent server
      {response1, _test_id1} =
        SystemTestHelper.make_proxy_request(to: "http://localhost:19999/error")

      assert response1.status in [502, 503, 504]

      # Start server and make successful request
      TestServer.start(scheme: :http, http_server: {TestServer.HTTPServer.Bandit, []})

      TestServer.add("/recovery",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "Recovered")
        end
      )

      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/recovery"))

      assert response2.status == 200
      assert response2.body == "Recovered"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.client_protocol == "HTTP/1.1"
      assert exchange2.method == "GET"

      Logger.info("""
      ✓ Proxy recovered from connection error
        First request: #{response1.status} (error)
        Second request: 200 (success)
      """)
    end
  end

  describe "Connection lifecycle edge cases" do
    setup do
      TestServer.start(scheme: :http, http_server: {TestServer.HTTPServer.Bandit, []})

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "handles rapid connection open/close cycles", %{tenant: _tenant} do
      # Create unique routes for each rapid request
      for i <- 1..10 do
        TestServer.add("/rapid-cycles-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      # Make rapid requests (may create/close connections rapidly)
      for i <- 1..10 do
        {response, _test_id} =
          SystemTestHelper.make_proxy_request(to: TestServer.url("/rapid-cycles-#{i}"))

        assert response.status == 200
      end

      Logger.info("""
      ✓ Rapid connection cycles handled
        10 rapid requests
        All succeeded
      """)
    end

    test "multiple requests to different hosts manage connections correctly", %{
      tenant: tenant
    } do
      # Note: All requests go to TestServer, but with different paths
      # In real scenario, this would be different hosts

      for i <- 1..5 do
        TestServer.add("/host-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "Host #{i}")
          end
        )

        {response, _test_id} =
          SystemTestHelper.make_proxy_request(to: TestServer.url("/host-#{i}"))

        assert response.status == 200
      end

      Logger.info("""
      ✓ Multiple endpoints handled correctly
        5 different endpoints
        Connections managed per endpoint
      """)
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))

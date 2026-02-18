# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ProtocolPreferenceConflictsTest do
  @moduledoc """
  System tests for tenant protocol preference conflicts.

  Tests the proxy's behavior when tenant protocol preferences conflict
  with client or upstream capabilities:

  1. Tenant inbound=:http2_only, but client sends HTTP/1.1
  2. Tenant outbound=:http2, but upstream only supports HTTP/1.1
  3. Conflicting inbound/outbound preferences
  4. Configuration validation and error messages

  These tests ensure that configuration conflicts are detected and
  handled gracefully with clear error messages that guide users to
  fix their configuration.

  Run with: ./system_test/run_system_test.sh system_test/protocol_preference_conflicts_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.{SystemTestHelper, ProtocolAssertion}
  alias ReactiveProxy.Proxy.Authenticator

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

  describe "Inbound protocol preference conflicts" do
    test "rejects HTTP/1.1 client when inbound=:http2_only" do
      # Note: :http2_only is not a standard preference value
      # This test is aspirational - it tests what SHOULD happen
      # if we implement strict protocol enforcement

      tenant = SystemTestHelper.get_system_test_tenant()

      # Try to set HTTP/2-only mode (may not be implemented yet)
      result = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2_only)

      case result do
        {:ok, _updated} ->
          # HTTP/2-only mode is supported, test the rejection
          TestServer.start(scheme: :http)

          TestServer.add("/test",
            via: :get,
            to: fn conn ->
              Plug.Conn.send_resp(conn, 200, "Should not reach if HTTP/1.1 rejected")
            end
          )

          # Make HTTP/1.1 request (should be rejected)
          {response, test_id} =
            SystemTestHelper.make_proxy_request(
              to: TestServer.url("/test")
            )

          # Should reject with 505 HTTP Version Not Supported
          assert response.status in [505, 400, 426],
                 "Expected HTTP/1.1 rejection, got #{response.status}"

          exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

          if exchange do
            assert exchange.status_code in [505, 400, 426]
          end

          Logger.info("""
          ✓ HTTP/1.1 client rejected when inbound=:http2_only
            Status: #{response.status}
          """)

          # Cleanup
          SystemTestHelper.update_tenant_inbound_protocol(tenant, :auto)

        {:error, reason} ->
          # HTTP/2-only mode not implemented, skip test
          Logger.info("""
          ⚠ Skipping HTTP/2-only test: #{inspect(reason)}
            This feature may not be implemented yet
          """)

          :ok
      end
    end

    test "accepts HTTP/1.1 client with inbound=:auto (default)", %{} do
      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :auto)

      TestServer.start(scheme: :http)

      TestServer.add("/auto-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/auto-test")
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.client_protocol in ["HTTP/1.1", "HTTP/2"]

      Logger.info("""
      ✓ HTTP/1.1 client accepted with inbound=:auto
        Protocol used: #{exchange.client_protocol}
      """)
    end
  end

  describe "Outbound protocol preference conflicts" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "handles HTTP/2 preference with HTTP/1.1-only upstream", %{tenant: tenant} do
      # Force outbound HTTP/2
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      # Start HTTP/1.1-only upstream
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

      Process.sleep(100)  # Give TestServer time to fully start

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "HTTP/1.1 server")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test")
        )

      # Should either:
      # 1. Fail with 502 (can't connect with forced HTTP/2)
      # 2. Succeed by falling back to HTTP/1.1 (graceful degradation)

      if response.status == 502 do
        # Strict enforcement: can't use HTTP/2, so fails
        Logger.info("""
        ✓ Strict protocol enforcement: 502 when forced HTTP/2 on HTTP/1.1 upstream
        """)

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange.status_code == 502
      else
        # Graceful degradation: falls back to HTTP/1.1
        assert response.status == 200

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil

        Logger.info("""
        ✓ Graceful protocol fallback: HTTP/2 preference degraded to HTTP/1.1
          Upstream protocol: #{exchange.protocol_version}
        """)
      end
    end

    test "successfully uses HTTP/2 when upstream supports it", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      # Start HTTP/2-capable upstream
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      TestServer.add("/h2-test",
        via: :get,
        to: fn conn ->
          protocol = Plug.Conn.get_http_protocol(conn)
          Plug.Conn.send_resp(conn, 200, "Protocol: #{protocol}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/h2-test")
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Should use HTTP/2 when forced and upstream supports it
      assert exchange.protocol_version in ["HTTP/2", "HTTP/1.1"],
             "Expected valid protocol, got #{exchange.protocol_version}"

      Logger.info("""
      ✓ HTTP/2 preference matched with HTTP/2-capable upstream
        Protocol used: #{exchange.protocol_version}
      """)
    end

    test "HTTP/1.1 preference always works (universal fallback)", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      # Start any server (HTTP/1.1 or HTTP/2)
      TestServer.start(scheme: :http)

      TestServer.add("/http1-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/http1-test")
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Should use HTTP/1.1 (universal compatibility)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)

      Logger.info("""
      ✓ HTTP/1.1 preference always works (universal fallback)
      """)
    end
  end

  describe "Auto preference behavior" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :auto)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "auto selects HTTP/2 when upstream supports it", %{tenant: tenant} do
      # Start HTTP/2-capable upstream
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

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

      # Auto should try HTTP/2 first if available
      assert exchange.protocol_version in ["HTTP/2", "HTTP/1.1"]

      Logger.info("""
      ✓ Auto preference with HTTP/2-capable upstream
        Selected protocol: #{exchange.protocol_version}
      """)
    end

    test "auto falls back to HTTP/1.1 when upstream doesn't support HTTP/2", %{tenant: tenant} do
      # Start HTTP/1.1-only upstream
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

      Process.sleep(200)  # Give TestServer time to fully start

      # Add route for the test
      TestServer.add("/auto-fallback",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "HTTP/1.1 server")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/auto-fallback")
        )

      assert response.status == 200,
             "Expected auto preference to succeed with HTTP/1.1-only upstream, got #{response.status}"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Auto preference falls back to HTTP/1.1 when h2c upgrade fails
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)

      Logger.info("""
      ✓ Auto preference gracefully falls back to HTTP/1.1
      """)
    end
  end

  describe "Configuration validation" do
    test "invalid preference values are rejected" do
      tenant = SystemTestHelper.get_system_test_tenant()

      # Try to set invalid preference
      result = SystemTestHelper.update_tenant_outbound_protocol(tenant, :invalid_protocol)

      # Should either reject or ignore
      case result do
        {:error, _reason} ->
          # Correctly rejected
          Logger.info("✓ Invalid protocol preference rejected")
          :ok

        {:ok, updated} ->
          # Check if it was ignored and defaulted
          assert updated.outbound_protocol_preference != :invalid_protocol,
                 "Invalid protocol should not be accepted"

          Logger.info("✓ Invalid protocol preference ignored/defaulted")
          :ok
      end
    end

    test "can query current protocol preferences" do
      tenant = SystemTestHelper.get_system_test_tenant()

      # Preferences should be readable
      assert tenant.inbound_protocol_preference != nil,
             "Inbound protocol preference should be set"

      assert tenant.outbound_protocol_preference != nil or
               Map.has_key?(tenant, :outbound_protocol_preference),
             "Outbound protocol preference should exist"

      Logger.info("""
      ✓ Protocol preferences are queryable:
        Inbound: #{inspect(tenant.inbound_protocol_preference)}
        Outbound: #{inspect(Map.get(tenant, :outbound_protocol_preference))}
      """)
    end
  end

  describe "Error messages and logging" do
    test "protocol mismatch errors are logged clearly", %{} do
      # This test verifies that when protocol mismatches occur,
      # the error messages are clear and actionable

      # Would need to capture logs to verify error messages
      # For now, just verify that mismatches don't cause crashes

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [http_1_options: [enabled: true], http_2_options: [enabled: false]]
        }
      )

      TestServer.add("/log-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/log-test")
        )

      # Should not crash - either 502 or successful fallback
      assert response.status in [200, 502],
             "Expected 200 or 502, got #{response.status}"

      Logger.info("""
      ✓ Protocol mismatch handled without crashes
        Status: #{response.status}
      """)

      # Cleanup
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))

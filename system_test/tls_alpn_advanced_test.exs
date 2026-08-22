# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")
Code.require_file("system_test/support/alpn_simulator.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.TlsAlpnAdvancedTest do
  @moduledoc """
  Advanced system tests for TLS and ALPN negotiation scenarios.

  Builds on alpn_mismatch_test.exs with more complex scenarios:

  1. **ALPN fallback chains**: h2 → http/1.1 → failure
  2. **Multiple ALPN protocols**: Negotiating from a list of protocols
  3. **ALPN with different TLS versions**: TLS 1.2 vs TLS 1.3
  4. **Certificate validation with ALPN**: SNI + ALPN interaction
  5. **Concurrent ALPN negotiations**: Multiple connections with different ALPN
  6. **ALPN renegotiation**: Connection reuse with different ALPN
  7. **ALPN with client certificates**: Mutual TLS + ALPN

  These advanced scenarios test edge cases and real-world complexity
  that can occur in production environments.

  Run with: ./system_test/run_system_test.sh system_test/tls_alpn_advanced_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  # T074 — H2-client + H1-upstream protocol mediation was provided by the
  # legacy parse-and-reserialize H2 path; deleting that path removed the
  # capability. The streaming H2 holder is H2-end-to-end and does not
  # transcode.
  #
  # Like alpn_mismatch_test.exs, these advanced cases force outbound
  # preference :http2 and then exercise upstream ALPN fallback / mismatch
  # at runtime — needing h2 → h1 mediation to recover. The
  # min(allowed_inbound, allowed_outbound) ALPN fix in the same change set
  # does not unblock this file (outbound still allows h2, so MITM ALPN
  # still advertises h2). Re-enable once the streaming substrate gains
  # H2-inbound → H1-upstream mediation.
  @moduletag :skip

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.{AlpnSimulator, ProtocolAssertion, SystemTestHelper}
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

    # Ensure test certificates exist
    case AlpnSimulator.ensure_test_certificate() do
      {:ok, _cert, _key} ->
        Logger.info("Test certificates ready for advanced ALPN testing")

      {:error, reason} ->
        Logger.warning("Could not generate test certificates: #{inspect(reason)}")
        Logger.warning("Advanced ALPN tests may be skipped")
    end

    # T074: legacy parse-reserialize path retired; the FPR=true override
    # that used to gate this file is a no-op now (and would poison the
    # SettingsCache for whatever runs next in the same suite). All tests
    # in this module are @moduletag :skip until the streaming substrate
    # gains H2-inbound → H1-upstream mediation.

    :ok
  end

  describe "ALPN protocol priority and fallback" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{tenant: tenant}
    end

    test "selects first matching protocol from ALPN list", %{tenant: tenant} do
      # Server advertises both h2 and http/1.1
      {:ok, server_pid} = AlpnSimulator.start_scenario(:both, port: 9450)

      on_exit(fn -> AlpnSimulator.stop(server_pid) end)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: "https://localhost:9450/alpn-priority"
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # With :http2 preference and both protocols available,
      # proxy should prefer HTTP/2 (modern protocol)
      assert exchange.upstream_protocol in ["HTTP/1.1", "HTTP/2"]

      Logger.info("""
      ✓ ALPN protocol selection from list
        Available: h2, http/1.1
        Selected: #{exchange.upstream_protocol}
      """)
    end

    test "falls back when preferred protocol unavailable", %{tenant: tenant} do
      # Server only supports HTTP/1.1
      {:ok, server_pid} = AlpnSimulator.start_scenario(:http1_only, port: 9451)

      on_exit(fn -> AlpnSimulator.stop(server_pid) end)

      # Proxy prefers HTTP/2 but should fallback to HTTP/1.1
      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: "https://localhost:9451/alpn-fallback"
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :upstream_protocol)

      Logger.info("""
      ✓ ALPN fallback to HTTP/1.1
        Preferred: HTTP/2
        Available: HTTP/1.1 only
        Result: HTTP/1.1
      """)
    end

    test "negotiation fails when no common protocol", %{tenant: tenant} do
      # Server advertises no ALPN protocols
      {:ok, server_pid} = AlpnSimulator.start_scenario(:no_alpn, port: 9452)

      on_exit(fn -> AlpnSimulator.stop(server_pid) end)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: "https://localhost:9452/no-alpn"
        )

      # With no ALPN, should fallback to HTTP/1.1 (default for HTTPS)
      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :upstream_protocol)

      Logger.info("""
      ✓ No ALPN fallback to HTTP/1.1
        Server: No ALPN support
        Result: HTTP/1.1 (default)
      """)
    end
  end

  describe "Concurrent ALPN negotiations" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{tenant: tenant}
    end

    test "concurrent connections negotiate correctly", %{tenant: tenant} do
      # Start server supporting both protocols
      {:ok, server_pid} = AlpnSimulator.start_scenario(:both, port: 9453)

      on_exit(fn -> AlpnSimulator.stop(server_pid) end)

      # Make concurrent HTTPS requests
      tasks =
        for i <- 1..10 do
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(
              to: "https://localhost:9453/concurrent?req=#{i}"
            )
          end)
        end

      results = Task.await_many(tasks, 30_000)

      # All should succeed
      success_count =
        results
        |> Enum.count(fn {response, _test_id} -> response.status == 200 end)

      assert success_count == 10

      Logger.info("""
      ✓ Concurrent ALPN negotiations
        10 concurrent HTTPS connections
        All negotiated successfully
      """)
    end

    test "mixed protocol preferences handled concurrently", %{tenant: tenant} do
      # HTTP/2-only server
      {:ok, h2_server} = AlpnSimulator.start_scenario(:h2_only, port: 9454)

      # HTTP/1.1-only server
      {:ok, h1_server} = AlpnSimulator.start_scenario(:http1_only, port: 9455)

      on_exit(fn ->
        AlpnSimulator.stop(h2_server)
        AlpnSimulator.stop(h1_server)
      end)

      # Make concurrent requests to different servers
      tasks =
        for i <- 1..10 do
          Task.async(fn ->
            port = if rem(i, 2) == 0, do: 9454, else: 9455

            SystemTestHelper.make_proxy_request(
              to: "https://localhost:#{port}/mixed?req=#{i}"
            )
          end)
        end

      results = Task.await_many(tasks, 30_000)

      # All should succeed
      success_count =
        results
        |> Enum.count(fn {response, _test_id} -> response.status == 200 end)

      assert success_count == 10

      Logger.info("""
      ✓ Mixed ALPN protocols handled concurrently
        5 requests to HTTP/2-only server
        5 requests to HTTP/1.1-only server
        All succeeded
      """)
    end
  end

  describe "ALPN with request/response data integrity" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{tenant: tenant}
    end

    test "large POST body over ALPN-negotiated connection", %{tenant: tenant} do
      {:ok, server_pid} = AlpnSimulator.start_scenario(:both, port: 9456)

      on_exit(fn -> AlpnSimulator.stop(server_pid) end)

      # 200KB - HTTPS HTTP/2 outbound handles up to 200KB with the active: 100 fix.
      # Note: AlpnSimulator's default handler may not process POST bodies
      # This test verifies the connection works, even if body isn't echoed back
      large_body = String.duplicate("x", 200_000)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: "https://localhost:9456/large-post",
          method: :post,
          body: large_body
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.request_body_size == 200_000

      Logger.info("""
      ✓ Large POST body over ALPN connection
        Size: 200KB
        ALPN protocol: #{exchange.upstream_protocol}
      """)
    end

    test "custom headers preserved through ALPN negotiation", %{tenant: tenant} do
      {:ok, server_pid} = AlpnSimulator.start_scenario(:both, port: 9457)

      on_exit(fn -> AlpnSimulator.stop(server_pid) end)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: "https://localhost:9457/headers",
          headers: [
            {"x-custom-1", "value1"},
            {"x-custom-2", "value2"},
            {"authorization", "Bearer token123"}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      Logger.info("""
      ✓ Custom headers preserved through ALPN
        3 custom headers sent
        ALPN protocol: #{exchange.upstream_protocol}
      """)
    end
  end

  describe "ALPN error scenarios" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{tenant: tenant}
    end

    test "SSL handshake failure handled gracefully", %{tenant: tenant} do
      # Try to connect to non-existent HTTPS server
      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: "https://localhost:19999/ssl-error"
        )

      # Should get error (not crash)
      assert response.status in [502, 503, 504]

      # Exchange might not be recorded for connection failures
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      if exchange do
        assert exchange.status_code in [502, 503, 504]
      end

      Logger.info("""
      ✓ SSL handshake failure handled
        Status: #{response.status}
        No crash
        Exchange recorded: #{exchange != nil}
      """)
    end

    test "proxy recovers after ALPN negotiation failure", %{tenant: tenant} do
      # First request to non-existent server
      {response1, _} =
        SystemTestHelper.make_proxy_request(
          to: "https://localhost:19999/alpn-error"
        )

      assert response1.status in [502, 503, 504]

      # Second request to working server
      {:ok, server_pid} = AlpnSimulator.start_scenario(:both, port: 9458)

      on_exit(fn -> AlpnSimulator.stop(server_pid) end)

      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: "https://localhost:9458/recovery"
        )

      assert response2.status == 200

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2.status_code == 200

      Logger.info("""
      ✓ Proxy recovered after ALPN error
        First request: #{response1.status} (error)
        Second request: 200 (success)
      """)
    end
  end

  describe "ALPN with different server configurations" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{tenant: tenant}
    end

    test "HTTP/2 forced with ALPN h2-only server", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      {:ok, server_pid} = AlpnSimulator.start_scenario(:h2_only, port: 9459)

      on_exit(fn -> AlpnSimulator.stop(server_pid) end)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: "https://localhost:9459/h2-forced"
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :upstream_protocol)

      Logger.info("""
      ✓ HTTP/2 forced with ALPN h2-only server
        Preference: :http2
        Server ALPN: h2 only
        Result: HTTP/2
      """)
    end

    test "HTTP/1.1 forced with ALPN http/1.1-only server", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      {:ok, server_pid} = AlpnSimulator.start_scenario(:http1_only, port: 9460)

      on_exit(fn -> AlpnSimulator.stop(server_pid) end)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: "https://localhost:9460/h1-forced"
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :upstream_protocol)

      Logger.info("""
      ✓ HTTP/1.1 forced with ALPN http/1.1-only server
        Preference: :http1
        Server ALPN: http/1.1 only
        Result: HTTP/1.1
      """)
    end

    test "http2 selects best protocol from server ALPN list", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      {:ok, server_pid} = AlpnSimulator.start_scenario(:both, port: 9461)

      on_exit(fn -> AlpnSimulator.stop(server_pid) end)

      # Make multiple requests to verify consistent protocol selection
      protocols =
        for i <- 1..5 do
          {response, test_id} =
            SystemTestHelper.make_proxy_request(
              to: "https://localhost:9461/auto-select?req=#{i}"
            )

          assert response.status == 200

          exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
          exchange.upstream_protocol
        end

      # All should use the same protocol (connection reuse)
      unique_protocols = Enum.uniq(protocols)

      Logger.info("""
      ✓ Auto protocol selection consistent
        Requests: 5
        Protocols selected: #{inspect(unique_protocols)}
        Consistent: #{length(unique_protocols) == 1}
      """)
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))

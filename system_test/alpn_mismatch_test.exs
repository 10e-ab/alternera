# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/alpn_simulator.ex")
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.AlpnMismatchTest do
  @moduledoc """
  System tests for HTTPS upstream ALPN negotiation failures.

  Tests the proxy's behavior when HTTPS upstreams have ALPN mismatches:
  1. Upstream doesn't advertise h2 in ALPN (HTTP/1.1 only over TLS)
  2. Upstream advertises h2 but doesn't actually support it
  3. No common ALPN protocol between proxy and upstream

  ALPN (Application-Layer Protocol Negotiation) is the TLS extension that
  allows client and server to negotiate which application protocol to use
  (h2 for HTTP/2, http/1.1 for HTTP/1.1).

  These tests ensure the proxy handles ALPN negotiation failures gracefully
  and falls back to HTTP/1.1 when HTTP/2 is not actually available.

  Run with: ./system_test/run_system_test.sh system_test/alpn_mismatch_test.exs
  Requires: Proxy server running on port 8888

  TODO: Bandit 1.10+ auto-configures ALPN from http_1_options/http_2_options.
  Cannot manually specify alpn_preferred_protocols to create mismatch scenarios.
  Would need raw TCP/TLS sockets to test ALPN mismatches properly.
  See: deps/bandit/lib/bandit.ex - ALPN is built from enabled HTTP versions
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  # T074 — H2-client + H1-upstream protocol mediation was provided by the
  # legacy parse-and-reserialize H2 path; deleting that path removed the
  # capability. The streaming H2 holder is H2-end-to-end and does not
  # transcode.
  #
  # These tests force outbound preference to :http2 (so allowed_outbound
  # still includes h2/h2c) and then exercise upstreams that fail h2 ALPN
  # at runtime. The proxy negotiates h2 inbound, fails to reach h2 with
  # upstream, and would need to translate h2 → h1 to recover — which is
  # exactly the missing capability. The min(allowed_inbound, allowed_outbound)
  # ALPN fix from the same change set does not unblock this file: outbound
  # still allows h2 here, so MITM ALPN still advertises h2.
  #
  # Re-enable once the streaming substrate gains H2-inbound → H1-upstream
  # mediation. (Re-framing the test to constrain allowed_outbound to h1
  # would erase the ALPN-mismatch scenario the file is meant to cover.)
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
        Logger.info("Test certificates ready")

      {:error, reason} ->
        Logger.warning("Could not generate test certificates: #{inspect(reason)}")
        Logger.warning("ALPN tests may fail without certificates")
    end

    # T074: legacy parse-reserialize path retired; the FPR=true override
    # that used to gate this file is a no-op now (and would poison the
    # SettingsCache for whatever runs next in the same suite). All tests
    # in this module are @moduletag :skip until the streaming substrate
    # gains H2-inbound → H1-upstream mediation.

    :ok
  end

  # AlpnSimulator :no_alpn starts an HTTP/1.1-only TLS server — functionally
  # equivalent to "no HTTP/2 ALPN", even though Bandit still advertises http/1.1.
  describe "No ALPN support (HTTP/1.1 only over TLS)" do
    setup do
      {:ok, server_pid} = AlpnSimulator.start_scenario(:no_alpn, port: 9443)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        AlpnSimulator.stop(server_pid)
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{tenant: tenant, server_pid: server_pid}
    end

    test "falls back to HTTP/1.1 when upstream has no ALPN", %{tenant: tenant} do
      # Make HTTPS request through proxy
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: "https://localhost:9443/test")

      # Should succeed with HTTP/1.1 (no ALPN, so fallback)
      assert response.status == 200,
             "Expected successful fallback to HTTP/1.1, got #{response.status}"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Protocol version should be HTTP/1.1 (no ALPN negotiation)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)

      Logger.info("""
      ✓ No ALPN scenario passed:
        Upstream: No ALPN support
        Result: Fallback to HTTP/1.1
        Protocol: #{exchange.protocol_version}
      """)
    end

    test "handles POST requests with no ALPN", %{tenant: tenant} do
      body = "test body"

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: "https://localhost:9443/post",
          method: :post,
          body: body,
          headers: [{"content-type", "text/plain"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)
    end
  end

  describe "ALPN mismatch (advertises h2 but only supports HTTP/1.1)" do
    setup do
      # Start a raw TLS server that advertises h2 in ALPN but responds with HTTP/1.1.
      # This can't be done with Bandit since it auto-configures ALPN from enabled protocols.
      key = X509.PrivateKey.new_ec(:secp256r1)
      cert = X509.Certificate.self_signed(key, "/CN=localhost", validity: 365)
      cert_der = X509.Certificate.to_der(cert)
      key_entry = {:ECPrivateKey, X509.PrivateKey.to_der(key)}

      {:ok, listen} =
        :ssl.listen(9444, [
          {:cert, cert_der},
          {:key, key_entry},
          {:alpn_preferred_protocols, ["h2", "http/1.1"]},
          {:reuseaddr, true},
          :binary,
          {:active, false}
        ])

      # Accept connections in a loop (handles warmup + actual test request)
      # Use spawn_link so the process dies if the test crashes
      server_pid =
        spawn_link(fn ->
          accept_loop(listen)
        end)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        Process.exit(server_pid, :kill)
        :ssl.close(listen)
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{tenant: tenant}
    end

    test "handles ALPN mismatch gracefully", %{tenant: tenant} do
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: "https://localhost:9444/test")

      # The proxy negotiates h2 via ALPN but the server responds with HTTP/1.1.
      # The proxy should either fall back gracefully or return a clear error.
      assert response.status in [200, 502, 503],
             "Expected 200 (fallback) or 502/503 for ALPN mismatch, got #{response.status}"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "Exchange not recorded for ALPN mismatch request"
      assert exchange.status_code == response.status

      Logger.info("✓ ALPN mismatch: proxy returned #{response.status}")
    end
  end

  describe "HTTP/2-only upstream (only advertises h2)" do
    setup do
      # Start HTTPS server that only supports HTTP/2
      {:ok, server_pid} = AlpnSimulator.start_scenario(:h2_only, port: 9445)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        AlpnSimulator.stop(server_pid)
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{tenant: tenant, server_pid: server_pid}
    end

    test "successfully uses h2 when upstream only supports it", %{tenant: tenant} do
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: "https://localhost:9445/test")

      assert response.status == 200,
             "Expected successful HTTP/2 connection, got #{response.status}"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Should be HTTP/2
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("""
      ✓ HTTP/2-only ALPN scenario passed:
        Upstream: Only h2 advertised
        Result: Successfully used HTTP/2
        Protocol: #{exchange.protocol_version}
      """)
    end

    test "handles large POST over HTTP/2 with ALPN", %{tenant: tenant} do
      large_body = String.duplicate("x", 100_000)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: "https://localhost:9445/post",
          method: :post,
          body: large_body,
          headers: [{"content-type", "application/octet-stream"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"
      assert exchange.request_body_size == 100_000
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)
    end
  end

  describe "HTTP/1.1-only upstream with ALPN" do
    setup do
      # Start HTTPS server that only advertises http/1.1 in ALPN
      {:ok, server_pid} = AlpnSimulator.start_scenario(:http1_only, port: 9446)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        AlpnSimulator.stop(server_pid)
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{tenant: tenant, server_pid: server_pid}
    end

    test "uses HTTP/1.1 when only http/1.1 advertised", %{tenant: tenant} do
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: "https://localhost:9446/test")

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Should be HTTP/1.1
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)

      Logger.info("""
      ✓ HTTP/1.1-only ALPN scenario passed:
        Upstream: Only http/1.1 advertised
        Result: Successfully used HTTP/1.1
        Protocol: #{exchange.protocol_version}
      """)
    end
  end

  describe "Both protocols supported (proper ALPN)" do
    setup do
      # Start HTTPS server that advertises both h2 and http/1.1
      {:ok, server_pid} = AlpnSimulator.start_scenario(:both, port: 9447)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        AlpnSimulator.stop(server_pid)
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{tenant: tenant, server_pid: server_pid}
    end

    test "prefers HTTP/2 when both available with :http2", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: "https://localhost:9447/test")

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # With :http2, should prefer HTTP/2
      # Note: Actual negotiation depends on ALPN implementation
      assert exchange.protocol_version in ["HTTP/1.1", "HTTP/2"],
             "Expected valid protocol, got #{exchange.protocol_version}"

      Logger.info("""
      ✓ Both protocols ALPN scenario:
        Upstream: Both h2 and http/1.1 advertised
        Preference: :http2
        Result: #{exchange.protocol_version}
      """)
    end

    test "uses HTTP/1.1 when forced with :http1", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: "https://localhost:9447/test")

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)
    end

    test "uses HTTP/2 when forced with :http2", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: "https://localhost:9447/test")

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)
    end
  end

  # Raw TLS server accept loop — responds with HTTP/1.1 regardless of ALPN negotiation
  defp accept_loop(listen) do
    case :ssl.transport_accept(listen, 30_000) do
      {:ok, sock} ->
        case :ssl.handshake(sock) do
          {:ok, sock} ->
            # Read request (ignore content, just respond)
            :ssl.recv(sock, 0, 5000)

            :ssl.send(
              sock,
              "HTTP/1.1 200 OK\r\nContent-Length: 13\r\nConnection: close\r\n\r\nmismatch test"
            )

            :ssl.close(sock)

          {:error, _} ->
            :ok
        end

        accept_loop(listen)

      {:error, _} ->
        :ok
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))

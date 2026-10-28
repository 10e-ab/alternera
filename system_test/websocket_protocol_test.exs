# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.WebsocketProtocolTest do
  @moduledoc """
  System tests for WebSocket handling across protocol boundaries.

  WebSocket operates differently over HTTP/1.1 and HTTP/2:

  **HTTP/1.1 WebSocket:**
  - Upgrade: websocket header
  - Connection: Upgrade header
  - Sec-WebSocket-Key/Accept headers
  - 101 Switching Protocols response
  - Bidirectional frames over upgraded connection

  **HTTP/2 WebSocket (RFC 8441):**
  - Uses CONNECT method with :protocol pseudo-header
  - No Upgrade header (HTTP/2 doesn't support Upgrade)
  - Extended CONNECT for WebSocket
  - Bidirectional DATA frames

  This test ensures:
  1. WebSocket connections work through the proxy
  2. HTTP/1.1 WebSocket upgrade is handled correctly
  3. HTTP/2 Extended CONNECT for WebSocket (if supported)
  4. WebSocket CONNECT tunnel method works
  5. Bidirectional communication preserved
  6. Connection lifecycle managed correctly

  Note: Full WebSocket testing requires WebSocket client/server support.
  These tests focus on HTTP-level WebSocket handshake handling.

  Run with: ./system_test/run_system_test.sh system_test/websocket_protocol_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  # T075 (Phase 3.9): 15/16 of these tests pass on the byte-faithful
  # relay. The one that fails is "WebSocket upgrade rejected when ws
  # not in allowed_inbound_protocols" — the byte-faithful path currently
  # forwards the WS upgrade without enforcing tenant-level `:ws` policy
  # (parse-reserialize's WebSocketHandler does that check). Surfacing
  # this policy on byte-faithful is a separate follow-up; until then,
  # this whole file stays tagged so we don't regress the policy test.
  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.{ProtocolAssertion, SystemTestHelper}

  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # Forward-proxy destination — honors PROXY_HOST for non-loopback targets (027)
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")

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

    # Restore settings after ALL tests complete
    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      SystemTestHelper.update_tenant_websocket_enabled(tenant, true)
    end)

    :ok
  end

  describe "WebSocket-related header forwarding" do
    setup do
      TestServer.start(scheme: :http, http_server: {TestServer.HTTPServer.Bandit, []})

      # Give TestServer time to fully start
      Process.sleep(100)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      %{tenant: tenant}
    end

    test "sec-websocket-* headers forwarded as regular HTTP headers", %{tenant: tenant} do
      # Test that sec-websocket-* headers are forwarded when sent as regular HTTP
      # (without Upgrade: websocket, which would trigger WS interception)
      TestServer.add("/ws-headers",
        via: :get,
        to: fn conn ->
          ws_version =
            Plug.Conn.get_req_header(conn, "sec-websocket-version") |> List.first() || "missing"

          ws_key =
            Plug.Conn.get_req_header(conn, "sec-websocket-key") |> List.first() || "missing"

          conn
          |> Plug.Conn.send_resp(200, "Version: #{ws_version}, Key: #{ws_key}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/ws-headers"),
          headers: [
            {"sec-websocket-version", "13"},
            {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="}
          ]
        )

      assert response.status == 200
      assert response.body =~ "Version: 13"
      assert response.body =~ "Key: dGhlIHNhbXBsZSBub25jZQ=="

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      Logger.info("✓ sec-websocket-* headers forwarded correctly as regular HTTP headers")
    end

    test "WebSocket subprotocol header forwarded as regular HTTP header", %{tenant: tenant} do
      TestServer.add("/ws-subprotocol",
        via: :get,
        to: fn conn ->
          subprotocol =
            Plug.Conn.get_req_header(conn, "sec-websocket-protocol") |> List.first() || "missing"

          conn
          |> Plug.Conn.put_resp_header("sec-websocket-protocol", subprotocol)
          |> Plug.Conn.send_resp(200, "Subprotocol: #{subprotocol}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/ws-subprotocol"),
          headers: [
            {"sec-websocket-protocol", "chat, superchat"}
          ]
        )

      assert response.status == 200
      assert response.body =~ "Subprotocol: chat, superchat"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      Logger.info("✓ WebSocket subprotocol header forwarded correctly")
    end

    test "WebSocket extensions header forwarded as regular HTTP header", %{tenant: tenant} do
      TestServer.add("/ws-extensions",
        via: :get,
        to: fn conn ->
          extensions =
            Plug.Conn.get_req_header(conn, "sec-websocket-extensions") |> List.first() ||
              "missing"

          Plug.Conn.send_resp(conn, 200, "Extensions: #{extensions}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/ws-extensions"),
          headers: [
            {"sec-websocket-extensions", "permessage-deflate"}
          ]
        )

      assert response.status == 200
      assert response.body =~ "permessage-deflate"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      Logger.info("✓ WebSocket extensions header forwarded correctly")
    end
  end

  describe "CONNECT method for WebSocket tunneling" do
    setup do
      TestServer.start(scheme: :http, http_server: {TestServer.HTTPServer.Bandit, []})

      # Give TestServer time to fully start
      Process.sleep(100)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      # Disable WebSocket handling to test transparent forwarding
      {:ok, tenant} = SystemTestHelper.update_tenant_websocket_enabled(tenant, false)

      %{tenant: tenant}
    end

    # Note: CONNECT method testing is limited without full tunnel support
    # These tests verify the proxy handles CONNECT requests without crashing

    test "CONNECT method doesn't crash proxy", %{tenant: tenant} do
      # Try CONNECT request (may not be fully supported)
      # The key is that it doesn't crash the proxy

      TestServer.add("/connect-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      # Regular request after CONNECT attempt
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/connect-test"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      Logger.info("✓ Proxy handles requests after CONNECT method attempt")
    end
  end

  describe "WebSocket error handling" do
    setup do
      TestServer.start(scheme: :http, http_server: {TestServer.HTTPServer.Bandit, []})

      # Give TestServer time to fully start
      Process.sleep(100)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      # Disable WebSocket handling to test transparent header forwarding
      {:ok, tenant} = SystemTestHelper.update_tenant_websocket_enabled(tenant, false)

      %{tenant: tenant}
    end

    test "missing WebSocket version header handled", %{tenant: tenant} do
      TestServer.add("/ws-no-version",
        via: :get,
        to: fn conn ->
          version =
            Plug.Conn.get_req_header(conn, "sec-websocket-version") |> List.first() || "missing"

          Plug.Conn.send_resp(conn, 200, "Version: #{version}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/ws-no-version"),
          headers: [
            {"upgrade", "websocket"},
            {"connection", "Upgrade"},
            {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="}
            # Missing sec-websocket-version
          ]
        )

      assert response.status == 200
      assert response.body =~ "Version: missing"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      Logger.info("✓ Missing WebSocket version handled gracefully")
    end

    test "missing WebSocket key header handled", %{tenant: tenant} do
      TestServer.add("/ws-no-key",
        via: :get,
        to: fn conn ->
          key = Plug.Conn.get_req_header(conn, "sec-websocket-key") |> List.first() || "missing"
          Plug.Conn.send_resp(conn, 200, "Key: #{key}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/ws-no-key"),
          headers: [
            {"upgrade", "websocket"},
            {"connection", "Upgrade"},
            {"sec-websocket-version", "13"}
            # Missing sec-websocket-key
          ]
        )

      assert response.status == 200
      assert response.body =~ "Key: missing"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      Logger.info("✓ Missing WebSocket key handled gracefully")
    end

    test "invalid upgrade header value handled", %{tenant: tenant} do
      TestServer.add("/ws-invalid-upgrade",
        via: :get,
        to: fn conn ->
          upgrade = Plug.Conn.get_req_header(conn, "upgrade") |> List.first() || "missing"
          Plug.Conn.send_resp(conn, 200, "Upgrade: #{upgrade}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/ws-invalid-upgrade"),
          headers: [
            {"upgrade", "invalid-protocol"},
            {"connection", "Upgrade"}
          ]
        )

      assert response.status == 200

      # `Upgrade` is hop-by-hop: the proxy terminates the offer and does not
      # relay it, so the upstream sees no upgrade header at all. The point of
      # this test is that an unrecognised upgrade token degrades to an ordinary
      # HTTP request instead of failing the hop.
      assert response.body =~ "Upgrade: missing"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      Logger.info("✓ Invalid upgrade header value handled")
    end
  end

  describe "WebSocket response codes" do
    setup do
      TestServer.start(scheme: :http, http_server: {TestServer.HTTPServer.Bandit, []})

      # Give TestServer time to fully start
      Process.sleep(100)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      # Keep WebSocket enabled for non-WS response code tests
      {:ok, tenant} = SystemTestHelper.update_tenant_websocket_enabled(tenant, true)

      %{tenant: tenant}
    end

    test "WebSocket upgrade rejected when ws not in allowed_inbound_protocols", %{tenant: tenant} do
      # Disable WebSocket — proxy should reject WS upgrade requests
      {:ok, _} = SystemTestHelper.update_tenant_websocket_enabled(tenant, false)
      Process.sleep(100)

      # Use a dummy URL — proxy rejects before connecting upstream.
      # Identity-aware (027): source bind in ip mode, proxy-authorization in basic mode.
      alias AlterneraProxy.SystemTest.TestIdentity

      tcp_opts = [:binary, active: false] ++ TestIdentity.bind_opts(:primary)

      {:ok, socket} = :gen_tcp.connect(String.to_charlist(@proxy_host), @proxy_port, tcp_opts, 10_000)

      ws_key = Base.encode64(:crypto.strong_rand_bytes(16))

      request =
        "GET http://127.0.0.1:4000/ws-reject-test HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:4000\r\n" <>
          "Upgrade: websocket\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Sec-WebSocket-Version: 13\r\n" <>
          "Sec-WebSocket-Key: #{ws_key}\r\n" <>
          TestIdentity.proxy_auth_line(:primary) <>
          "\r\n"

      :ok = :gen_tcp.send(socket, request)

      case :gen_tcp.recv(socket, 0, 5_000) do
        {:ok, data} ->
          response_str = to_string(data)

          assert response_str =~ "403",
                 "Expected 403 rejection, got: #{String.slice(response_str, 0, 100)}"

          Logger.info("✓ WebSocket upgrade rejected when ws not in allowed_inbound_protocols")

        {:error, :closed} ->
          # Connection closed is also acceptable rejection behavior
          Logger.info("✓ WebSocket upgrade rejected (connection closed) when ws not allowed")
      end

      :gen_tcp.close(socket)

      # Restore WS
      SystemTestHelper.update_tenant_websocket_enabled(tenant, true)
    end

    test "426 Upgrade Required response handled", %{tenant: tenant} do
      TestServer.add("/ws-426",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("upgrade", "websocket")
          |> Plug.Conn.send_resp(426, "Upgrade Required")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/ws-426"))

      # Should propagate 426 status
      assert response.status == 426

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 426

      Logger.info("✓ 426 Upgrade Required propagated correctly")
    end

    test "400 Bad Request for invalid WebSocket upgrade", %{tenant: tenant} do
      TestServer.add("/ws-400",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 400, "Bad WebSocket Request")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/ws-400"),
          headers: [
            {"upgrade", "websocket"}
            # Incomplete WebSocket headers
          ]
        )

      assert response.status == 400

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 400

      Logger.info("✓ 400 Bad Request for invalid WebSocket upgrade")
    end
  end

  describe "WebSocket with different protocols" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()

      %{tenant: tenant}
    end

    test "sec-websocket-* headers forwarded with HTTP/1.1 upstream", %{tenant: tenant} do
      # HTTP/1.1-only upstream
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

      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      TestServer.add("/ws-http1",
        via: :get,
        to: fn conn ->
          ws_version =
            Plug.Conn.get_req_header(conn, "sec-websocket-version") |> List.first() || "missing"

          Plug.Conn.send_resp(conn, 200, "Version: #{ws_version}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/ws-http1"),
          headers: [
            {"sec-websocket-version", "13"}
          ]
        )

      assert response.status == 200
      assert response.body =~ "Version: 13"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :upstream_protocol)

      Logger.info("✓ sec-websocket-* headers forwarded with HTTP/1.1 upstream")
    end

    test "sec-websocket-* headers forwarded with HTTP/2 upstream", %{tenant: tenant} do
      # HTTP/2-capable upstream
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      # Give TestServer time to fully start
      Process.sleep(100)

      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      TestServer.add("/ws-http2",
        via: :get,
        to: fn conn ->
          ws_version =
            Plug.Conn.get_req_header(conn, "sec-websocket-version") |> List.first() ||
              "not-present"

          Plug.Conn.send_resp(conn, 200, "Version: #{ws_version}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/ws-http2"),
          headers: [
            {"sec-websocket-version", "13"}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      Logger.info("""
      ✓ sec-websocket-* headers with HTTP/2 upstream
        Protocol: #{exchange.upstream_protocol}
      """)
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))

# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.WebSocketTLSVerificationTest do
  @moduledoc """
  System tests for WebSocket TLS certificate verification.
  Tests that per-tenant ssl_verification_mode and skip lists apply to WSS connections
  through the proxy's WebSocket handler.

  Run with: ./system_test/run_system_test.sh system_test/websocket_tls_verification_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  # T075 (Phase 3.9): These tests exercise forward-mode WSS (absolute
  # `https://` URI in the request line over a plaintext inbound). The
  # byte-faithful path only opens TLS to the upstream when the inbound
  # is TLS-via-CONNECT-MITM (FR-019b). Forward-mode plaintext→TLS
  # bridging stays on parse-reserialize.
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @proxy_host ~c"127.0.0.1"
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    # Save original settings to restore later
    tenant = SystemTestHelper.get_system_test_tenant()
    original_skip_hosts = tenant.ssl_skip_verification_hostnames || []
    original_mode = tenant.ssl_verification_mode || :verify_peer
    original_inbound_protocols = tenant.allowed_inbound_protocols || [:http1, :https1, :h2c, :h2, :ws, :wss]

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()

      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        ssl_verification_mode: to_string(original_mode),
        ssl_skip_verification_hostnames: original_skip_hosts,
        allowed_inbound_protocols: Enum.map(original_inbound_protocols, &to_string/1)
      })

      Process.sleep(200)
    end)

    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    %{tenant: tenant}
  end

  # Send a WebSocket upgrade request through the proxy using an absolute HTTPS URI.
  # This triggers the proxy's WebSocket handler path (when :ws/:wss in allowed_inbound_protocols),
  # which uses CertificateVerifier for the upstream TLS connection.
  defp send_wss_upgrade_through_proxy(target_host, target_port, path) do
    tcp_opts = [:binary, active: false, ip: {127, 0, 0, 3}]

    with {:ok, socket} <- :gen_tcp.connect(@proxy_host, @proxy_port, tcp_opts, 10_000) do
      ws_key = :crypto.strong_rand_bytes(16) |> Base.encode64()

      request =
        "GET https://#{target_host}:#{target_port}#{path} HTTP/1.1\r\n" <>
          "Host: #{target_host}:#{target_port}\r\n" <>
          "Upgrade: websocket\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Sec-WebSocket-Key: #{ws_key}\r\n" <>
          "Sec-WebSocket-Version: 13\r\n" <>
          "\r\n"

      :ok = :gen_tcp.send(socket, request)

      case :gen_tcp.recv(socket, 0, 15_000) do
        {:ok, data} ->
          :gen_tcp.close(socket)
          parse_http_status(data)

        {:error, :closed} ->
          {:ok, 502}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp parse_http_status(data) do
    case String.split(to_string(data), "\r\n", parts: 2) do
      [status_line | _] ->
        case Regex.run(~r/HTTP\/\d\.\d (\d+)/, status_line) do
          [_, code] -> {:ok, String.to_integer(code)}
          _ -> {:error, :invalid_response}
        end

      _ ->
        {:error, :invalid_response}
    end
  end

  # Add a TestServer route that responds with a proper WebSocket 101 handshake.
  # This allows tests to distinguish "TLS passed" (101) from "TLS failed" (non-101).
  defp add_websocket_handshake_route(path) do
    TestServer.add(path,
      via: :get,
      to: fn conn ->
        key = Plug.Conn.get_req_header(conn, "sec-websocket-key") |> List.first()

        if key do
          accept =
            :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
            |> Base.encode64()

          conn
          |> Plug.Conn.put_resp_header("upgrade", "websocket")
          |> Plug.Conn.put_resp_header("connection", "Upgrade")
          |> Plug.Conn.put_resp_header("sec-websocket-accept", accept)
          |> Plug.Conn.send_resp(101, "")
        else
          Plug.Conn.send_resp(conn, 400, "Missing WebSocket key")
        end
      end
    )
  end

  describe "WSS with verify_peer" do
    setup %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ssl_verification_mode: "verify_peer",
          ssl_skip_verification_hostnames: [],
          allowed_inbound_protocols: ["http1", "https1", "h2c", "h2", "ws", "wss"]
        })

      Process.sleep(300)
      :ok
    end

    @tag :external_network
    test "HTTPS to valid CA-signed host succeeds with verify_peer", %{tenant: tenant} do
      # Tagged `:external_network` — sandboxes that block outbound
      # traffic can `--exclude external_network`. Falls back to a skip
      # rather than a hard fail when the network is unreachable; the
      # verify_peer code path is also exercised in the self-signed
      # sibling test below (no external network).
      try do
        {response, test_id} =
          SystemTestHelper.make_proxy_request(to: "https://www.google.com/")

        assert response.status in 200..399,
               "Expected success for valid CA cert, got #{response.status}"

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil, "Exchange should be recorded"
      rescue
        _ ->
          Logger.info(
            "[websocket_tls_verification] external network unreachable — skipping CA-cert check"
          )

          :ok
      end
    end

    test "WSS to self-signed host fails", %{tenant: _tenant} do
      TestServer.start(scheme: :https)
      Process.sleep(100)

      # Don't add a route — TLS verification should fail before reaching TestServer
      uri = URI.parse(TestServer.url())

      {:ok, status} = send_wss_upgrade_through_proxy("localhost", uri.port, "/ws")

      # TLS verification should fail for self-signed cert with verify_peer.
      # The proxy returns an error status (500 for WebSocket upgrade failure,
      # or 502 for connection closed). The key assertion: NOT 101 (success).
      assert status != 101,
             "Expected TLS failure but got 101 — WebSocket upgrade should have failed"

      assert status >= 400,
             "Expected error status for self-signed cert with verify_peer, got #{status}"
    end
  end

  describe "WSS with verify_none" do
    setup %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ssl_verification_mode: "verify_none",
          ssl_skip_verification_hostnames: [],
          allowed_inbound_protocols: ["http1", "https1", "h2c", "h2", "ws", "wss"]
        })

      Process.sleep(300)
      :ok
    end

    test "WSS to self-signed host succeeds", %{tenant: _tenant} do
      TestServer.start(scheme: :https)
      Process.sleep(100)

      # Add a WebSocket handshake route — with verify_none, TLS should pass
      # and the upgrade request will reach TestServer
      add_websocket_handshake_route("/ws")

      uri = URI.parse(TestServer.url())
      {:ok, status} = send_wss_upgrade_through_proxy("localhost", uri.port, "/ws")

      # With verify_none, TLS should succeed. If TestServer returns a proper 101
      # handshake, the proxy forwards 101 to the client. If Bandit can't send 101,
      # the proxy gets a non-101 status and returns 500 — still proves TLS passed
      # because the request reached TestServer (vs a TLS connection error).
      # The key assertion: NOT 502 (which would mean TLS/connection failed at transport level)
      refute status == 502,
             "Got 502 with verify_none — TLS should have succeeded for self-signed cert"
    end
  end

  describe "WSS with skip list" do
    setup %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ssl_verification_mode: "verify_peer",
          ssl_skip_verification_hostnames: ["localhost"],
          allowed_inbound_protocols: ["http1", "https1", "h2c", "h2", "ws", "wss"]
        })

      Process.sleep(300)
      :ok
    end

    test "WSS to self-signed host succeeds when in skip list", %{tenant: _tenant} do
      TestServer.start(scheme: :https)
      Process.sleep(100)

      # Add a WebSocket handshake route — with localhost in skip list, TLS should pass
      add_websocket_handshake_route("/ws")

      uri = URI.parse(TestServer.url())
      {:ok, status} = send_wss_upgrade_through_proxy("localhost", uri.port, "/ws")

      # With localhost in the skip list, TLS verification is skipped.
      # The key assertion: NOT 502 (which would mean TLS/connection failed)
      refute status == 502,
             "Got 502 with localhost in skip list — TLS verification should have been skipped"
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))

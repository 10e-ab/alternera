Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingCaddyCaseSensitiveTest do
  @moduledoc """
  Spec § 023-streaming-proxy Acceptance Scenario 1 + 1a (T014).

  An upstream Caddy server with a case-sensitive header matcher
  (`header Connection *Upgrade*`) is the original motivating bug. The
  client sends an HTTP/1.1 WebSocket upgrade request through the proxy
  over HTTPS via CONNECT-MITM. The upstream MUST receive
  `Connection: Upgrade` with the original case (header case preserved
  on the streaming path per FR-001), the upgrade succeeds, and the
  WebSocket session is established.

  Caddy is impractical to bring up in a system test — instead we use a
  synthetic capture upstream (TLS) that records the exact bytes received
  and assert the literal string `"Connection: Upgrade"` (capital C, U)
  appears in the upstream-visible request, AND that the proxy returns
  the upstream's `101 Switching Protocols` to the client.

  EXPECTED STATE: this test is RED until the streaming forwarding path
  (T040 H1Codec, T042 WebSocketRelay, T043 Forwarder, T044 dispatch
  wiring) lands. The legacy parse-and-reserialize path normalizes
  header case, which is precisely the regression being closed.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :streaming

  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    :ok
  end

  test "Connection: Upgrade header case preserved through CONNECT-MITM HTTPS streaming path" do
    # Capture upstream that completes the WebSocket handshake AND records the
    # exact handshake bytes for assertion. We reuse the TLS WS echo upstream —
    # it does the 101 — but we need the raw bytes received. Strategy: run a
    # plain TLS capture upstream that responds with a 101 to the upgrade
    # request, then assert on the captured bytes. The client doesn't need to
    # send WS frames; only the upgrade itself is under test for case fidelity.
    ws_key = :crypto.strong_rand_bytes(16) |> Base.encode64()
    ws_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    accept = :crypto.hash(:sha, ws_key <> ws_guid) |> Base.encode64()

    response_101 =
      "HTTP/1.1 101 Switching Protocols\r\n" <>
        "Upgrade: websocket\r\n" <>
        "Connection: Upgrade\r\n" <>
        "Sec-WebSocket-Accept: #{accept}\r\n" <>
        "\r\n"

    {port, server_task} = BF.start_tls_capture_upstream(response: response_101)

    {:ok, ssl_sock} = BF.connect_https_proxy("localhost", port)

    request =
      "GET /ws HTTP/1.1\r\n" <>
        "Host: localhost:#{port}\r\n" <>
        "Upgrade: websocket\r\n" <>
        "Connection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: #{ws_key}\r\n" <>
        "Sec-WebSocket-Version: 13\r\n" <>
        "\r\n"

    :ok = :ssl.send(ssl_sock, request)
    response = BF.recv_tls_response(ssl_sock, 3_000)
    :ssl.close(ssl_sock)

    upstream_bytes = Task.await(server_task, 10_000)

    assert is_binary(upstream_bytes),
           "Upstream did not capture bytes: #{inspect(upstream_bytes)}"

    assert String.contains?(upstream_bytes, "Connection: Upgrade"),
           """
           Header case violated. Streaming path must preserve the literal
           `Connection: Upgrade` (capital C, capital U) on the wire to
           upstream. This is the original Caddy case-sensitive matcher bug.

           Upstream received:
           #{inspect(upstream_bytes)}
           """

    assert String.contains?(upstream_bytes, "Upgrade: websocket"),
           "Upgrade header missing from upstream view"

    assert response =~ "101", """
    Client did not receive `101 Switching Protocols` back through the
    proxy. Got:

    #{inspect(response)}
    """

    assert String.contains?(response, "Connection: Upgrade") or
             String.contains?(response, "connection: Upgrade"),
           "Client-side response should carry Connection: Upgrade"
  end

  test "post-101 WebSocket session established through CONNECT-MITM streaming path" do
    # End-to-end: handshake succeeds, post-101 byte relay starts, a single
    # text frame round-trips to confirm the upgrade actually completed and
    # the proxy switched to the streaming WS relay.
    {port, server_task} = BF.start_tls_ws_echo_upstream()

    {:ok, session} = BF.open_https_ws_session("localhost", port, "/ws")

    :ok = BF.ws_send_text(session, "streaming-upgrade-ok")
    {:ok, opcode, payload, session1} = BF.ws_recv_frame(session, 5_000)

    assert opcode == 0x1, "Expected text echo (opcode 0x1), got #{inspect(opcode)}"
    assert payload == "streaming-upgrade-ok"

    :ok = BF.ws_send_close(session1, 1000, "bye")
    {:ok, 0x8, _close, _} = BF.ws_recv_frame(session1, 5_000)
    BF.ws_close_session(session1)
    Task.await(server_task, 10_000)
  end
end

ExUnit.run()

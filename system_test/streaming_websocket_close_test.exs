Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingWebsocketCloseTest do
  @moduledoc """
  Spec § 021-implement-a-byte FR-019j — close-handling for byte-faithful
  WebSocket sessions. Three independent paths:

    a) Client sends a WebSocket close frame.
    b) Upstream sends a WebSocket close frame (server-initiated).
    c) One side hard-resets (TCP/TLS abend without close frame).

  For each path the proxy must propagate the corresponding close to the
  other side and tear down the relay cleanly. Half-closed connections
  (one side FIN'd, other side still sending in-flight bytes the relay
  hasn't drained) MUST be supported until both sides close.

  Tests use HTTPS via CONNECT-MITM as the transport — the same machinery
  must apply on plaintext, but TLS exercises the half-close edge cases
  more strictly (TLS close_notify vs raw FIN).

  EXPECTED STATE BEFORE T072–T074 LAND: this test is RED for the same
  root cause as T066/T067 — the byte-faithful path doesn't enter relay
  mode after 101, so close frames are never seen and the underlying
  socket is closed by `loop/1` failing to parse the next request.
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

  test "case (a): client-initiated close handshake propagates to upstream" do
    {port, server_task} = BF.start_tls_ws_echo_upstream()
    {:ok, session} = BF.open_https_ws_session("localhost", port, "/ws")

    # Establish session with a round-trip first.
    :ok = BF.ws_send_text(session, "alive")
    {:ok, 0x1, "alive", session1} = BF.ws_recv_frame(session, 5_000)

    # Client sends close — proxy must forward verbatim.
    :ok = BF.ws_send_close(session1, 1000, "client-bye")
    {:ok, 0x8, _close_payload, session2} = BF.ws_recv_frame(session1, 5_000)

    # The TLS socket should now close cleanly within a short window.
    assert {:error, :closed} == :ssl.recv(session2.socket, 0, 2_000),
           "Server-side close did not propagate as TLS close — proxy is leaving the client " <>
             "socket dangling (FR-019j)."

    BF.ws_close_session(session2)
    Task.await(server_task, 10_000)
  end

  test "case (b): upstream-initiated close reaches the client" do
    # The echo upstream sends a server-side close after one data frame.
    {port, server_task} = BF.start_tls_ws_echo_upstream(close_after_messages: 1)
    {:ok, session} = BF.open_https_ws_session("localhost", port, "/ws")

    :ok = BF.ws_send_text(session, "trigger-server-close")
    {:ok, 0x1, "trigger-server-close", session1} = BF.ws_recv_frame(session, 5_000)

    # The upstream now sends its close frame; the relay must forward it.
    {:ok, opcode, payload, session2} = BF.ws_recv_frame(session1, 5_000)

    assert opcode == 0x8, "Expected upstream close (0x8), got opcode #{inspect(opcode)}"

    assert <<1000::16, "server-bye"::binary>> == payload,
           "Upstream close payload mismatch — got #{inspect(payload)}"

    # Per RFC 6455 §5.5.1 the client should reply with its own close.
    :ok = BF.ws_send_close(session2, 1000, "ack")

    # Then the underlying socket closes.
    case :ssl.recv(session2.socket, 0, 2_000) do
      {:error, :closed} -> :ok
      other -> flunk("Expected :closed after close handshake, got #{inspect(other)}")
    end

    BF.ws_close_session(session2)
    Task.await(server_task, 10_000)
  end

  test "case (c): upstream abrupt close tears down the client side" do
    # The echo upstream slams the socket shut after one data frame —
    # no WebSocket close frame, no clean TLS close_notify.
    {port, server_task} = BF.start_tls_ws_echo_upstream(abrupt_close_after_messages: 1)
    {:ok, session} = BF.open_https_ws_session("localhost", port, "/ws")

    :ok = BF.ws_send_text(session, "trigger-abrupt-close")
    {:ok, 0x1, "trigger-abrupt-close", session1} = BF.ws_recv_frame(session, 5_000)

    # Next recv must observe a closed/error condition on the client leg
    # within a short window — proxy MUST tear down our side, not leave us
    # blocked indefinitely. Either :closed or any error tag is acceptable
    # for an abrupt teardown; what's NOT acceptable is :timeout.
    case :ssl.recv(session1.socket, 0, 3_000) do
      {:error, :closed} ->
        :ok

      {:error, :timeout} ->
        flunk(
          "Upstream abrupt close did not propagate to the client within 3s — " <>
            "proxy left the client socket dangling on RST/abend (FR-019j case c)."
        )

      {:error, _other} ->
        :ok

      {:ok, data} ->
        flunk("Received bytes after upstream abrupt close: #{inspect(data)}")
    end

    BF.ws_close_session(session1)
    Task.await(server_task, 10_000)
  end
end

ExUnit.run()

Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingWebsocketSessionHttpsTest do
  @moduledoc """
  Spec § 021-implement-a-byte FR-019a/g/h/i/l + Acceptance Scenario 1b
  over HTTPS (CONNECT-MITM tunnel).

  After a `101 Switching Protocols` response inside a CONNECT-MITM TLS
  tunnel, the byte-faithful path must switch from HTTP framing to
  bidirectional raw-byte relay just as it does on plaintext (T066). The
  transport (`:ssl` socket) must NOT change the post-upgrade behaviour.

  Coverage on this transport: text echo, binary echo, large payload
  (~96KB, exercises 64-bit extended length), ping/pong, close handshake.
  Permessage-deflate is NOT exercised here — compression is transport-
  agnostic so the T066 plaintext compression test already covers the
  relay's interaction with deflate state.

  EXPECTED STATE BEFORE T072–T074 LAND: this test is RED for the same
  root cause as T066 — `parse_response_framing/1` collapses the 101 to
  `:no_body` and `loop/1` then tries to parse WS frames as the next
  HTTP request inside the TLS tunnel.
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

  test "text echo round-trips byte-for-byte through CONNECT-MITM" do
    {port, server_task} = BF.start_tls_ws_echo_upstream()

    {:ok, session} = BF.open_https_ws_session("localhost", port, "/ws")

    payloads = [
      "hello https",
      String.duplicate("ABCDEFGHIJ", 16),
      "unicode through TLS: αβγ ✓ — テスト",
      ""
    ]

    final_session =
      Enum.reduce(payloads, session, fn payload, acc ->
        :ok = BF.ws_send_text(acc, payload)
        {:ok, opcode, echo, acc1} = BF.ws_recv_frame(acc, 5_000)

        assert opcode == 0x1, "Expected text frame (0x1), got opcode #{inspect(opcode)}"
        assert echo == payload, "Echo mismatch for #{inspect(payload)} — got #{inspect(echo)}"

        acc1
      end)

    :ok = BF.ws_send_close(final_session, 1000, "bye")
    {:ok, 0x8, _close_payload, _} = BF.ws_recv_frame(final_session, 5_000)
    BF.ws_close_session(final_session)
    Task.await(server_task, 10_000)
  end

  test "binary echo round-trips with non-printable bytes through CONNECT-MITM" do
    {port, server_task} = BF.start_tls_ws_echo_upstream()
    {:ok, session} = BF.open_https_ws_session("localhost", port, "/ws")

    binary = <<0x00, 0x01, 0xFE, 0xFF, 0x80>> <> :crypto.strong_rand_bytes(64)

    :ok = BF.ws_send_binary(session, binary)
    {:ok, 0x2, echo, session1} = BF.ws_recv_frame(session, 5_000)
    assert echo == binary

    :ok = BF.ws_send_close(session1, 1000, "")
    {:ok, 0x8, _close_payload, _} = BF.ws_recv_frame(session1, 5_000)
    BF.ws_close_session(session1)
    Task.await(server_task, 10_000)
  end

  test "large ~96KB payload exercising 64-bit extended length through CONNECT-MITM" do
    {port, server_task} = BF.start_tls_ws_echo_upstream()
    {:ok, session} = BF.open_https_ws_session("localhost", port, "/ws")

    large = :crypto.strong_rand_bytes(96 * 1024)

    :ok = BF.ws_send_binary(session, large)
    {:ok, 0x2, echo, session1} = BF.ws_recv_frame(session, 10_000)
    assert byte_size(echo) == byte_size(large)
    assert echo == large

    :ok = BF.ws_send_close(session1, 1000, "")
    {:ok, 0x8, _close_payload, _} = BF.ws_recv_frame(session1, 5_000)
    BF.ws_close_session(session1)
    Task.await(server_task, 10_000)
  end

  test "client ping receives matching pong through CONNECT-MITM" do
    {port, server_task} = BF.start_tls_ws_echo_upstream()
    {:ok, session} = BF.open_https_ws_session("localhost", port, "/ws")

    payload = "tls-ping-#{System.unique_integer([:positive])}"
    :ok = BF.ws_send_ping(session, payload)
    {:ok, opcode, pong, session1} = BF.ws_recv_frame(session, 5_000)

    assert opcode == 0xA, "Expected pong (0xA), got opcode #{inspect(opcode)}"
    assert pong == payload

    :ok = BF.ws_send_close(session1, 1000, "")
    {:ok, 0x8, _close_payload, _} = BF.ws_recv_frame(session1, 5_000)
    BF.ws_close_session(session1)
    Task.await(server_task, 10_000)
  end

  test "client-initiated close handshake propagates through CONNECT-MITM" do
    {port, server_task} = BF.start_tls_ws_echo_upstream()
    {:ok, session} = BF.open_https_ws_session("localhost", port, "/ws")

    # Establish session with one round-trip first.
    :ok = BF.ws_send_text(session, "ping-then-close")
    {:ok, 0x1, "ping-then-close", session1} = BF.ws_recv_frame(session, 5_000)

    :ok = BF.ws_send_close(session1, 1000, "bye")
    {:ok, 0x8, _close_payload, session2} = BF.ws_recv_frame(session1, 5_000)

    # Server closed its half — next recv must surface :closed within a
    # short window. If the proxy left the client socket dangling that's
    # an FR-019j violation.
    case :ssl.recv(session2.socket, 0, 2_000) do
      {:error, :closed} ->
        :ok

      {:error, :timeout} ->
        flunk(
          "Upstream close did not propagate as TLS close within 2s — " <>
            "proxy is leaving the client socket dangling (FR-019j)."
        )

      {:ok, _data} ->
        flunk(
          "Received bytes after close handshake — proxy is forwarding " <>
            "data after WebSocket close frame (FR-019j)."
        )
    end

    BF.ws_close_session(session2)
    Task.await(server_task, 10_000)
  end
end

ExUnit.run()

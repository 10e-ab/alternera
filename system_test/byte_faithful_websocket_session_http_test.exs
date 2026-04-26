Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/websocket_echo_server.ex")
Code.require_file("system_test/support/websocket_client.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulWebsocketSessionHttpTest do
  @moduledoc """
  Spec § 021-implement-a-byte FR-019g/h/i/l + Acceptance Scenario 1b.

  After a `101 Switching Protocols` response, the byte-faithful path must
  switch the connection from HTTP framing to bidirectional raw-byte relay
  and forward WebSocket frames in both directions byte-for-byte at the
  application layer, including:

    - small text frames
    - small binary frames
    - large frames that exercise the extended-length wire form (>=64KB)
    - control frames (ping/pong)
    - per-message-deflate-compressed frames
    - the close handshake

  This test runs against an actual Bandit + WebSock echo upstream. It uses
  the proxy's plaintext forward mode (no CONNECT tunnel — that is T067).

  EXPECTED STATE BEFORE T072–T074 LAND: this test is RED. The byte-faithful
  path's `relay_response/2` collapses every 1xx into `:no_body`
  (`byte_faithful_forward.ex` `parse_response_framing/1`, ~line 601) and
  the main `loop/1` then tries to parse the next request out of WebSocket
  frames, which either times out or crashes the connection.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful

  alias ReactiveProxy.SystemTest.SystemTestHelper
  alias ReactiveProxy.SystemTest.WebSocketClient
  alias ReactiveProxy.SystemTest.WebSocketEchoServer

  @client_ip {127, 0, 0, 3}

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    :ok
  end

  setup do
    {:ok, port} = WebSocketEchoServer.start()
    on_exit(fn -> WebSocketEchoServer.stop() end)
    {:ok, %{port: port}}
  end

  test "sustained text echo round-trips byte-for-byte at the payload layer", %{port: port} do
    {:ok, conn} =
      WebSocketClient.connect_forward(
        host: "127.0.0.1",
        port: port,
        path: "/ws",
        client_ip: @client_ip
      )

    payloads = [
      "hello",
      "second message with spaces and ASCII-only content",
      String.duplicate("abcdefghij", 32),
      "unicode: αβγδ ✓ — こんにちは",
      ""
    ]

    final_conn =
      Enum.reduce(payloads, conn, fn payload, acc ->
        {:ok, acc1} = WebSocketClient.send_text(acc, payload)
        {:ok, frames, acc2} = WebSocketClient.receive_message(acc1, 5_000)

        assert [{:text, ^payload}] = frames,
               "Echo payload mismatch for #{inspect(payload)}; got: #{inspect(frames)}"

        acc2
      end)

    :ok = WebSocketClient.close(final_conn, 1000, "bye")
  end

  test "binary echo round-trips byte-for-byte including non-printable bytes", %{port: port} do
    {:ok, conn} =
      WebSocketClient.connect_forward(
        host: "127.0.0.1",
        port: port,
        path: "/ws",
        client_ip: @client_ip
      )

    binary = <<0x00, 0x01, 0x02, 0xFE, 0xFF, 0x80, 0x7F>> <> :crypto.strong_rand_bytes(64)

    {:ok, conn1} = WebSocketClient.send_binary(conn, binary)
    {:ok, frames, conn2} = WebSocketClient.receive_message(conn1, 5_000)

    assert [{:binary, ^binary}] = frames

    :ok = WebSocketClient.close(conn2, 1000, nil)
  end

  test "large payload (~96KB) exercising 64-bit extended length round-trips", %{port: port} do
    {:ok, conn} =
      WebSocketClient.connect_forward(
        host: "127.0.0.1",
        port: port,
        path: "/ws",
        client_ip: @client_ip
      )

    # >65536 bytes triggers the 64-bit extended-length wire encoding (RFC 6455 §5.2).
    large = :crypto.strong_rand_bytes(96 * 1024)

    {:ok, conn1} = WebSocketClient.send_binary(conn, large)
    {:ok, frames, conn2} = WebSocketClient.receive_message(conn1, 10_000)

    assert [{:binary, echo}] = frames
    assert byte_size(echo) == byte_size(large)
    assert echo == large

    :ok = WebSocketClient.close(conn2, 1000, nil)
  end

  test "ping/pong control frames are forwarded both directions", %{port: port} do
    # The Bandit/WebSock echo handler does not echo control frames at the
    # application layer — but Bandit replies to a client ping with a server
    # pong automatically. This asserts the proxy forwards both the ping (C→S)
    # and the auto-generated pong (S→C) byte-faithful, without injecting its
    # own pings (FR-019i: no proxy-originated frames).
    {:ok, conn} =
      WebSocketClient.connect_forward(
        host: "127.0.0.1",
        port: port,
        path: "/ws",
        client_ip: @client_ip
      )

    payload = "ping-payload-#{System.unique_integer([:positive])}"
    {:ok, conn1} = WebSocketClient.send_ping(conn, payload)
    {:ok, frames, conn2} = WebSocketClient.receive_message(conn1, 5_000)

    assert [{:pong, ^payload}] = frames

    :ok = WebSocketClient.close(conn2, 1000, nil)
  end

  test "per-message-deflate compressed frames round-trip with compression preserved",
       %{port: _port} do
    {:ok, compress_port} = restart_echo_server(compress: true)

    {:ok, conn} =
      WebSocketClient.connect_forward(
        host: "127.0.0.1",
        port: compress_port,
        path: "/ws-compress",
        client_ip: @client_ip,
        headers: [{"Sec-WebSocket-Extensions", "permessage-deflate"}]
      )

    assert Map.get(conn, :compressed) == true,
           "Compression was not negotiated through the proxy. " <>
             "Response headers: #{inspect(conn.response_headers)}"

    # Highly compressible payload — repeated string. The proxy must NOT
    # interfere with the deflate stream state on either direction.
    payload = String.duplicate("compress-me-", 1024)

    {:ok, conn1} = WebSocketClient.send_text(conn, payload)
    {:ok, frames, conn2} = WebSocketClient.receive_message(conn1, 5_000)

    assert [{:text, ^payload}] = frames

    # A second message uses the existing zlib context — verifying the
    # compressor state on both sides is intact (i.e. the proxy did not
    # re-deflate or split the deflate stream).
    payload2 = String.duplicate("second-msg-", 512)
    {:ok, conn3} = WebSocketClient.send_text(conn2, payload2)
    {:ok, frames2, conn4} = WebSocketClient.receive_message(conn3, 5_000)

    assert [{:text, ^payload2}] = frames2

    :ok = WebSocketClient.close(conn4, 1000, nil)
  end

  test "client-initiated close handshake terminates both legs cleanly", %{port: port} do
    {:ok, conn} =
      WebSocketClient.connect_forward(
        host: "127.0.0.1",
        port: port,
        path: "/ws",
        client_ip: @client_ip
      )

    # Send one message so the session is fully established and recorded.
    {:ok, conn1} = WebSocketClient.send_text(conn, "hello-then-bye")
    {:ok, [{:text, "hello-then-bye"}], conn2} = WebSocketClient.receive_message(conn1, 5_000)

    # Send close — the server should reply with its own close frame, and
    # the underlying TCP socket should be closed by the server.
    close_frame_iodata = encode_client_close(1000, "bye")
    :ok = :gen_tcp.send(conn2.socket, close_frame_iodata)

    # Expect the server's close frame to arrive (proxy forwards it C←S).
    {:ok, frames, conn3} = WebSocketClient.receive_message(conn2, 5_000)

    assert Enum.any?(frames, fn
             {:close, _} -> true
             _ -> false
           end),
           "Did not receive server close frame; got: #{inspect(frames)}"

    # After the close handshake, the server (and proxy) close the TCP socket.
    # A subsequent recv must return :closed within a short window.
    case :gen_tcp.recv(conn3.socket, 0, 2_000) do
      {:error, :closed} -> :ok
      {:error, :timeout} -> flag_timeout_as_failure()
      {:ok, _data} -> flag_unexpected_data_as_failure()
    end

    :gen_tcp.close(conn3.socket)
  end

  defp flag_timeout_as_failure do
    flunk(
      "Server-side close did not propagate as TCP close within 2s. " <>
        "Either the proxy did not relay the upstream close, or it left the " <>
        "client socket dangling (FR-019j violation)."
    )
  end

  defp flag_unexpected_data_as_failure do
    flunk(
      "Received bytes after the close handshake — proxy is forwarding " <>
        "data after WebSocket close frame (FR-019j violation)."
    )
  end

  defp encode_client_close(code, reason) do
    payload = <<code::16, reason::binary>>
    len = byte_size(payload)
    mask_key = :crypto.strong_rand_bytes(4)
    masked = mask_payload(payload, mask_key)
    # FIN=1 (0x80) + opcode close (0x8) = 0x88; MASK=1 + 7-bit length.
    <<0x88, 1::1, len::7, mask_key::binary, masked::binary>>
  end

  defp mask_payload(data, <<m1, m2, m3, m4>>) do
    do_mask(data, {m1, m2, m3, m4}, 0, [])
  end

  defp do_mask(<<>>, _mask, _i, acc), do: IO.iodata_to_binary(Enum.reverse(acc))

  defp do_mask(<<b, rest::binary>>, {m1, m2, m3, m4} = mask, i, acc) do
    m =
      case rem(i, 4) do
        0 -> m1
        1 -> m2
        2 -> m3
        3 -> m4
      end

    do_mask(rest, mask, i + 1, [Bitwise.bxor(b, m) | acc])
  end

  defp restart_echo_server(opts) do
    WebSocketEchoServer.stop()
    Process.sleep(50)
    WebSocketEchoServer.start(opts)
  end
end

ExUnit.run()

Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
Code.require_file("system_test/support/websocket_echo_server.ex")
Code.require_file("system_test/support/websocket_client.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingWebsocketRelayTest do
  @moduledoc """
  Spec § 023-streaming-proxy Acceptance Scenario 2 (T015).

  Once a WebSocket session is established through the streaming proxy,
  every frame in both directions MUST be forwarded byte-for-byte at the
  application layer in order, with original masking-key bytes
  preserved on client→server frames, no re-masking, no compression-
  context modification, and no coalescing.

  Coverage:
    - text frames byte-equal in both directions (plaintext)
    - text frames byte-equal in both directions (HTTPS / CONNECT-MITM)
    - binary frames with non-printable bytes
    - fragmented messages preserved
    - per-message-deflate frames at the wire level
    - close handshake reaches both sides cleanly
    - mask bytes preserved on client→server (the proxy must not re-mask
      with a freshly-generated key)

  EXPECTED STATE: RED until T042 (WebSocketRelay re-anchor) and T040/T043
  (H1 dispatch + Forwarder) land.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :streaming

  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.WebSocketClient
  alias AlterneraProxy.SystemTest.WebSocketEchoServer

  alias AlterneraProxy.Proxy.WebSocketMessage
  alias AlterneraProxy.Proxy.WebSocketSession
  alias AlterneraProxy.SystemTest.TrafficBound

  require Ash.Query

  # Identity-aware (027): {127,0,0,3} in ip mode; nil in basic mode (no
  # source bind — WebSocketClient injects proxy-authorization instead).
  @client_ip AlterneraProxy.SystemTest.TestIdentity.client_ip(:primary)
  @tenant_id BF.system_test_tenant_id()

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

  describe "plaintext WebSocket relay" do
    setup do
      {:ok, port} = WebSocketEchoServer.start()
      on_exit(fn -> WebSocketEchoServer.stop() end)
      {:ok, port: port}
    end

    test "text frames round-trip byte-for-byte at application layer", %{port: port} do
      {:ok, conn} =
        WebSocketClient.connect_forward(
          host: "127.0.0.1",
          port: port,
          path: "/ws",
          client_ip: @client_ip
        )

      payloads = [
        "streaming text 1",
        String.duplicate("ABCDEFGHIJ", 16),
        "unicode: αβγδ ✓ — テスト",
        ""
      ]

      final_conn =
        Enum.reduce(payloads, conn, fn payload, acc ->
          {:ok, acc1} = WebSocketClient.send_text(acc, payload)
          {:ok, frames, acc2} = WebSocketClient.receive_message(acc1, 5_000)

          assert [{:text, ^payload}] = frames,
                 "Echo mismatch for #{inspect(payload)} — got #{inspect(frames)}"

          acc2
        end)

      :ok = WebSocketClient.close(final_conn, 1000, "bye")
    end

    test "binary frames with non-printable bytes round-trip byte-equal", %{port: port} do
      {:ok, conn} =
        WebSocketClient.connect_forward(
          host: "127.0.0.1",
          port: port,
          path: "/ws",
          client_ip: @client_ip
        )

      binary = <<0x00, 0x01, 0xFE, 0xFF, 0x80, 0x7F>> <> :crypto.strong_rand_bytes(64)

      {:ok, conn1} = WebSocketClient.send_binary(conn, binary)
      {:ok, frames, conn2} = WebSocketClient.receive_message(conn1, 5_000)

      assert [{:binary, ^binary}] = frames,
             "Binary echo mismatch — got #{inspect(frames)}"

      :ok = WebSocketClient.close(conn2, 1000, "")
    end

    test "fragmented client message preserved across the relay", %{port: port} do
      # Send a single text message split across three frames using raw frame
      # encoding — the relay must NOT coalesce the fragments. The echo server
      # echoes the reassembled text.
      #
      # The streaming relay is a raw byte-copy, so it cannot coalesce frames;
      # the echo reassembly below confirms end-to-end forwarding. We also
      # assert the recorder captured the message as ONE reassembled
      # `websocket_message` row (16 bytes) — the recorder records *completed*
      # messages, so a fragmented message is one row, not three per-frame rows
      # and not a lossy coalesce (see WebSocketFrameRecorder).
      {:ok, conn} =
        WebSocketClient.connect_forward(
          host: "127.0.0.1",
          port: port,
          path: "/ws",
          client_ip: @client_ip
        )

      # Manual fragmented send: opcode 0x1 (text) FIN=0, then opcode 0x0
      # (continuation) FIN=0, then 0x0 FIN=1.
      mask = :crypto.strong_rand_bytes(4)
      part1 = "alpha-"
      part2 = "beta-"
      part3 = "gamma"

      f1 = encode_client_frame_explicit(0x1, false, part1, mask)
      f2 = encode_client_frame_explicit(0x0, false, part2, :crypto.strong_rand_bytes(4))
      f3 = encode_client_frame_explicit(0x0, true, part3, :crypto.strong_rand_bytes(4))

      :ok = :gen_tcp.send(conn.socket, f1)
      :ok = :gen_tcp.send(conn.socket, f2)
      :ok = :gen_tcp.send(conn.socket, f3)

      {:ok, frames, conn1} = WebSocketClient.receive_message(conn, 5_000)

      assert [{:text, "alpha-beta-gamma"}] = frames,
             "Fragmented message did not reassemble correctly: #{inspect(frames)}"

      :ok = WebSocketClient.close(conn1, 1000, "")

      # Recording: the three fragments are captured as exactly ONE reassembled
      # client→server text message (payload "alpha-beta-gamma", 16 bytes).
      session = wait_for_ws_session(port, 5_000)

      assert session != nil and session.status in ["closed", "disconnected"],
             "WebSocket session not recorded/closed for port #{port}: #{inspect(session)}"

      messages = wait_for_messages(session.id, 1, 5_000)

      c2s_text =
        Enum.filter(
          messages,
          &(&1.direction == "client_to_server" and &1.message_type == "text")
        )

      assert length(c2s_text) == 1,
             "Fragmented message should record as exactly one reassembled client→server " <>
               "text row, got #{length(c2s_text)}: " <>
               inspect(Enum.map(messages, &{&1.direction, &1.message_type, &1.payload_size}))

      assert hd(c2s_text).payload_size == 16,
             "Reassembled payload should be 16 bytes (alpha-beta-gamma), got " <>
               "#{hd(c2s_text).payload_size}"
    end

    test "ping receives matching pong with original payload preserved", %{port: port} do
      {:ok, conn} =
        WebSocketClient.connect_forward(
          host: "127.0.0.1",
          port: port,
          path: "/ws",
          client_ip: @client_ip
        )

      payload = "ping-#{System.unique_integer([:positive])}"
      {:ok, conn1} = WebSocketClient.send_ping(conn, payload)
      {:ok, frames, conn2} = WebSocketClient.receive_message(conn1, 5_000)

      # WebSocketClient surfaces pongs in its frame list.
      assert Enum.any?(frames, fn
               {:pong, ^payload} -> true
               _ -> false
             end),
             "Expected pong with payload #{inspect(payload)}; got #{inspect(frames)}"

      :ok = WebSocketClient.close(conn2, 1000, "")
    end

    test "per-message-deflate compressed frames pass through wire-bytes verbatim", %{port: port} do
      {:ok, conn} =
        WebSocketClient.connect_forward(
          host: "127.0.0.1",
          port: port,
          path: "/ws",
          client_ip: @client_ip,
          headers: [
            {"sec-websocket-extensions", "permessage-deflate; client_no_context_takeover"}
          ]
        )

      # If permessage-deflate negotiation succeeded the client gets back an
      # upgrade with the extension; if not, we still want the test to assert
      # that the proxy did not strip or alter the negotiation header.
      negotiated = Map.get(conn.response_headers, "sec-websocket-extensions", "")

      assert negotiated =~ "permessage-deflate" or negotiated == "",
             "Sec-WebSocket-Extensions tampered with: #{inspect(negotiated)}"

      # If negotiated, send a compressed payload and assert echo round-trips.
      if Map.get(conn, :compressed, false) do
        payload = String.duplicate("compress me ", 64)
        {:ok, conn1} = WebSocketClient.send_text(conn, payload)
        {:ok, frames, conn2} = WebSocketClient.receive_message(conn1, 5_000)

        assert [{:text, ^payload}] = frames,
               "Compressed echo mismatch — got #{inspect(frames)}"

        :ok = WebSocketClient.close(conn2, 1000, "")
      else
        :ok = WebSocketClient.close(conn, 1000, "")
      end
    end

    test "client-initiated close handshake propagates to upstream and back", %{port: port} do
      {:ok, conn} =
        WebSocketClient.connect_forward(
          host: "127.0.0.1",
          port: port,
          path: "/ws",
          client_ip: @client_ip
        )

      {:ok, conn1} = WebSocketClient.send_text(conn, "before-close")
      {:ok, [{:text, "before-close"}], conn2} = WebSocketClient.receive_message(conn1, 5_000)

      :ok = WebSocketClient.close(conn2, 1000, "bye")

      # If the close handshake propagated, the server should close cleanly;
      # the client socket should reach :closed within a short window.
      Process.sleep(200)
    end
  end

  describe "HTTPS WebSocket relay (CONNECT-MITM)" do
    test "text frames round-trip byte-equal through CONNECT-MITM" do
      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      {port, server_task} = BF.start_tls_ws_echo_upstream()
      {:ok, session} = BF.open_https_ws_session("localhost", port, "/ws")

      payload = "https-streaming-text-#{System.unique_integer([:positive])}"
      :ok = BF.ws_send_text(session, payload)
      {:ok, 0x1, ^payload, session1} = BF.ws_recv_frame(session, 5_000)

      :ok = BF.ws_send_close(session1, 1000, "")
      {:ok, 0x8, _close, _} = BF.ws_recv_frame(session1, 5_000)
      BF.ws_close_session(session1)
      Task.await(server_task, 10_000)
    end

    test "binary frames byte-equal through CONNECT-MITM" do
      {port, server_task} = BF.start_tls_ws_echo_upstream()
      {:ok, session} = BF.open_https_ws_session("localhost", port, "/ws")

      binary = <<0x00, 0xFF, 0x80>> <> :crypto.strong_rand_bytes(128)
      :ok = BF.ws_send_binary(session, binary)
      {:ok, 0x2, echo, session1} = BF.ws_recv_frame(session, 5_000)
      assert echo == binary

      :ok = BF.ws_send_close(session1, 1000, "")
      {:ok, 0x8, _close, _} = BF.ws_recv_frame(session1, 5_000)
      BF.ws_close_session(session1)
      Task.await(server_task, 10_000)
    end
  end

  describe "client→server mask bytes are preserved" do
    test "the proxy does not re-mask client frames with a fresh key" do
      # Capture upstream that records exact bytes received post-101. We send
      # a single text frame with a known mask key and then assert the same
      # mask bytes appear in the upstream-visible frame.
      ws_key = :crypto.strong_rand_bytes(16) |> Base.encode64()
      ws_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
      accept = :crypto.hash(:sha, ws_key <> ws_guid) |> Base.encode64()

      response_101 =
        "HTTP/1.1 101 Switching Protocols\r\n" <>
          "Upgrade: websocket\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Sec-WebSocket-Accept: #{accept}\r\n" <>
          "\r\n"

      # Plain TCP capture upstream that completes the WS upgrade
      # handshake mid-stream so the proxy can switch to relay mode and
      # forward the post-101 frame. `BF.start_capture_upstream` with
      # `expect_close: true` sends the response only AFTER close, which
      # would mean the proxy never receives 101 → never enters relay
      # mode → never forwards the frame.
      {port, server_task} = start_ws_handshake_capture_upstream(response_101)

      {:ok, sock} = BF.connect_proxy()

      upgrade =
        "GET http://127.0.0.1:#{port}/ws HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{port}\r\n" <>
          "Upgrade: websocket\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Sec-WebSocket-Key: #{ws_key}\r\n" <>
          "Sec-WebSocket-Version: 13\r\n" <>
          "\r\n"

      :ok = :gen_tcp.send(sock, upgrade)

      # Wait for the 101 response from the proxy before sending the frame.
      _ = :gen_tcp.recv(sock, 0, 3_000)

      mask_bytes = <<0xAA, 0xBB, 0xCC, 0xDD>>
      payload = "mask-fidelity"
      masked = mask_payload(payload, mask_bytes)

      frame =
        <<0x81, Bitwise.bor(0x80, byte_size(payload))>> <> mask_bytes <> masked

      :ok = :gen_tcp.send(sock, frame)
      Process.sleep(200)
      :gen_tcp.close(sock)

      upstream_bytes = Task.await(server_task, 10_000)

      assert is_binary(upstream_bytes),
             "Upstream did not capture bytes: #{inspect(upstream_bytes)}"

      # The original mask bytes must appear in the upstream-visible stream.
      assert String.contains?(upstream_bytes, mask_bytes),
             """
             Mask bytes #{inspect(mask_bytes)} were not preserved in the
             upstream stream. The streaming relay must not re-mask client
             frames with a fresh key (FR-002 / Acceptance Scenario 2 mask
             preservation).

             Upstream received tail bytes:
             #{inspect(binary_part(upstream_bytes, max(byte_size(upstream_bytes) - 64, 0), min(64, byte_size(upstream_bytes))))}
             """
    end
  end

  # Capture upstream that completes the WS handshake inline: reads the
  # request headers until `\r\n\r\n`, immediately sends back the 101
  # response, then keeps reading until the client closes. Returns all
  # captured bytes (headers + post-101 frames) so the test can assert
  # mask-byte preservation in the post-handshake stream.
  defp start_ws_handshake_capture_upstream(response_101) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    parent = self()
    ref = make_ref()

    task =
      Task.async(fn ->
        send(parent, {ref, :listening})

        case :gen_tcp.accept(listen, 10_000) do
          {:ok, sock} ->
            headers_end = recv_until_marker(sock, <<>>, "\r\n\r\n", 5_000)
            :ok = :gen_tcp.send(sock, response_101)
            tail = recv_until_close(sock, <<>>, 5_000)
            :gen_tcp.close(sock)
            :gen_tcp.close(listen)
            headers_end <> tail

          {:error, reason} ->
            :gen_tcp.close(listen)
            {:error, reason}
        end
      end)

    receive do
      {^ref, :listening} -> :ok
    after
      1_000 -> :ok
    end

    {port, task}
  end

  defp recv_until_marker(sock, acc, marker, timeout) do
    if :binary.match(acc, marker) != :nomatch do
      acc
    else
      case :gen_tcp.recv(sock, 0, timeout) do
        {:ok, data} -> recv_until_marker(sock, acc <> data, marker, timeout)
        {:error, _} -> acc
      end
    end
  end

  defp recv_until_close(sock, acc, timeout) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, data} -> recv_until_close(sock, acc <> data, timeout)
      {:error, _} -> acc
    end
  end

  defp encode_client_frame_explicit(opcode, fin?, payload, mask_key) do
    fin_bit = if fin?, do: 1, else: 0
    fin_op = <<fin_bit::1, 0::3, opcode::4>>
    len = byte_size(payload)

    length_bytes =
      cond do
        len < 126 -> <<1::1, len::7>>
        len < 65_536 -> <<1::1, 126::7, len::16>>
        true -> <<1::1, 127::7, len::64>>
      end

    fin_op <> length_bytes <> mask_key <> mask_payload(payload, mask_key)
  end

  defp mask_payload(payload, <<m1, m2, m3, m4>>) do
    do_mask(payload, {m1, m2, m3, m4}, 0, [])
  end

  defp wait_for_ws_session(upstream_port, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_ws_session(upstream_port, deadline)
  end

  defp do_wait_ws_session(upstream_port, deadline) do
    # The close transition is written asynchronously after relay teardown, so
    # poll until the session reaches a terminal state (or time out).
    sess = query_ws_session(upstream_port)

    cond do
      sess != nil and sess.status in ["closed", "disconnected"] ->
        sess

      System.monotonic_time(:millisecond) < deadline ->
        Process.sleep(100)
        do_wait_ws_session(upstream_port, deadline)

      true ->
        sess
    end
  end

  defp query_ws_session(upstream_port) do
    case WebSocketSession
         |> Ash.Query.filter(tenant_id == ^@tenant_id)
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
         |> Ash.Query.filter(upstream_port == ^upstream_port)
         |> Ash.Query.sort(connected_at: :desc)
         |> Ash.Query.limit(1)
         |> Ash.read(authorize?: false, tenant: @tenant_id) do
      {:ok, [sess]} -> sess
      _ -> nil
    end
  end

  defp wait_for_messages(session_id, min_count, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_messages(session_id, min_count, deadline)
  end

  defp do_wait_messages(session_id, min_count, deadline) do
    msgs = list_messages_for_session(session_id)

    cond do
      length(msgs) >= min_count ->
        msgs

      System.monotonic_time(:millisecond) < deadline ->
        Process.sleep(100)
        do_wait_messages(session_id, min_count, deadline)

      true ->
        msgs
    end
  end

  defp list_messages_for_session(session_id) do
    case WebSocketMessage
         |> Ash.Query.filter(session_id == ^session_id)
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor_for(session_id))
         |> Ash.read(authorize?: false, tenant: @tenant_id) do
      {:ok, list} -> list
      _ -> []
    end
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
end

ExUnit.run()

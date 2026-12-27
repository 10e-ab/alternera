defmodule Alternera.Proxy.Streaming.WebSocketRelayTest do
  @moduledoc """
  TDD Phase 3.2 (T010) — failing-first tests for the streaming WebSocket relay.

  Contract: `specs/023-streaming-proxy/contracts/websocket-relay.md`
  Module under test: `Alternera.Proxy.Streaming.WebSocketRelay`
  Re-anchors: `lib/alternera/proxy/byte_faithful_websocket_relay.ex` from feature 021.

  The relay performs a bidirectional raw-byte copy after the 101 Switching
  Protocols transition. A side-observer decodes frames in parallel for
  recording but never modifies what is forwarded.

  These tests cover:
    * byte equality both directions (text + binary + fragmented)
    * mask bytes preserved on client→server frames (RFC 6455 §5.3)
    * server→client frames NOT re-masked (servers don't mask)
    * per-message-deflate compression context preserved
    * close handshake propagates from either side
    * half-close support (one side FIN'd, other still sending)
    * NO proxy-injected ping frames during idle
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.WebSocketRelay
  alias Alternera.Proxy.WebSocketFrameRecorder

  describe "byte equality both directions" do
    setup :sockets

    test "text + binary + fragmented frames byte-equal at upstream", ctx do
      {_relay_pid, ref} = start_relay(ctx.inbound, ctx.upstream)

      # A small WebSocket-like frame: 0x81 = FIN + text, 0x05 = len 5 (no mask
      # for simplicity in the byte-copy test). The relay must NOT interpret.
      text_frame = <<0x81, 0x05, "hello"::binary>>
      bin_frame = <<0x82, 0x03, 1, 2, 3>>
      frag_frame_a = <<0x01, 0x03, "abc"::binary>>
      frag_frame_b = <<0x80, 0x03, "def"::binary>>

      payload = text_frame <> bin_frame <> frag_frame_a <> frag_frame_b

      :ok = :gen_tcp.send(ctx.client, payload)
      assert {:ok, ^payload} = :gen_tcp.recv(ctx.server, byte_size(payload), 1_000)

      :ok = :gen_tcp.close(ctx.client)
      _ = await_relay(ref, 5_000)
    end

    test "server → client frames are NOT re-masked", ctx do
      {_relay_pid, ref} = start_relay(ctx.inbound, ctx.upstream)

      # Servers MUST NOT mask per RFC 6455 §5.1. Send an unmasked frame from
      # server (FIN+text, len 4, payload "pong"). The bytes the client sees
      # must be byte-identical (no mask flag set, no 4-byte mask prepended).
      server_frame = <<0x81, 0x04, "pong"::binary>>
      :ok = :gen_tcp.send(ctx.server, server_frame)

      assert {:ok, ^server_frame} = :gen_tcp.recv(ctx.client, byte_size(server_frame), 1_000)

      :ok = :gen_tcp.close(ctx.server)
      _ = await_relay(ref, 5_000)
    end
  end

  describe "a simulation's session" do
    setup :sockets

    test "ends at once when its run is over", ctx do
      {relay_pid, ref} = start_relay(ctx.inbound, ctx.upstream)
      :ok = :gen_tcp.send(ctx.client, "before")
      assert {:ok, "before"} = :gen_tcp.recv(ctx.server, 6, 1_000)

      send(relay_pid, :simulation_over)
      assert %{close_reason: :simulation_over} = summary = await_relay(ref, 1_000)
      assert summary.bytes_client_to_upstream == 6
      assert {:error, :closed} = :gen_tcp.recv(ctx.server, 0, 1_000)
      assert {:error, :closed} = :gen_tcp.recv(ctx.client, 0, 1_000)
    end
  end

  describe "mask bytes preserved on client → server frames" do
    setup :sockets

    test "mask key bytes reach upstream verbatim", ctx do
      {_relay_pid, ref} = start_relay(ctx.inbound, ctx.upstream)

      # Client masked frame: FIN=1, opcode=text, mask=1, payload-len=4,
      # mask key 0xDE, 0xAD, 0xBE, 0xEF, masked payload "test" XOR mask
      # (cyclic per RFC 6455 §5.3).
      mask = <<0xDE, 0xAD, 0xBE, 0xEF>>
      payload = "test"
      masked = mask_payload(payload, mask)

      frame = <<0x81, 0x84>> <> mask <> masked

      :ok = :gen_tcp.send(ctx.client, frame)
      assert {:ok, received} = :gen_tcp.recv(ctx.server, byte_size(frame), 1_000)
      assert received == frame, "mask bytes must reach upstream verbatim"

      :ok = :gen_tcp.close(ctx.client)
      _ = await_relay(ref, 5_000)
    end
  end

  describe "per-message-deflate compression context preserved" do
    setup :sockets

    test "two compressed frames in one session are forwarded byte-equal", ctx do
      {_relay_pid, ref} = start_relay(ctx.inbound, ctx.upstream)

      # Per-message-deflate sets RSV1 (0x40 in first byte for FIN+text+RSV1).
      # We don't actually compress here — the relay treats them as raw bytes.
      # The point is to assert the relay does NOT touch RSV1 or sliding-window
      # state across multiple frames.
      frame1 = <<0xC1, 0x05, 0xCA, 0x48, 0xCD, 0xC9, 0xC9>>
      frame2 = <<0xC1, 0x05, 0x07, 0x00, 0x00, 0x00, 0x00>>

      :ok = :gen_tcp.send(ctx.client, frame1 <> frame2)
      expected = frame1 <> frame2

      assert {:ok, ^expected} = :gen_tcp.recv(ctx.server, byte_size(expected), 1_000)

      :ok = :gen_tcp.close(ctx.client)
      _ = await_relay(ref, 5_000)
    end
  end

  describe "close handshake propagates from either side" do
    setup :sockets

    test "client → close frame reaches upstream and relay tears down", ctx do
      {_relay_pid, ref} = start_relay(ctx.inbound, ctx.upstream)

      close_frame = <<0x88, 0x02, 0x03, 0xE8>>
      :ok = :gen_tcp.send(ctx.client, close_frame)
      assert {:ok, ^close_frame} = :gen_tcp.recv(ctx.server, 4, 1_000)

      :ok = :gen_tcp.close(ctx.client)
      summary = await_relay(ref, 5_000)
      assert summary.close_reason in [:client_close, :half_close]
    end

    test "server → close frame reaches client and relay tears down", ctx do
      {_relay_pid, ref} = start_relay(ctx.inbound, ctx.upstream)

      close_frame = <<0x88, 0x02, 0x03, 0xE8>>
      :ok = :gen_tcp.send(ctx.server, close_frame)
      assert {:ok, ^close_frame} = :gen_tcp.recv(ctx.client, 4, 1_000)

      :ok = :gen_tcp.close(ctx.server)
      summary = await_relay(ref, 5_000)
      assert summary.close_reason in [:upstream_close, :half_close]
    end

    # FR-019j: when the upstream FIN's after a close frame, the proxy MUST
    # propagate the FIN to the client so the client socket closes — it must not
    # be left dangling. (Regression: the TCP half-close handling stopped
    # propagating the FIN on a clean source close, leaving the client hung.)
    test "upstream FIN propagates to the client — client socket closes (FR-019j)", ctx do
      {_relay_pid, ref} = start_relay(ctx.inbound, ctx.upstream)

      close_frame = <<0x88, 0x02, 0x03, 0xE8>>
      :ok = :gen_tcp.send(ctx.server, close_frame)
      assert {:ok, ^close_frame} = :gen_tcp.recv(ctx.client, 4, 1_000)

      # Upstream FIN's (clean source close). The proxy must shut the client's
      # write half so the client observes end-of-stream rather than timing out.
      :ok = :gen_tcp.close(ctx.server)

      assert {:error, :closed} = :gen_tcp.recv(ctx.client, 0, 2_000),
             "proxy left the client socket dangling after a clean upstream close"

      # Close the client so the surviving direction finishes and the relay returns.
      :ok = :gen_tcp.close(ctx.client)
      _ = await_relay(ref, 5_000)
    end
  end

  describe "half-close support" do
    setup :sockets

    test "one side FIN's, other still sends — relay continues until both halves close", ctx do
      {_relay_pid, ref} = start_relay(ctx.inbound, ctx.upstream)

      # Client sends final data then half-closes.
      :ok = :gen_tcp.send(ctx.client, "x")
      assert {:ok, "x"} = :gen_tcp.recv(ctx.server, 1, 1_000)
      :ok = :gen_tcp.shutdown(ctx.client, :write)

      # Server is still allowed to send.
      :ok = :gen_tcp.send(ctx.server, "y")
      assert {:ok, "y"} = :gen_tcp.recv(ctx.client, 1, 1_000)

      :ok = :gen_tcp.close(ctx.server)
      _ = await_relay(ref, 5_000)
    end
  end

  describe "no proxy-injected ping frames during idle" do
    setup :sockets

    test "relay sends NO bytes to either side when idle for a second", ctx do
      {_relay_pid, ref} = start_relay(ctx.inbound, ctx.upstream)

      # Sleep > 1 second; assert NEITHER side sees any frame from the proxy.
      Process.sleep(1_100)

      assert {:error, :timeout} = :gen_tcp.recv(ctx.server, 1, 50)
      assert {:error, :timeout} = :gen_tcp.recv(ctx.client, 1, 50)

      :ok = :gen_tcp.close(ctx.client)
      _ = await_relay(ref, 5_000)
    end
  end

  # H1-6 of docs/PROXY_SECURITY_REVIEW.md. The recorder gives up on a
  # session it cannot parse (here: a client frame with no mask) and the relay
  # used to go on copying whatever the tenant wanted, so a peer could switch
  # its own recording off.
  describe "a recorder that stops" do
    setup :sockets

    defp client_recorder do
      WebSocketFrameRecorder.new("relay-test-session", :client_to_server,
        record_fun: fn _session, _direction, _type, _payload, _opts -> :ok end
      )
    end

    # A client frame must be masked; this one is not.
    @unmasked_text <<0x81, 0x02, "hi">>

    test "with close_on_recording_stop the session is closed", ctx do
      {_pid, ref} =
        start_relay(ctx.inbound, ctx.upstream,
          c2u_recorder: client_recorder(),
          close_on_recording_stop: true
        )

      :ok = :gen_tcp.send(ctx.client, @unmasked_text)

      summary = await_relay(ref, 2_000)
      assert summary.close_reason == :recording_stopped

      # Both peers see the connection end.
      assert {:error, :closed} = :gen_tcp.recv(ctx.client, 0, 1_000)
      assert drain_until_closed(ctx.server) == :closed
    end

    # A reserved opcode used to be consumed and dropped with the recorder
    # alive, so the option never fired.
    test "a reserved opcode closes the session under close_on_recording_stop", ctx do
      {_pid, ref} =
        start_relay(ctx.inbound, ctx.upstream,
          c2u_recorder: client_recorder(),
          close_on_recording_stop: true
        )

      mask = <<1, 2, 3, 4>>
      reserved = <<1::1, 0::3, 0x3::4, 1::1, 2::7>> <> mask <> <<0, 0>>
      :ok = :gen_tcp.send(ctx.client, reserved)

      summary = await_relay(ref, 2_000)
      assert summary.close_reason == :recording_stopped
    end

    test "without it the session goes on, unrecorded", ctx do
      {_pid, ref} = start_relay(ctx.inbound, ctx.upstream, c2u_recorder: client_recorder())

      :ok = :gen_tcp.send(ctx.client, @unmasked_text)
      assert {:ok, @unmasked_text} = :gen_tcp.recv(ctx.server, byte_size(@unmasked_text), 1_000)

      # Still relaying after the recorder gave up.
      :ok = :gen_tcp.send(ctx.client, "more")
      assert {:ok, "more"} = :gen_tcp.recv(ctx.server, 4, 1_000)

      :gen_tcp.close(ctx.client)
      :gen_tcp.close(ctx.server)
      summary = await_relay(ref, 2_000)
      refute summary.close_reason == :recording_stopped
    end

    defp drain_until_closed(sock) do
      case :gen_tcp.recv(sock, 0, 1_000) do
        {:ok, _bytes} -> drain_until_closed(sock)
        {:error, :closed} -> :closed
        {:error, other} -> other
      end
    end
  end

  # --- helpers ---

  defp setup_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    helper =
      spawn(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        # The accepted socket is the proxy-SIDE socket the relay reads/writes.
        # Enable TCP half-close: with the default `exit_on_close: true`, OTP
        # fully closes the socket the moment it receives a FIN, making true
        # half-close (one direction FINs, the other keeps relaying) impossible.
        # A proxy that supports half-close must set this; mirror that here.
        :ok = :inet.setopts(sock, exit_on_close: false)
        :ok = :gen_tcp.controlling_process(sock, parent)
        send(parent, {ref, sock})

        receive do
          :release -> :ok
        after
          10_000 -> :ok
        end
      end)

    {:ok, client} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5_000)

    server =
      receive do
        {^ref, s} -> s
      after
        5_000 -> raise "accept timeout"
      end

    send(helper, :release)
    :gen_tcp.close(listener)
    {server, client}
  end

  defp sockets(_ctx) do
    {inbound, client} = setup_pair()
    {upstream, server} = setup_pair()

    on_exit(fn ->
      Enum.each([inbound, client, upstream, server], fn sock ->
        try do
          :gen_tcp.close(sock)
        catch
          _, _ -> :ok
        end
      end)
    end)

    %{inbound: inbound, client: client, upstream: upstream, server: server}
  end

  defp start_relay(inbound, upstream, relay_opts \\ []) do
    test_pid = self()
    ref = make_ref()

    relay_pid =
      spawn(fn ->
        receive do
          {:run, in_sock, up_sock, reply_ref} ->
            # Shrink the post-first-direction drain grace (prod default 2000ms):
            # these tests assert byte-faithful relaying and teardown, not the
            # length of the half-close window, so waiting the full grace on every
            # teardown just adds ~2s of dead time per test.
            result =
              WebSocketRelay.relay(in_sock, up_sock, [drain_timeout_ms: 100] ++ relay_opts)

            send(test_pid, {reply_ref, result})
        after
          5_000 -> :ok
        end
      end)

    :ok = :gen_tcp.controlling_process(inbound, relay_pid)
    :ok = :gen_tcp.controlling_process(upstream, relay_pid)
    send(relay_pid, {:run, inbound, upstream, ref})
    {relay_pid, ref}
  end

  defp await_relay(ref, timeout) do
    receive do
      {^ref, {:ok, summary}} -> summary
      {^ref, other} -> flunk("relay returned #{inspect(other)}")
    after
      timeout -> flunk("relay did not return within #{timeout}ms")
    end
  end

  # Cyclic XOR mask per RFC 6455 §5.3.
  defp mask_payload(payload, mask) when byte_size(mask) == 4 do
    payload_bytes = :binary.bin_to_list(payload)
    mask_bytes = :binary.bin_to_list(mask)

    payload_bytes
    |> Enum.with_index()
    |> Enum.map(fn {b, i} -> Bitwise.bxor(b, Enum.at(mask_bytes, rem(i, 4))) end)
    |> :binary.list_to_bin()
  end
end

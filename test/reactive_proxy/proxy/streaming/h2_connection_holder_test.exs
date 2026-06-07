defmodule ReactiveProxy.Proxy.Streaming.H2ConnectionHolderTest do
  use ExUnit.Case, async: true
  import Bitwise, only: [|||: 2]

  alias ReactiveProxy.Proxy.Streaming.{H2ConnectionHolder, H2FrameRouter, H2HpackCodecPair}

  # ── helpers ────────────────────────────────────────────────────────────

  # The holder owns one end of a loopback TCP pair (the "upstream socket"
  # from the holder's perspective). The test process owns the other end
  # and acts as the upstream H2 server peer — it reads frames the holder
  # sends and writes frames the holder receives.
  defp loopback_pair_with_holder(opts \\ []) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, peer_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    holder_sock =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "loopback accept timeout"
      end

    holder_opts =
      [
        upstream_socket: holder_sock,
        tenant_id: "test-tenant",
        host: "upstream.example",
        port: 443,
        scheme: :https,
        defer_activate: true,
        idle_close_ms: 60_000
      ] ++ opts

    {:ok, holder} = H2ConnectionHolder.start_link(holder_opts)
    :ok = :gen_tcp.controlling_process(holder_sock, holder)
    :ok = H2ConnectionHolder.activate(holder)

    {holder, peer_sock}
  end

  # Per-test peer-side parse state. The router buffers partial reads AND
  # parsed-but-unconsumed frames across calls so multiple frames sent in
  # one TCP write are dispensed one at a time.
  defp peer_state,
    do: %{router: H2FrameRouter.new(), pending: [], hpack_dec: H2HpackCodecPair.new(4096, 4096)}

  defp recv_one_frame(_peer_sock, %{pending: [frame | rest]} = state) do
    {frame, %{state | pending: rest}}
  end

  defp recv_one_frame(peer_sock, %{pending: []} = state) do
    case :gen_tcp.recv(peer_sock, 0, 1_000) do
      {:ok, bytes} ->
        {:ok, frames, new_router} = H2FrameRouter.feed(state.router, bytes)

        case frames do
          [frame | rest] -> {frame, %{state | router: new_router, pending: rest}}
          [] -> recv_one_frame(peer_sock, %{state | router: new_router})
        end

      other ->
        raise "frame recv failed: #{inspect(other)}"
    end
  end

  # Send a HEADERS frame with the given decoded headers, encoded by a
  # peer-side HPACK encoder we control.
  defp send_peer_headers(peer_sock, hpack, sid, decoded, end_stream?) do
    {:ok, header_block, new_hpack} = H2HpackCodecPair.encode(hpack, decoded)
    flags = 0x4 ||| if end_stream?, do: 0x1, else: 0
    frame = encode_frame(0x1, flags, sid, header_block)
    :ok = :gen_tcp.send(peer_sock, frame)
    new_hpack
  end

  defp send_peer_data(peer_sock, sid, payload, end_stream?) do
    flags = if end_stream?, do: 0x1, else: 0
    frame = encode_frame(0x0, flags, sid, payload)
    :ok = :gen_tcp.send(peer_sock, frame)
  end

  defp send_peer_goaway(peer_sock, last_id, error_code) do
    frame = encode_frame(0x7, 0, 0, <<0::1, last_id::31, error_code::32>>)
    :ok = :gen_tcp.send(peer_sock, frame)
  end

  defp encode_frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  # ── tests ──────────────────────────────────────────────────────────────

  describe "lifecycle" do
    test "start_link establishes holder with default capacity" do
      {holder, _peer} = loopback_pair_with_holder()

      assert {:ok, %{open_streams: 0, max_streams: 100, draining?: false}} =
               H2ConnectionHolder.capacity(holder)
    end

    test "peer-supplied initial settings override defaults" do
      {holder, _peer} =
        loopback_pair_with_holder(
          peer_settings: [
            max_concurrent_streams: 250,
            initial_window_size: 1_048_576,
            max_frame_size: 32_768
          ]
        )

      assert {:ok, %{max_streams: 250}} = H2ConnectionHolder.capacity(holder)
    end
  end

  describe "open_stream/3" do
    test "encodes HEADERS to upstream and registers caller" do
      {holder, peer} = loopback_pair_with_holder()

      headers = [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "upstream.example"},
        {":path", "/test"},
        {"user-agent", "holder-test/1"}
      ]

      assert {:ok, %{upstream_stream_id: 1, ref: ref}} =
               H2ConnectionHolder.open_stream(holder, headers, true)

      assert is_reference(ref)

      # Read the HEADERS frame off the peer socket.
      {frame, _ps} = recv_one_frame(peer, peer_state())
      assert {:headers, 1, true, true, header_block} = frame

      # Decode with a fresh peer-side decoder and verify field-set fidelity.
      {:ok, decoded, _} = H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), header_block)

      # Field set match (order may shift through HPACK static-table choices —
      # but holder MUST encode in the order given).
      assert decoded == headers

      assert {:ok, %{open_streams: 1}} = H2ConnectionHolder.capacity(holder)
    end

    test "delivers upstream HEADERS+DATA to caller mailbox" do
      {holder, peer} = loopback_pair_with_holder()
      peer_hpack = H2HpackCodecPair.new(4096, 4096)

      {:ok, %{upstream_stream_id: sid, ref: ref}} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          true
        )

      # Holder sent HEADERS — drain it from peer side.
      {_, _} = recv_one_frame(peer, peer_state())

      # Peer (acting as upstream server) sends response HEADERS, DATA, end_stream.
      _ = send_peer_headers(peer, peer_hpack, sid, [{":status", "200"}], false)
      send_peer_data(peer, sid, "hello world", true)

      assert_receive {:h2_stream, ^ref, {:headers, [{":status", "200"}], false}}, 1_000
      assert_receive {:h2_stream, ^ref, {:data, "hello world", true}}, 1_000

      # Stream auto-released on END_STREAM.
      Process.sleep(50)
      assert {:ok, %{open_streams: 0}} = H2ConnectionHolder.capacity(holder)
    end

    test "upstream HEADERS without END_HEADERS is a connection-level GOAWAY(PROTOCOL_ERROR)" do
      {holder, peer} = loopback_pair_with_holder()
      peer_hpack = H2HpackCodecPair.new(4096, 4096)

      {:ok, %{upstream_stream_id: sid, ref: _ref}} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          true
        )

      # Drain the HEADERS the holder sent on open.
      {_, _} = recv_one_frame(peer, peer_state())

      # Peer sends response HEADERS WITHOUT END_HEADERS (flags = 0) — the
      # start of a CONTINUATION sequence the holder doesn't support. Per
      # RFC 7540 §6.10 this is a connection error, NOT a stream error: the
      # holder must answer with GOAWAY(PROTOCOL_ERROR), not RST_STREAM.
      {:ok, block, _} = H2HpackCodecPair.encode(peer_hpack, [{":status", "200"}])
      :ok = :gen_tcp.send(peer, encode_frame(0x1, 0x0, sid, block))

      {frame, _ps} = recv_one_frame(peer, peer_state())
      assert {:goaway, _last_id, 0x1, _debug} = frame

      # Caller is told the whole connection closed (not just one stream reset).
      assert_receive {:h2_holder, ^holder,
                      {:closed, {:protocol_error, :continuation_unsupported}}},
                     1_000
    end
  end

  describe "send_data/3" do
    test "frames bytes verbatim and respects max_frame_size" do
      {holder, peer} =
        loopback_pair_with_holder(peer_settings: [max_frame_size: 64])

      {:ok, handle} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "POST"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          false
        )

      # Drain HEADERS frame.
      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)

      payload = String.duplicate("a", 200)
      assert :ok = H2ConnectionHolder.send_data(handle, payload, true)

      # Should arrive as 4 DATA frames (3×64 + 1×8) with end_stream on the last.
      {f1, ps} = recv_one_frame(peer, ps)
      assert {:data, sid, false, chunk1} = f1
      assert sid == handle.upstream_stream_id
      assert byte_size(chunk1) == 64
      {f2, ps} = recv_one_frame(peer, ps)
      assert {:data, ^sid, false, chunk2} = f2
      assert byte_size(chunk2) == 64
      {f3, ps} = recv_one_frame(peer, ps)
      assert {:data, ^sid, false, chunk3} = f3
      assert byte_size(chunk3) == 64
      {f4, _ps} = recv_one_frame(peer, ps)
      assert {:data, ^sid, true, chunk4} = f4
      assert byte_size(chunk4) == 8

      assert chunk1 <> chunk2 <> chunk3 <> chunk4 == payload
    end
  end

  describe "GOAWAY" do
    test "marks holder draining and delivers REFUSED_STREAM to over-limit streams" do
      {holder, peer} = loopback_pair_with_holder()
      peer_hpack = H2HpackCodecPair.new(4096, 4096)

      # Open three streams (ids 1, 3, 5).
      {:ok, h1} =
        H2ConnectionHolder.open_stream(holder, [{":method", "GET"}, {":path", "/1"}], true)

      {:ok, h2} =
        H2ConnectionHolder.open_stream(holder, [{":method", "GET"}, {":path", "/3"}], true)

      {:ok, h3} =
        H2ConnectionHolder.open_stream(holder, [{":method", "GET"}, {":path", "/5"}], true)

      assert h1.upstream_stream_id == 1
      assert h2.upstream_stream_id == 3
      assert h3.upstream_stream_id == 5

      # Drain three HEADERS frames sent by holder.
      Enum.reduce(1..3, peer_state(), fn _, ps ->
        {_, ps} = recv_one_frame(peer, ps)
        ps
      end)

      # Peer sends GOAWAY with last_stream_id = 3 (so streams 1 and 3 finish,
      # stream 5 is refused).
      send_peer_goaway(peer, 3, 0)

      ref3 = h3.ref

      assert_receive {:h2_holder, _holder, {:goaway, 3, 0}}, 1_000
      assert_receive {:h2_stream, ^ref3, {:rst_stream, 7}}, 1_000

      # Capacity reports draining now; stream 5 released, streams 1 and 3 still open.
      assert {:ok, %{draining?: true, open_streams: 2}} = H2ConnectionHolder.capacity(holder)

      # New open_stream rejected.
      assert {:error, :goaway} =
               H2ConnectionHolder.open_stream(holder, [{":method", "GET"}], true)

      # Complete streams 1 and 3 to drain the holder fully.
      _ = send_peer_headers(peer, peer_hpack, 1, [{":status", "200"}], true)
      _ = send_peer_headers(peer, peer_hpack, 3, [{":status", "200"}], true)
      Process.sleep(50)
    end
  end

  describe "reset_stream/2" do
    test "sends RST_STREAM upstream and releases slot" do
      {holder, peer} = loopback_pair_with_holder()

      {:ok, handle} =
        H2ConnectionHolder.open_stream(holder, [{":method", "GET"}, {":path", "/"}], true)

      # Drain the HEADERS the holder sent.
      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)

      :ok = H2ConnectionHolder.reset_stream(handle, 8)

      {frame, _} = recv_one_frame(peer, ps)
      assert {:rst_stream, sid, 8} = frame
      assert sid == handle.upstream_stream_id

      Process.sleep(50)
      assert {:ok, %{open_streams: 0}} = H2ConnectionHolder.capacity(holder)
    end
  end

  describe "backpressure buffering on flow-control exhaustion" do
    test "send_data buffers when stream window is exhausted; drains on WINDOW_UPDATE" do
      # Set the peer's initial_window_size and max_frame_size both
      # small. With max_frame_size=128 and initial_window_size=256, a
      # 1024-byte send produces 8 chunks of 128 — the first 2 (=256
      # bytes) go out, the remaining 6 (=768 bytes) buffer until
      # WINDOW_UPDATE.
      {holder, peer} =
        loopback_pair_with_holder(peer_settings: [initial_window_size: 256, max_frame_size: 128])

      {:ok, handle} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "POST"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          false
        )

      # Drain the HEADERS frame first.
      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)

      ref = handle.ref

      payload = String.duplicate("a", 1024)
      assert :ok = H2ConnectionHolder.send_data(handle, payload, true)

      # Caller (us — the test process) should receive :flow_paused.
      assert_receive {:h2_stream, ^ref, :flow_paused}, 500

      # Drain DATA frames. We should see exactly 256 bytes worth (2
      # frames of 128 each) before the holder hits the window cap and
      # starts buffering.
      {sent_so_far, ps, sid} = drain_data_no_end(peer, ps, "", nil)
      assert byte_size(sent_so_far) == 256
      assert sid == handle.upstream_stream_id

      # Grant 1024 more bytes via WINDOW_UPDATE.
      # WINDOW_UPDATE payload: 1 reserved bit + 31-bit increment = 4 bytes.
      window_update_frame = encode_frame(0x8, 0, sid, <<0::1, 1024::31>>)
      :ok = :gen_tcp.send(peer, window_update_frame)

      # Holder should drain the pending buffer and emit :flow_resumed.
      assert_receive {:h2_stream, ^ref, :flow_resumed}, 500

      {drained, _ps} = drain_data_until_end(peer, ps, sid, "")
      assert byte_size(drained) == 768
      assert sent_so_far <> drained == payload
    end
  end

  defp drain_data_until_end(sock, ps, sid, acc) do
    {frame, ps} = recv_one_frame(sock, ps)

    case frame do
      {:data, ^sid, true, payload} -> {acc <> payload, ps}
      {:data, ^sid, false, payload} -> drain_data_until_end(sock, ps, sid, acc <> payload)
      _ -> drain_data_until_end(sock, ps, sid, acc)
    end
  end

  # Read DATA frames (any sid, but record it on first read) until the
  # socket has no more bytes within the short timeout. Used when we
  # know the holder will pause partway through the send.
  defp drain_data_no_end(sock, ps, acc, sid) do
    case :gen_tcp.recv(sock, 0, 200) do
      {:ok, bytes} ->
        {:ok, frames, new_router} =
          ReactiveProxy.Proxy.Streaming.H2FrameRouter.feed(ps.router, bytes)

        {acc, sid} =
          Enum.reduce(frames, {acc, sid}, fn
            {:data, frame_sid, false, payload}, {a, _} -> {a <> payload, frame_sid}
            _, state -> state
          end)

        drain_data_no_end(sock, %{ps | router: new_router}, acc, sid)

      {:error, :timeout} ->
        {acc, ps, sid}
    end
  end

  describe "caller-monitor cleanup" do
    test "RSTs upstream and releases slot when caller process dies" do
      {holder, peer} = loopback_pair_with_holder()

      parent = self()

      caller_pid =
        spawn_link(fn ->
          {:ok, handle} =
            H2ConnectionHolder.open_stream(holder, [{":method", "GET"}, {":path", "/"}], true)

          send(parent, {:opened, handle})

          # Block forever waiting for an exit signal from outside.
          receive do
            :exit -> :ok
          end
        end)

      assert_receive {:opened, _handle}, 500

      # Drain the HEADERS frame.
      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)

      # Kill the caller. The holder's monitor should fire and send RST_STREAM.
      Process.unlink(caller_pid)
      Process.exit(caller_pid, :kill)

      {frame, _} = recv_one_frame(peer, ps)
      assert {:rst_stream, _sid, 8} = frame

      Process.sleep(50)
      assert {:ok, %{open_streams: 0}} = H2ConnectionHolder.capacity(holder)
    end
  end

  # ── activation / registration race ──────────────────────────────────────
  #
  # Reproduces the Salesforce `/aura` hang: an H2-inbound request burst that
  # fans out to an H2 upstream stalls forever when it lands on a freshly
  # spawned outbound holder. Root cause: the holder registers itself in the
  # H2HolderRegistry during init/1 (before its upstream socket is activated),
  # so a concurrent `acquire/5` caller can discover it via the registry fast
  # path and `open_stream` on a socket that will never deliver response frames.

  # Builds a holder exactly as spawn_new_holder does — registered (via
  # :registry_key) and defer_activate: true — but stops BEFORE
  # transfer_socket_and_activate, i.e. inside the race window.
  defp unactivated_registered_holder(key, opts \\ []) do
    {tenant, host, port, scheme} = key
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, lport} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, peer_sock} = :gen_tcp.connect({127, 0, 0, 1}, lport, [:binary, active: false])

    holder_sock =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "loopback accept timeout"
      end

    holder_opts =
      [
        upstream_socket: holder_sock,
        tenant_id: tenant,
        host: host,
        port: port,
        scheme: scheme,
        defer_activate: true,
        registry_key: key,
        idle_close_ms: 60_000
      ] ++ opts

    {:ok, holder} = H2ConnectionHolder.start_link(holder_opts)
    # Deliberately NOT activated yet — this is the window between
    # start_holder/1 (init → registers) and transfer_socket_and_activate/3.
    {holder, holder_sock, peer_sock}
  end

  defp unique_key do
    {"race-tenant", "race-#{System.unique_integer([:positive])}.example", 443, :https}
  end

  describe "activation / registration race (concurrent h2-in → h2-out burst)" do
    test "a holder must NOT be discoverable in the registry until it is activated" do
      key = unique_key()
      {holder, holder_sock, _peer} = unactivated_registered_holder(key)

      # REGRESSION GUARD: while the upstream socket is not yet armed, the
      # holder must be invisible to the acquire/5 fast path. Today it
      # registers in init/1 before activation, so this FAILS — proving the
      # race that lets a concurrent acquirer grab an unready holder.
      assert Registry.lookup(ReactiveProxy.Proxy.Streaming.H2HolderRegistry, key) == [],
             "holder registered before activation — a concurrent acquire/5 fast-path " <>
               "caller can grab it and open_stream on a socket that never delivers responses"

      :ok = :gen_tcp.controlling_process(holder_sock, holder)
      :ok = H2ConnectionHolder.activate(holder)

      assert [{^holder, _}] =
               Registry.lookup(ReactiveProxy.Proxy.Streaming.H2HolderRegistry, key)
    end

    test "request to a pre-activation holder reaches upstream but the response stalls until activate/1" do
      key = unique_key()
      {holder, holder_sock, peer} = unactivated_registered_holder(key)

      # A caller that found this holder via the registry issues a POST.
      {:ok, handle} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "POST"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/aura"}],
          false
        )

      %{ref: ref, upstream_stream_id: sid} = handle
      :ok = H2ConnectionHolder.send_data(handle, "body", true)

      # Request side works pre-activation: HEADERS + DATA reach the upstream.
      ps = peer_state()
      {hframe, ps} = recv_one_frame(peer, ps)
      assert {:headers, ^sid, false, true, _block} = hframe
      {dframe, _ps} = recv_one_frame(peer, ps)
      assert {:data, ^sid, true, "body"} = dframe

      # Upstream replies 200 + body.
      hpack = H2HpackCodecPair.new(4096, 4096)
      _ = send_peer_headers(peer, hpack, sid, [{":status", "200"}], false)
      send_peer_data(peer, sid, "ok", true)

      # THE HANG: socket never armed → caller receives nothing (browser "pending").
      refute_receive {:h2_stream, ^ref, {:headers, _, _}}, 400

      # Arming the socket flushes the buffered response — confirming the stall
      # was purely the missing activation, not a request-side problem.
      :ok = :gen_tcp.controlling_process(holder_sock, holder)
      :ok = H2ConnectionHolder.activate(holder)

      assert_receive {:h2_stream, ^ref, {:headers, [{":status", "200"}], false}}, 1_000
      assert_receive {:h2_stream, ^ref, {:data, "ok", true}}, 1_000
    end
  end

  describe "connection-window expansion" do
    test "grow_conn_window: true grows the connection window via WINDOW_UPDATE on activation" do
      # Activation (inside the helper) should emit a connection-level
      # WINDOW_UPDATE(0, target − default) so upstream's send-to-us window stays
      # large and the bidirectional lazy-crediting deadlock can't form.
      {_holder, peer} = loopback_pair_with_holder(grow_conn_window: true)

      {frame, _ps} = recv_one_frame(peer, peer_state())
      assert {:window_update, 0, increment} = frame
      assert increment == 4_194_304 - 65_535
    end

    test "without the opt, activation emits no connection WINDOW_UPDATE (HEADERS is first)" do
      {holder, peer} = loopback_pair_with_holder()

      {:ok, _} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          true
        )

      # First frame on the wire must be the request HEADERS, not a WINDOW_UPDATE.
      {frame, _ps} = recv_one_frame(peer, peer_state())
      assert {:headers, _sid, _end_stream, _end_headers, _block} = frame
    end
  end

  describe "handshake window recovery" do
    test "init_conn_send_extra grows the connection send window at startup" do
      # Simulates the connector having recovered a WINDOW_UPDATE(0, +1_000_000)
      # that the peer batched with its SETTINGS frame.
      {holder, _peer} = loopback_pair_with_holder(init_conn_send_extra: 1_000_000)

      state = :sys.get_state(holder)
      assert state.flow.connection_send == 65_535 + 1_000_000
    end

    test "no extra leaves the connection send window at the RFC default" do
      {holder, _peer} = loopback_pair_with_holder()
      state = :sys.get_state(holder)
      assert state.flow.connection_send == 65_535
    end
  end

  describe "partial sends under a constrained window" do
    test "fills the available window with a partial DATA frame instead of buffering the whole chunk" do
      # Peer advertises a tiny 100-byte initial stream window.
      {holder, peer} = loopback_pair_with_holder(peer_settings: [initial_window_size: 100])

      {:ok, handle} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "POST"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          false
        )

      %{upstream_stream_id: sid} = handle

      ps = peer_state()
      {hframe, ps} = recv_one_frame(peer, ps)
      assert {:headers, ^sid, false, true, _block} = hframe

      # 250 bytes offered, only 100 of window → expect a 100-byte PARTIAL frame
      # (not END_STREAM), with the remaining 150 buffered.
      :ok = H2ConnectionHolder.send_data(handle, String.duplicate("a", 250), true)

      {dframe, _ps} = recv_one_frame(peer, ps)
      assert {:data, ^sid, false, payload} = dframe
      assert byte_size(payload) == 100
    end
  end
end

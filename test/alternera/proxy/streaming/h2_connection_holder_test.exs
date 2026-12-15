defmodule Alternera.Proxy.Streaming.H2ConnectionHolderTest do
  use ExUnit.Case, async: true
  import Bitwise, only: [|||: 2]

  alias Alternera.Proxy.Streaming.{
    H2ConnectionHolder,
    H2ControlFrameAllowance,
    H2FrameRouter,
    H2HpackCodecPair
  }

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

  # Bytes of a stream's DATA events until `want` have arrived.
  defp collect_until(_ref, got, want) when got >= want, do: got

  defp collect_until(ref, got, want) do
    assert_receive {:h2_stream, ^ref, {:data, bytes, false}}, 1_000
    collect_until(ref, got + byte_size(bytes), want)
  end

  # A stream's DATA events up to the one that ends it, joined.
  defp collect_data(ref, acc) do
    assert_receive {:h2_stream, ^ref, {:data, bytes, end_stream?}}, 1_000
    if end_stream?, do: acc <> bytes, else: collect_data(ref, acc <> bytes)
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

  defmodule BadCapacityStub do
    @moduledoc false
    # Stands in for a registrant the scan can't use: it published no load
    # (mid-teardown holder, future shape drift, a non-holder process). Stays
    # alive so BOTH the fast-path scan and the coordinator's re-scan see it
    # — a stub that crashes once would be pruned from the registry and let
    # the second scan self-heal.
    use GenServer

    def start(key), do: GenServer.start(__MODULE__, key)

    @impl GenServer
    def init(key) do
      {:ok, _} = Registry.register(Alternera.Proxy.Streaming.H2HolderRegistry, key, nil)
      {:ok, :no_state}
    end

    @impl GenServer
    def handle_call(:capacity, _from, state), do: {:reply, :garbage, state}
  end

  describe "connector-batch frame replay at init (W8.5)" do
    test "a PING batched with the peer's SETTINGS gets its ACK" do
      ping_payload = <<9, 8, 7, 6, 5, 4, 3, 2>>

      {_holder, peer} =
        loopback_pair_with_holder(init_pending_frames: [{:ping, false, ping_payload}])

      {frame, _ps} = recv_one_frame(peer, peer_state())
      assert {:ping, true, ^ping_payload} = frame
    end

    test "a GOAWAY batched with the peer's SETTINGS marks the holder draining" do
      {holder, _peer} =
        loopback_pair_with_holder(init_pending_frames: [{:goaway, 0, 0x0, <<>>}])

      assert {:ok, %{draining?: true}} = H2ConnectionHolder.capacity(holder)
    end
  end

  describe "acquire/5 — candidate scan resilience (W8.4)" do
    test "one bad candidate is skipped, not allowed to abort the whole scan" do
      # Pre-fix the rescue/catch wrapped the WHOLE reduce: one bad candidate
      # aborted the scan → :spawn_new even though a healthy registered holder
      # existed → surplus upstream connections (against FR-037).
      # 7-tuple key: `false` is the feature-026 `reverse_trusted?` element,
      # the `nil` the feature-028 `client_identity_fp` element that acquire/5
      # adds for the normal/forward path, and the trailing `0` the tenant's
      # pool generation (bumped by a settings save).
      key =
        {"w84-tenant-#{System.unique_integer([:positive])}", "upstream.example", 443, :https,
         false, nil, 0}

      {healthy, _peer} = loopback_pair_with_holder(registry_key: key)

      {:ok, stub} = BadCapacityStub.start(key)
      on_exit(fn -> if Process.alive?(stub), do: Process.exit(stub, :kill) end)

      {tenant, host, port, scheme, _reverse_trusted?, _client_identity_fp, _generation} = key

      assert {:ok, ^healthy} =
               H2ConnectionHolder.acquire(tenant, host, port, scheme, connect_timeout_ms: 200)
    end
  end

  # H2-10 in docs/PROXY_SECURITY_REVIEW.md: selection used to make a
  # synchronous `:capacity` call to every holder of the key on every acquire,
  # so one holder blocked in a send held up every caller for that upstream.
  describe "acquire/5 — a holder's published load" do
    defp load_key do
      {"load-tenant-#{System.unique_integer([:positive])}", "upstream.example", 443, :https,
       false, nil, 0}
    end

    defp published(key) do
      [{_pid, load}] = Registry.lookup(Alternera.Proxy.Streaming.H2HolderRegistry, key)
      H2ConnectionHolder.published_capacity(load)
    end

    test "is what capacity/1 answers, through a stream, a SETTINGS change and a GOAWAY" do
      key = load_key()
      {holder, peer} = loopback_pair_with_holder(registry_key: key)
      peer_hpack = H2HpackCodecPair.new(4096, 4096)

      assert published(key) == {:ok, %{open_streams: 0, max_streams: 100, draining?: false}}

      {:ok, %{upstream_stream_id: sid}} =
        H2ConnectionHolder.open_stream(holder, [{":method", "GET"}, {":path", "/"}], true)

      assert published(key) == H2ConnectionHolder.capacity(holder)
      assert {:ok, %{open_streams: 1}} = published(key)

      # SETTINGS_MAX_CONCURRENT_STREAMS = 7
      :ok = :gen_tcp.send(peer, encode_frame(0x4, 0, 0, <<0x3::16, 7::32>>))
      _ = send_peer_headers(peer, peer_hpack, sid, [{":status", "200"}], true)
      send_peer_goaway(peer, sid, 0)

      # The three frames reach the holder through its socket, in their own time.
      Alternera.TestHelpers.assert_eventually(fn ->
        assert published(key) == {:ok, %{open_streams: 0, max_streams: 7, draining?: true}}
      end)

      assert published(key) == H2ConnectionHolder.capacity(holder)
    end

    test "is read without a call to the holder" do
      key = load_key()
      parent = self()

      # Registered like a holder with one of 100 streams open, and never
      # answering a call: a holder blocked in a send.
      stub =
        spawn(fn ->
          load = H2ConnectionHolder.new_load(1, 100, false)

          {:ok, _} =
            Registry.register(Alternera.Proxy.Streaming.H2HolderRegistry, key, load)

          send(parent, :registered)
          Process.sleep(:infinity)
        end)

      on_exit(fn -> Process.exit(stub, :kill) end)
      assert_receive :registered, 1_000

      {tenant, host, port, scheme, _reverse_trusted?, _client_identity_fp, _generation} = key

      task =
        Task.async(fn ->
          H2ConnectionHolder.acquire(tenant, host, port, scheme, connect_timeout_ms: 200)
        end)

      assert Task.yield(task, 1_000) == {:ok, {:ok, stub}}
    end
  end

  describe "acquire/5 — latency telemetry" do
    test "emits [:streaming, :h2_holder, :acquire] with the span and result" do
      key =
        {"acq-tel-tenant-#{System.unique_integer([:positive])}", "upstream.example", 443, :https,
         false, nil, 0}

      {healthy, _peer} = loopback_pair_with_holder(registry_key: key)
      {tenant, host, port, scheme, _, _, _} = key

      handler_id = {__MODULE__, :acquire_telemetry, make_ref()}
      test_pid = self()

      :ok =
        :telemetry.attach(
          handler_id,
          [:alternera, :streaming, :h2_holder, :acquire],
          fn _event, measurements, meta, _ ->
            send(test_pid, {:acquire_event, measurements, meta})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert {:ok, ^healthy} =
               H2ConnectionHolder.acquire(tenant, host, port, scheme, connect_timeout_ms: 200)

      assert_receive {:acquire_event, %{duration: duration}, meta}, 1_000
      assert is_integer(duration) and duration >= 0
      assert %{tenant_id: ^tenant, host: ^host, port: ^port, scheme: ^scheme, result: :ok} = meta
    end
  end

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

    test "upstream header block split across HEADERS + CONTINUATION is reassembled and delivered" do
      {holder, peer} = loopback_pair_with_holder()
      peer_hpack = H2HpackCodecPair.new(4096, 4096)

      {:ok, %{upstream_stream_id: sid, ref: ref}} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          true
        )

      # Drain the HEADERS the holder sent on open.
      {_, _} = recv_one_frame(peer, peer_state())

      # Peer sends the response header block split across HEADERS (no
      # END_HEADERS) + CONTINUATION (END_HEADERS) — must reach the caller
      # as ONE logical headers event, not kill the shared connection.
      {:ok, block, _} =
        H2HpackCodecPair.encode(peer_hpack, [{":status", "200"}, {"x-extra", "v"}])

      split = div(byte_size(block), 2)
      <<frag1::binary-size(^split), frag2::binary>> = block
      :ok = :gen_tcp.send(peer, encode_frame(0x1, 0x0, sid, frag1))
      :ok = :gen_tcp.send(peer, encode_frame(0x9, 0x4, sid, frag2))

      assert_receive {:h2_stream, ^ref, {:headers, decoded, false}}, 1_000
      assert {":status", "200"} in decoded
      assert {"x-extra", "v"} in decoded

      # Connection survives — no GOAWAY, holder still serving.
      assert {:ok, %{open_streams: 1, draining?: false}} = H2ConnectionHolder.capacity(holder)
    end

    test "a response header list over the limit is GOAWAY(ENHANCE_YOUR_CALM), streams closed" do
      {holder, peer} = loopback_pair_with_holder()
      peer_hpack = H2HpackCodecPair.new(4096, 4096)

      {:ok, %{upstream_stream_id: sid, ref: ref}} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          true
        )

      {_, ps} = recv_one_frame(peer, peer_state())

      _ =
        send_peer_headers(
          peer,
          peer_hpack,
          sid,
          [{":status", "200"} | List.duplicate({"x-repeated", String.duplicate("v", 3_000)}, 30)],
          false
        )

      assert {{:goaway, _last_sid, 0xB, _debug}, _ps} = recv_one_frame(peer, ps)

      assert_receive {:h2_holder, ^holder,
                      {:closed, {:hpack_decode_error, {:header_list_too_large, 65_536}}}},
                     1_000

      refute_received {:h2_stream, ^ref, {:headers, _, _}}
    end

    test "bare CONTINUATION from upstream is a connection-level GOAWAY(PROTOCOL_ERROR)" do
      {holder, peer} = loopback_pair_with_holder()

      {:ok, %{upstream_stream_id: sid, ref: _ref}} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          true
        )

      # Drain the HEADERS the holder sent on open.
      {_, _} = recv_one_frame(peer, peer_state())

      # CONTINUATION with no preceding END_HEADERS-less HEADERS — connection
      # error per RFC 7540 §6.10: GOAWAY(PROTOCOL_ERROR) + closed broadcast.
      :ok = :gen_tcp.send(peer, encode_frame(0x9, 0x4, sid, <<0x82>>))

      {frame, _ps} = recv_one_frame(peer, peer_state())
      assert {:goaway, _last_id, 0x1, _debug} = frame

      # Caller is told the whole connection closed (not just one stream reset).
      # The router rejects the bare CONTINUATION with :unexpected_continuation,
      # which the holder surfaces verbatim as {:protocol_error, reason}.
      assert_receive {:h2_holder, ^holder,
                      {:closed, {:protocol_error, :unexpected_continuation}}},
                     1_000
    end

    test "header blocks larger than the peer's MAX_FRAME_SIZE open via HEADERS + CONTINUATION" do
      {holder, peer} = loopback_pair_with_holder()

      # ~40 KB of incompressible header value — the HPACK-encoded block
      # exceeds the default 16_384 MAX_FRAME_SIZE, so the holder must split
      # it instead of returning {:error, :header_block_too_large}.
      big = Base.encode64(:crypto.strong_rand_bytes(30_000))

      headers = [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "x"},
        {":path", "/"},
        {"x-big", big}
      ]

      assert {:ok, %{upstream_stream_id: sid}} =
               H2ConnectionHolder.open_stream(holder, headers, true)

      # The peer-side router reassembles the HEADERS + CONTINUATION sequence
      # into one logical frame whose decoded field set matches what was sent.
      {frame, _ps} = recv_one_frame(peer, peer_state())
      assert {:headers, ^sid, true, true, header_block} = frame
      assert byte_size(header_block) > 16_384

      {:ok, decoded, _} = H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), header_block)
      assert decoded == headers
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
      assert {:data, sid, false, chunk1, _} = f1
      assert sid == handle.upstream_stream_id
      assert byte_size(chunk1) == 64
      {f2, ps} = recv_one_frame(peer, ps)
      assert {:data, ^sid, false, chunk2, _} = f2
      assert byte_size(chunk2) == 64
      {f3, ps} = recv_one_frame(peer, ps)
      assert {:data, ^sid, false, chunk3, _} = f3
      assert byte_size(chunk3) == 64
      {f4, _ps} = recv_one_frame(peer, ps)
      assert {:data, ^sid, true, chunk4, _} = f4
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

  describe "upstream SETTINGS validation (RFC 9113 §6.5.2)" do
    test "out-of-range SETTINGS from the peer → GOAWAY + closed broadcast, no crash" do
      {holder, peer} = loopback_pair_with_holder()

      # Open a stream so this process is a registered caller and receives
      # the close broadcast.
      {:ok, _handle} =
        H2ConnectionHolder.open_stream(holder, [{":method", "GET"}, {":path", "/"}], true)

      ps = peer_state()
      {_headers, ps} = recv_one_frame(peer, ps)

      # SETTINGS_MAX_FRAME_SIZE = 0, below the RFC minimum of 16_384.
      # Applying it raw would poison peer_max_frame_size and crash the
      # holder (FunctionClauseError) at the next frame-sized send.
      :ok = :gen_tcp.send(peer, encode_frame(0x4, 0, 0, <<5::16, 0::32>>))

      # The holder answers with GOAWAY(PROTOCOL_ERROR) instead of an ACK.
      {frame, _ps} = recv_one_frame(peer, ps)
      assert {:goaway, _last_id, 0x1, _debug} = frame

      assert_receive {:h2_holder, ^holder, {:closed, {:settings_error, _}}}, 1_000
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
      {:data, ^sid, true, payload, _} -> {acc <> payload, ps}
      {:data, ^sid, false, payload, _} -> drain_data_until_end(sock, ps, sid, acc <> payload)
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
          H2FrameRouter.feed(ps.router, bytes)

        {acc, sid} =
          Enum.reduce(frames, {acc, sid}, fn
            {:data, frame_sid, false, payload, _}, {a, _} -> {a <> payload, frame_sid}
            _, state -> state
          end)

        drain_data_no_end(sock, %{ps | router: new_router}, acc, sid)

      {:error, :timeout} ->
        {acc, ps, sid}
    end
  end

  describe "receive-side backpressure (credit-on-ack)" do
    test "no WINDOW_UPDATE for dispatched-but-unacked DATA; ack triggers the crediting" do
      {holder, peer} = loopback_pair_with_holder()
      peer_hpack = H2HpackCodecPair.new(4096, 4096)

      {:ok, %{upstream_stream_id: sid, ref: ref} = handle} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          true
        )

      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)

      _ = send_peer_headers(peer, peer_hpack, sid, [{":status", "200"}], false)

      # 3 × 16_000 = 48_000 bytes — well past the 32 KiB crediting threshold.
      chunk = String.duplicate("a", 16_000)
      send_peer_data(peer, sid, chunk, false)
      send_peer_data(peer, sid, chunk, false)
      send_peer_data(peer, sid, chunk, false)

      assert_receive {:h2_stream, ^ref, {:headers, _, false}}, 1_000
      for _ <- 1..3, do: assert_receive({:h2_stream, ^ref, {:data, ^chunk, false}}, 1_000)

      # The consumer (us) has NOT acked — the holder must not credit the
      # upstream for dispatched-but-unacked bytes. (Credit-on-receipt is the
      # OOM hole: it decouples upstream send rate from consumer consumption.)
      assert {:error, :timeout} = :gen_tcp.recv(peer, 0, 300)

      # Ack the bytes — the holder now owes WINDOW_UPDATE on both scopes.
      :ok = H2ConnectionHolder.ack_recv(handle, 48_000)

      {f1, ps} = recv_one_frame(peer, ps)
      assert {:window_update, 0, 48_000} = f1
      {f2, _ps} = recv_one_frame(peer, ps)
      assert {:window_update, ^sid, 48_000} = f2
    end

    test "a stream released with unacked bytes credits the CONNECTION accounting" do
      {holder, peer} = loopback_pair_with_holder()
      peer_hpack = H2HpackCodecPair.new(4096, 4096)

      # Stream A: 20_000 unacked bytes (below the 32 KiB threshold), then the
      # caller resets it. The stream-level window dies with the stream, but
      # the bytes must fold into the shared CONNECTION accounting — otherwise
      # the connection window leaks and the whole holder starves.
      {:ok, %{upstream_stream_id: sid_a, ref: ref_a} = handle_a} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/a"}],
          true
        )

      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)

      peer_hpack = send_peer_headers(peer, peer_hpack, sid_a, [{":status", "200"}], false)
      send_peer_data(peer, sid_a, String.duplicate("a", 16_000), false)
      send_peer_data(peer, sid_a, String.duplicate("a", 4_000), false)
      assert_receive {:h2_stream, ^ref_a, {:data, _, false}}, 1_000

      :ok = H2ConnectionHolder.reset_stream(handle_a, 8)
      {frame, ps} = recv_one_frame(peer, ps)
      assert {:rst_stream, ^sid_a, 8} = frame

      # Credited 20_000 < threshold — still no WINDOW_UPDATE.
      assert {:error, :timeout} = :gen_tcp.recv(peer, 0, 300)

      # Stream B: 15_000 ACKED bytes push the connection drained count to
      # 35_000 (> 32_767) → the connection-level WINDOW_UPDATE fires, carrying
      # BOTH streams' bytes. Stream B's own drained count (15_000) stays under
      # the threshold — no stream-level update.
      {:ok, %{upstream_stream_id: sid_b, ref: ref_b} = handle_b} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/b"}],
          true
        )

      {_, ps} = recv_one_frame(peer, ps)
      _ = send_peer_headers(peer, peer_hpack, sid_b, [{":status", "200"}], false)
      send_peer_data(peer, sid_b, String.duplicate("b", 15_000), false)
      assert_receive {:h2_stream, ^ref_b, {:data, _, false}}, 1_000

      :ok = H2ConnectionHolder.ack_recv(handle_b, 15_000)

      {wu, ps} = recv_one_frame(peer, ps)
      assert {:window_update, 0, 35_000} = wu

      # No stream-level update for B (under threshold), nothing else queued.
      assert {:error, :timeout} = :gen_tcp.recv(peer, 0, 200)
      _ = ps
    end

    test "send_data_async frames bytes to upstream (happy path)" do
      {holder, peer} = loopback_pair_with_holder()

      {:ok, handle} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "POST"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          false
        )

      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)

      assert :ok = H2ConnectionHolder.send_data_async(handle, "async body", true)

      sid = handle.upstream_stream_id
      {frame, _ps} = recv_one_frame(peer, ps)
      assert {:data, ^sid, true, "async body", _} = frame
    end

    test "send_data_async overflow pushes {:send_error, :send_queue_overflow} on the event channel" do
      # Stream window 0: every async byte buffers in `pending`. Pushing past
      # the 16 MiB per-stream cap must RST the upstream stream, release the
      # slot, and surface the failure as an event (a cast has no reply).
      {holder, peer} = loopback_pair_with_holder(peer_settings: [initial_window_size: 0])

      {:ok, %{upstream_stream_id: sid, ref: ref} = handle} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "POST"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          false
        )

      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)

      :ok =
        H2ConnectionHolder.send_data_async(handle, :binary.copy("a", 16 * 1024 * 1024 + 1), true)

      assert_receive {:h2_stream, ^ref, {:send_error, :send_queue_overflow}}, 2_000

      {frame, _ps} = recv_one_frame(peer, ps)
      assert {:rst_stream, ^sid, 0x8} = frame

      assert {:ok, %{open_streams: 0}} = H2ConnectionHolder.capacity(holder)
    end

    test "holder-aggregate pending ceiling aborts the overflowing stream, not its siblings (W5.4)" do
      # Stream window 0 → every byte buffers. With a 1000-byte aggregate
      # ceiling (test override), stream A's 600 bytes are accepted; stream B's
      # 600 push the HOLDER total to 1200 → B (the queuer) is aborted, A keeps
      # its backlog and drains normally once the window opens.
      {holder, peer} =
        loopback_pair_with_holder(
          peer_settings: [initial_window_size: 0],
          max_pending_send_total: 1_000
        )

      open = fn path ->
        {:ok, handle} =
          H2ConnectionHolder.open_stream(
            holder,
            [{":method", "POST"}, {":scheme", "https"}, {":authority", "x"}, {":path", path}],
            false
          )

        handle
      end

      handle_a = open.("/a")
      handle_b = open.("/b")

      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)
      {_, ps} = recv_one_frame(peer, ps)

      assert :ok = H2ConnectionHolder.send_data(handle_a, :binary.copy("a", 600), true)

      assert {:error, :send_queue_overflow} =
               H2ConnectionHolder.send_data(handle_b, :binary.copy("b", 600), true)

      sid_b = handle_b.upstream_stream_id
      {frame, ps} = recv_one_frame(peer, ps)
      assert {:rst_stream, ^sid_b, 0x8} = frame

      # A survived; only B's slot was released.
      assert {:ok, %{open_streams: 1}} = H2ConnectionHolder.capacity(holder)

      # Open A's stream window — its backlog drains fully, and the aggregate
      # accounting returns to zero (drain decrements exactly what buffered).
      sid_a = handle_a.upstream_stream_id
      :ok = :gen_tcp.send(peer, encode_frame(0x8, 0, sid_a, <<0::1, 4_096::31>>))

      {drained, _ps} = drain_data_until_end(peer, ps, sid_a, "")
      assert drained == :binary.copy("a", 600)

      assert :sys.get_state(holder).pending_send_total == 0
    end
  end

  # Finding H2-5 of `docs/PROXY_SECURITY_REVIEW.md`. The holder withholds
  # WINDOW_UPDATE until its consumer has taken the bytes; that bounds what a
  # consumer has queued only if an upstream that sends past the window is
  # stopped (RFC 9113 §6.9.1).
  describe "receive windows are enforced" do
    @get [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}]
    @flow_control_error 0x3

    test "DATA past a stream's window resets that stream; the connection goes on" do
      # A stream window below the connection's 65,535, so the stream is over first.
      {holder, peer} = loopback_pair_with_holder(local_initial_window_size: 20_000)
      peer_hpack = H2HpackCodecPair.new(4096, 4096)

      {:ok, %{upstream_stream_id: sid_a, ref: ref_a}} =
        H2ConnectionHolder.open_stream(holder, @get, true)

      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)

      peer_hpack = send_peer_headers(peer, peer_hpack, sid_a, [{":status", "200"}], false)
      chunk = String.duplicate("a", 16_000)
      send_peer_data(peer, sid_a, chunk, false)
      send_peer_data(peer, sid_a, chunk, false)

      assert_receive {:h2_stream, ^ref_a, {:data, ^chunk, false}}, 1_000
      assert_receive {:h2_stream, ^ref_a, {:rst_stream, @flow_control_error}}, 1_000
      refute_received {:h2_stream, ^ref_a, {:data, _, _}}

      {frame, ps} = recv_one_frame(peer, ps)
      assert {:rst_stream, ^sid_a, @flow_control_error} = frame

      {:ok, %{upstream_stream_id: sid_b, ref: ref_b}} =
        H2ConnectionHolder.open_stream(holder, @get, true)

      {_, _ps} = recv_one_frame(peer, ps)
      _ = send_peer_headers(peer, peer_hpack, sid_b, [{":status", "200"}], false)
      send_peer_data(peer, sid_b, "still served", true)

      assert_receive {:h2_stream, ^ref_b, {:data, "still served", true}}, 1_000
    end

    test "DATA past the connection's window ends the connection" do
      {holder, peer} = loopback_pair_with_holder()
      peer_hpack = H2HpackCodecPair.new(4096, 4096)
      holder_ref = Process.monitor(holder)

      {:ok, %{upstream_stream_id: sid_a}} = H2ConnectionHolder.open_stream(holder, @get, true)
      {:ok, %{upstream_stream_id: sid_b}} = H2ConnectionHolder.open_stream(holder, @get, true)

      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)
      {_, ps} = recv_one_frame(peer, ps)

      peer_hpack = send_peer_headers(peer, peer_hpack, sid_a, [{":status", "200"}], false)
      _ = send_peer_headers(peer, peer_hpack, sid_b, [{":status", "200"}], false)

      # 32,000 on each stream fits both stream windows and, at 64,000, the
      # connection's. One more frame is inside its stream's window and past
      # the connection's.
      chunk = String.duplicate("a", 16_000)
      for sid <- [sid_a, sid_a, sid_b, sid_b, sid_b], do: send_peer_data(peer, sid, chunk, false)

      {frame, _ps} = recv_one_frame(peer, ps)
      assert {:goaway, _last_id, @flow_control_error, _debug} = frame
      assert_receive {:DOWN, ^holder_ref, :process, _, _}, 2_000
    end

    test "an upstream that waits for its credit is never refused" do
      {holder, peer} = loopback_pair_with_holder()
      peer_hpack = H2HpackCodecPair.new(4096, 4096)

      {:ok, %{upstream_stream_id: sid, ref: ref} = handle} =
        H2ConnectionHolder.open_stream(holder, @get, true)

      ps = peer_state()
      {_, _ps} = recv_one_frame(peer, ps)
      _ = send_peer_headers(peer, peer_hpack, sid, [{":status", "200"}], false)

      # Four windows' worth, each chunk acknowledged before the next is sent.
      chunk = String.duplicate("a", 16_000)

      for _ <- 1..16 do
        send_peer_data(peer, sid, chunk, false)
        assert_receive {:h2_stream, ^ref, {:data, ^chunk, false}}, 1_000
        :ok = H2ConnectionHolder.ack_recv(handle, 16_000)
      end

      # `capacity/1` is a call: every ack before it has been handled.
      _ = H2ConnectionHolder.capacity(holder)
      refute_received {:h2_stream, ^ref, {:rst_stream, _}}
      assert Process.alive?(holder)
    end
  end

  describe "control-frame allowance" do
    @enhance_your_calm 0xB
    @ping <<1, 2, 3, 4, 5, 6, 7, 8>>

    defp send_ping(peer), do: :ok = :gen_tcp.send(peer, encode_frame(0x6, 0, 0, @ping))

    defp open_get(holder, peer) do
      {:ok, %{upstream_stream_id: sid, ref: ref}} =
        H2ConnectionHolder.open_stream(holder, @get, true)

      {{:headers, ^sid, true, true, _block}, ps} = recv_one_frame(peer, peer_state())
      {sid, ref, ps}
    end

    defp open_get_next(holder, peer, ps) do
      {:ok, %{upstream_stream_id: sid, ref: ref}} =
        H2ConnectionHolder.open_stream(holder, @get, true)

      {{:headers, ^sid, true, true, _block}, ps} = recv_one_frame(peer, ps)
      {sid, ref, ps}
    end

    defp expect_ping_ack(peer, ps) do
      {frame, ps} = recv_one_frame(peer, ps)
      assert {:ping, true, @ping} = frame
      ps
    end

    defp assert_flood_close(holder, holder_ref, peer, ps) do
      {frame, _ps} = recv_one_frame(peer, ps)
      assert {:goaway, 0, @enhance_your_calm, _debug} = frame

      assert_receive {:h2_holder, ^holder, {:closed, {:protocol_error, :control_frame_flood}}},
                     1_000

      assert_receive {:DOWN, ^holder_ref, :process, _, :normal}, 2_000
    end

    test "the allowance is a burst of 1000, refilled at 100 a second" do
      assert H2ControlFrameAllowance.defaults() == %{burst: 1_000, refill_per_second: 100}
    end

    test "PINGs inside the burst are answered; the next one ends the connection" do
      {holder, peer} =
        loopback_pair_with_holder(control_frame_burst: 3, control_frame_refill_per_second: 0)

      holder_ref = Process.monitor(holder)
      {_sid, _ref, ps} = open_get(holder, peer)

      ps =
        Enum.reduce(1..3, ps, fn _, ps ->
          send_ping(peer)
          expect_ping_ack(peer, ps)
        end)

      send_ping(peer)
      assert_flood_close(holder, holder_ref, peer, ps)
    end

    test "SETTINGS, empty DATA, PRIORITY and a WINDOW_UPDATE for a stream never opened count" do
      {holder, peer} =
        loopback_pair_with_holder(control_frame_burst: 4, control_frame_refill_per_second: 0)

      holder_ref = Process.monitor(holder)
      {sid, ref, ps} = open_get(holder, peer)

      _ =
        send_peer_headers(
          peer,
          H2HpackCodecPair.new(4096, 4096),
          sid,
          [{":status", "200"}],
          false
        )

      :ok =
        :gen_tcp.send(peer, [
          encode_frame(0x4, 0, 0, <<>>),
          encode_frame(0x0, 0, sid, <<>>),
          encode_frame(0x2, 0, sid, <<0::1, 0::31, 15::8>>),
          # `sid + 2` is the next id the holder would allocate: never opened.
          encode_frame(0x8, 0, sid + 2, <<0::1, 100::31>>)
        ])

      {frame, ps} = recv_one_frame(peer, ps)
      assert {:settings, true, _} = frame
      assert_receive {:h2_stream, ^ref, {:data, "", false}}, 1_000
      assert Process.alive?(holder)

      :ok = :gen_tcp.send(peer, encode_frame(0x2, 0, sid, <<0::1, 0::31, 15::8>>))
      assert_flood_close(holder, holder_ref, peer, ps)
    end

    test "empty CONTINUATION frames count" do
      {holder, peer} =
        loopback_pair_with_holder(control_frame_burst: 3, control_frame_refill_per_second: 0)

      holder_ref = Process.monitor(holder)
      {sid, _ref, ps} = open_get(holder, peer)

      {:ok, block, _} =
        H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [{":status", "200"}])

      # Four empty fragments, the last with END_HEADERS: one past the burst.
      :ok =
        :gen_tcp.send(peer, [
          encode_frame(0x1, 0, sid, block),
          encode_frame(0x9, 0, sid, <<>>),
          encode_frame(0x9, 0, sid, <<>>),
          encode_frame(0x9, 0, sid, <<>>),
          encode_frame(0x9, 0x4, sid, <<>>)
        ])

      assert_flood_close(holder, holder_ref, peer, ps)
    end

    test "frames that make progress, and late WINDOW_UPDATEs for a closed stream, are not counted" do
      {holder, peer} =
        loopback_pair_with_holder(control_frame_burst: 1, control_frame_refill_per_second: 0)

      # A stream that has finished: the peer may still credit it.
      {closed_sid, closed_ref, ps} = open_get(holder, peer)

      peer_hpack =
        send_peer_headers(
          peer,
          H2HpackCodecPair.new(4096, 4096),
          closed_sid,
          [{":status", "204"}],
          true
        )

      assert_receive {:h2_stream, ^closed_ref, {:headers, _, true}}, 1_000

      {:ok, %{upstream_stream_id: sid, ref: ref}} =
        H2ConnectionHolder.open_stream(holder, @get, true)

      {{:headers, ^sid, true, true, _block}, _ps} = recv_one_frame(peer, ps)
      _ = send_peer_headers(peer, peer_hpack, sid, [{":status", "200"}], false)

      for _ <- 1..5 do
        :ok =
          :gen_tcp.send(peer, [
            encode_frame(0x3, 0, closed_sid, <<0::32>>),
            encode_frame(0x8, 0, 0, <<0::1, 100::31>>),
            encode_frame(0x8, 0, sid, <<0::1, 100::31>>),
            encode_frame(0x8, 0, closed_sid, <<0::1, 100::31>>),
            encode_frame(0x0, 0, sid, "x")
          ])
      end

      send_peer_data(peer, sid, "y", true)

      # The five "x" frames arrive as the reads carried them: one event for
      # each read's worth.
      assert collect_data(ref, "") == "xxxxxy"
      assert Process.alive?(holder)
    end

    # What only a server sends and that answers or moves nothing: each was
    # handled for nothing, as often as the upstream cared to send it.
    test "PUSH_PROMISE, the ACKs, ALTSVC, ORIGIN and a RST_STREAM for a stream never opened count" do
      {:ok, push_block, _} =
        H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [{":method", "GET"}])

      frames = fn sid ->
        [
          encode_frame(0x5, 0x4, sid, <<0::1, 2::31, push_block::binary>>),
          encode_frame(0x4, 0x1, 0, <<>>),
          encode_frame(0x6, 0x1, 0, @ping),
          encode_frame(0xA, 0, 0, <<0::16, "h2=\":443\"">>),
          encode_frame(0xC, 0, 0, <<>>),
          encode_frame(0x3, 0, sid + 2, <<0::32>>)
        ]
      end

      for index <- 0..5 do
        {holder, peer} =
          loopback_pair_with_holder(control_frame_burst: 1, control_frame_refill_per_second: 0)

        holder_ref = Process.monitor(holder)
        {sid, _ref, ps} = open_get(holder, peer)
        frame = Enum.at(frames.(sid), index)

        :ok = :gen_tcp.send(peer, [frame, frame])

        # A refused push is answered RST_STREAM for the promised stream
        # before the second one ends the connection.
        ps =
          if index == 0 do
            {rst, ps} = recv_one_frame(peer, ps)
            assert {:rst_stream, 2, 0x7} = rst
            ps
          else
            ps
          end

        assert_flood_close(holder, holder_ref, peer, ps)
      end
    end

    test "a second GOAWAY counts, the first does not" do
      {holder, peer} =
        loopback_pair_with_holder(control_frame_burst: 1, control_frame_refill_per_second: 0)

      holder_ref = Process.monitor(holder)
      {sid, _ref, ps} = open_get(holder, peer)

      send_peer_goaway(peer, sid, 0)
      assert_receive {:h2_holder, ^holder, {:goaway, ^sid, 0}}, 1_000
      send_peer_goaway(peer, sid, 0)
      assert_receive {:h2_holder, ^holder, {:goaway, ^sid, 0}}, 1_000
      assert Process.alive?(holder)

      send_peer_goaway(peer, sid, 0)
      assert_flood_close(holder, holder_ref, peer, ps)
    end

    test "interim heads on one stream count past the eighth" do
      {holder, peer} =
        loopback_pair_with_holder(control_frame_burst: 1, control_frame_refill_per_second: 0)

      holder_ref = Process.monitor(holder)
      {sid, ref, ps} = open_get(holder, peer)

      # Eight interim heads and the final one are a response.
      hpack =
        Enum.reduce(1..8, H2HpackCodecPair.new(4096, 4096), fn _, hpack ->
          send_peer_headers(peer, hpack, sid, [{":status", "103"}], false)
        end)

      hpack = send_peer_headers(peer, hpack, sid, [{":status", "200"}], false)
      for _ <- 1..9, do: assert_receive({:h2_stream, ^ref, {:headers, _, false}}, 1_000)

      # The next spends the allowance of one, the one after ends the connection.
      hpack = send_peer_headers(peer, hpack, sid, [{":status", "103"}], false)
      assert_receive {:h2_stream, ^ref, {:headers, _, false}}, 1_000
      _ = send_peer_headers(peer, hpack, sid, [{":status", "103"}], false)
      assert_flood_close(holder, holder_ref, peer, ps)
    end

    test "HEADERS for a stream the upstream ended count; a few that crossed our reset do not" do
      {holder, peer} =
        loopback_pair_with_holder(control_frame_burst: 1, control_frame_refill_per_second: 0)

      holder_ref = Process.monitor(holder)

      # A stream the holder resets: the upstream's head and trailers may
      # still be on their way.
      {reset_sid, _reset_ref, ps} = open_get(holder, peer)
      :ok = H2ConnectionHolder.reset_stream(%{holder: holder, upstream_stream_id: reset_sid}, 0x8)
      {{:rst_stream, ^reset_sid, _code}, ps} = recv_one_frame(peer, ps)

      hpack =
        Enum.reduce(1..4, H2HpackCodecPair.new(4096, 4096), fn _, hpack ->
          send_peer_headers(peer, hpack, reset_sid, [{":status", "200"}], false)
        end)

      # A stream the upstream ended has nothing more to say.
      {:ok, %{upstream_stream_id: sid, ref: ref}} =
        H2ConnectionHolder.open_stream(holder, @get, true)

      {{:headers, ^sid, true, true, _block}, ps} = recv_one_frame(peer, ps)
      hpack = send_peer_headers(peer, hpack, sid, [{":status", "204"}], true)
      assert_receive {:h2_stream, ^ref, {:headers, _, true}}, 1_000
      assert Process.alive?(holder)

      # A stream still open, to be told when the connection ends.
      {_open_sid, _open_ref, ps} = open_get_next(holder, peer, ps)

      hpack = send_peer_headers(peer, hpack, sid, [{":status", "204"}], true)
      _ = send_peer_headers(peer, hpack, sid, [{":status", "204"}], true)
      assert_flood_close(holder, holder_ref, peer, ps)
    end

    test "the allowance refills with time" do
      {holder, peer} =
        loopback_pair_with_holder(control_frame_burst: 1, control_frame_refill_per_second: 2)

      holder_ref = Process.monitor(holder)
      {_sid, _ref, ps} = open_get(holder, peer)

      send_ping(peer)
      ps = expect_ping_ack(peer, ps)
      Process.sleep(600)
      send_ping(peer)
      ps = expect_ping_ack(peer, ps)

      send_ping(peer)
      assert_flood_close(holder, holder_ref, peer, ps)
    end
  end

  describe "socket data waiting in the mailbox" do
    # The upstream socket is `active: true`: what the upstream sends while
    # the holder is busy waits in its mailbox. WINDOW_UPDATE for the
    # connection is counted by no allowance and held to no window.
    test "past the limit the connection ends, whatever the frames are" do
      {holder, peer} =
        loopback_pair_with_holder(mailbox_bytes_limit: 64 * 1024, mailbox_check_len: 4)

      holder_ref = Process.monitor(holder)

      {:ok, %{upstream_stream_id: sid, ref: _ref}} =
        H2ConnectionHolder.open_stream(holder, @get, true)

      {{:headers, ^sid, true, true, _block}, ps} = recv_one_frame(peer, peer_state())

      :ok = :sys.suspend(holder)
      window_update = encode_frame(0x8, 0, 0, <<0::1, 1::31>>)
      flood = :binary.copy(window_update, 1_000)
      for _ <- 1..20, do: :ok = :gen_tcp.send(peer, flood)

      # Every byte is in the mailbox before the holder handles the first.
      wait_until(fn ->
        {:messages, messages} = Process.info(holder, :messages)

        messages
        |> Enum.map(fn
          {:tcp, _sock, data} -> byte_size(data)
          _ -> 0
        end)
        |> Enum.sum() == 20 * byte_size(flood)
      end)

      :ok = :sys.resume(holder)

      {frame, _ps} = recv_one_frame(peer, ps)
      assert {:goaway, 0, 0xB, _debug} = frame
      assert_receive {:h2_holder, ^holder, {:closed, {:protocol_error, :mailbox_flood}}}, 1_000
      assert_receive {:DOWN, ^holder_ref, :process, _, :normal}, 2_000
    end

    test "a long mailbox under the limit is left alone" do
      {holder, peer} =
        loopback_pair_with_holder(mailbox_bytes_limit: 64 * 1024, mailbox_check_len: 4)

      {:ok, %{upstream_stream_id: sid, ref: ref}} =
        H2ConnectionHolder.open_stream(holder, @get, true)

      {{:headers, ^sid, true, true, _block}, _ps} = recv_one_frame(peer, peer_state())

      :ok = :sys.suspend(holder)

      for _ <- 1..20 do
        :ok = :gen_tcp.send(peer, encode_frame(0x8, 0, 0, <<0::1, 1::31>>))
        Process.sleep(2)
      end

      :ok = :sys.resume(holder)

      _ =
        send_peer_headers(peer, H2HpackCodecPair.new(4096, 4096), sid, [{":status", "204"}], true)

      assert_receive {:h2_stream, ^ref, {:headers, _, true}}, 1_000
      assert Process.alive?(holder)
    end

    defp wait_until(fun, attempts \\ 200) do
      cond do
        fun.() ->
          :ok

        attempts == 0 ->
          flunk("condition not met")

        true ->
          Process.sleep(10)
          wait_until(fun, attempts - 1)
      end
    end
  end

  describe "response DATA of one read" do
    test "a stream's frames reach its owner as one event, the END_STREAM frame on its own" do
      {holder, peer} = loopback_pair_with_holder()
      {sid, ref, _ps} = open_get(holder, peer)

      _ =
        send_peer_headers(
          peer,
          H2HpackCodecPair.new(4096, 4096),
          sid,
          [{":status", "200"}],
          false
        )

      assert_receive {:h2_stream, ^ref, {:headers, _, false}}, 1_000

      # One write, so one read.
      :ok =
        :gen_tcp.send(peer, [
          encode_frame(0x0, 0, sid, "ab"),
          encode_frame(0x0, 0, sid, "cd"),
          encode_frame(0x0, 0x1, sid, "ef")
        ])

      assert_receive {:h2_stream, ^ref, {:data, "abcd", false}}, 1_000
      assert_receive {:h2_stream, ^ref, {:data, "ef", true}}, 1_000
    end

    test "DATA stays ahead of the stream's next event, and apart from another stream's" do
      {holder, peer} = loopback_pair_with_holder()
      {sid_a, ref_a, ps} = open_get(holder, peer)

      {:ok, %{upstream_stream_id: sid_b, ref: ref_b}} =
        H2ConnectionHolder.open_stream(holder, @get, true)

      {{:headers, ^sid_b, true, true, _block}, _ps} = recv_one_frame(peer, ps)

      hpack =
        send_peer_headers(
          peer,
          H2HpackCodecPair.new(4096, 4096),
          sid_a,
          [{":status", "200"}],
          false
        )

      _ = send_peer_headers(peer, hpack, sid_b, [{":status", "200"}], false)
      assert_receive {:h2_stream, ^ref_a, {:headers, _, false}}, 1_000
      assert_receive {:h2_stream, ^ref_b, {:headers, _, false}}, 1_000

      :ok =
        :gen_tcp.send(peer, [
          encode_frame(0x0, 0, sid_a, "a1"),
          encode_frame(0x0, 0, sid_b, "b1"),
          encode_frame(0x0, 0, sid_a, "a2"),
          encode_frame(0x3, 0, sid_a, <<0x8::32>>),
          encode_frame(0x0, 0, sid_b, "b2")
        ])

      assert_receive {:h2_stream, ^ref_a, {:data, "a1a2", false}}, 1_000
      assert_receive {:h2_stream, ^ref_a, {:rst_stream, 0x8}}, 1_000
      assert_receive {:h2_stream, ^ref_b, {:data, "b1b2", false}}, 1_000
    end

    test "an owner that asked for it gets several streams' DATA of one read in one message" do
      {holder, peer} = loopback_pair_with_holder()

      {:ok, %{upstream_stream_id: sid_a, ref: ref_a}} =
        H2ConnectionHolder.open_stream(holder, @get, true, batch_events: true)

      {:ok, %{upstream_stream_id: sid_b, ref: ref_b}} =
        H2ConnectionHolder.open_stream(holder, @get, true, batch_events: true)

      # A stream opened without the option keeps its own message.
      {:ok, %{upstream_stream_id: sid_c, ref: ref_c}} =
        H2ConnectionHolder.open_stream(holder, @get, true)

      hpack =
        send_peer_headers(
          peer,
          H2HpackCodecPair.new(4096, 4096),
          sid_a,
          [{":status", "200"}],
          false
        )

      hpack = send_peer_headers(peer, hpack, sid_b, [{":status", "200"}], false)
      _ = send_peer_headers(peer, hpack, sid_c, [{":status", "200"}], false)

      for ref <- [ref_a, ref_b, ref_c],
          do: assert_receive({:h2_stream, ^ref, {:headers, _, false}}, 1_000)

      :ok =
        :gen_tcp.send(peer, [
          encode_frame(0x0, 0, sid_b, "b1"),
          encode_frame(0x0, 0, sid_c, "c1"),
          encode_frame(0x0, 0, sid_a, "a1"),
          encode_frame(0x0, 0, sid_b, "b2")
        ])

      assert_receive {:h2_streams, events}, 1_000
      assert events == [{ref_b, {:data, "b1b2", false}}, {ref_a, {:data, "a1", false}}]
      assert_receive {:h2_stream, ^ref_c, {:data, "c1", false}}, 1_000

      # One of them alone in a read: the single message, as without the option.
      :ok = :gen_tcp.send(peer, encode_frame(0x0, 0, sid_a, "a2"))
      assert_receive {:h2_stream, ^ref_a, {:data, "a2", false}}, 1_000
    end

    test "ack_recv_many/2 credits each stream and the connection once" do
      {holder, peer} = loopback_pair_with_holder()
      {sid_a, ref_a, ps} = open_get(holder, peer)

      {:ok, %{upstream_stream_id: sid_b, ref: ref_b}} =
        H2ConnectionHolder.open_stream(holder, @get, true)

      {{:headers, ^sid_b, true, true, _block}, ps} = recv_one_frame(peer, ps)

      hpack =
        send_peer_headers(
          peer,
          H2HpackCodecPair.new(4096, 4096),
          sid_a,
          [{":status", "200"}],
          false
        )

      _ = send_peer_headers(peer, hpack, sid_b, [{":status", "200"}], false)

      # 33,000 bytes on one stream and 20,000 on the other: together inside
      # the 65,535-byte connection window of a holder that did not lift it.
      frames =
        for {sid, sizes} <- [{sid_a, [16_384, 16_384, 232]}, {sid_b, [16_384, 3_616]}],
            size <- sizes,
            do: encode_frame(0x0, 0, sid, :binary.copy(<<0>>, size))

      :ok = :gen_tcp.send(peer, frames)
      assert collect_until(ref_a, 0, 33_000) == 33_000
      assert collect_until(ref_b, 0, 20_000) == 20_000
      :ok = H2ConnectionHolder.ack_recv_many(holder, [{sid_a, 33_000}, {sid_b, 20_000}])

      # Past 32,767 drained: the connection for both, the first stream for
      # its own. The second stream's 20,000 stay owed.
      {{:window_update, 0, 53_000}, ps} = recv_one_frame(peer, ps)
      {{:window_update, ^sid_a, 33_000}, _ps} = recv_one_frame(peer, ps)
      _ = H2ConnectionHolder.capacity(holder)
      assert {:error, :timeout} = :gen_tcp.recv(peer, 0, 100)
    end

    test "an ack for the whole event credits every frame in it" do
      {holder, peer} = loopback_pair_with_holder()
      {sid, ref, ps} = open_get(holder, peer)

      _ =
        send_peer_headers(
          peer,
          H2HpackCodecPair.new(4096, 4096),
          sid,
          [{":status", "200"}],
          false
        )

      half = :binary.copy(<<0>>, 16_384)
      :ok = :gen_tcp.send(peer, for(_ <- 1..3, do: encode_frame(0x0, 0, sid, half)))

      assert_receive {:h2_stream, ^ref, {:data, bytes, false}}, 1_000
      total = collect_until(ref, byte_size(bytes), 3 * 16_384)
      assert total == 3 * 16_384

      :ok = H2ConnectionHolder.ack_recv(%{holder: holder, upstream_stream_id: sid}, total)

      # 49,152 drained is past the 32,767-byte thresholds of a holder started
      # without a lifted connection window: both levels are credited in full.
      {{:window_update, 0, ^total}, ps} = recv_one_frame(peer, ps)
      {{:window_update, ^sid, ^total}, _ps} = recv_one_frame(peer, ps)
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
      assert Registry.lookup(Alternera.Proxy.Streaming.H2HolderRegistry, key) == [],
             "holder registered before activation — a concurrent acquire/5 fast-path " <>
               "caller can grab it and open_stream on a socket that never delivers responses"

      :ok = :gen_tcp.controlling_process(holder_sock, holder)
      :ok = H2ConnectionHolder.activate(holder)

      assert [{^holder, _}] =
               Registry.lookup(Alternera.Proxy.Streaming.H2HolderRegistry, key)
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
      assert {:data, ^sid, true, "body", _} = dframe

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
      # W5.4: the default connection target is a MULTIPLE (4×) of the 4 MiB
      # per-stream target — equal targets let one stalled consumer pin the
      # whole shared window.
      {_holder, peer} = loopback_pair_with_holder(grow_conn_window: true)

      {frame, _ps} = recv_one_frame(peer, peer_state())
      assert {:window_update, 0, increment} = frame
      assert increment == 4 * 4_194_304 - 65_535
    end

    test "conn_window_target_for/1 sizes the connection target as a capped multiple (W5.4)" do
      # 4× the per-stream target…
      assert H2ConnectionHolder.conn_window_target_for(65_535) == 4 * 65_535
      assert H2ConnectionHolder.conn_window_target_for(1_048_576) == 4 * 1_048_576
      # …capped at 16 MiB (the max stream tier × 4).
      assert H2ConnectionHolder.conn_window_target_for(4_194_304) == 16_777_216
      assert H2ConnectionHolder.conn_window_target_for(8_388_608) == 16_777_216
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
      assert {:data, ^sid, false, payload, _} = dframe
      assert byte_size(payload) == 100
    end
  end

  describe "zero-increment WINDOW_UPDATE (RFC 7540 §6.9)" do
    test "on a stream: RST_STREAM(PROTOCOL_ERROR), slot released, connection survives" do
      {holder, peer} = loopback_pair_with_holder()

      {:ok, %{upstream_stream_id: sid, ref: ref}} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          true
        )

      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)

      # WINDOW_UPDATE with increment = 0 on the stream — must NOT crash the
      # holder; it answers RST_STREAM(PROTOCOL_ERROR) and releases the slot.
      :ok = :gen_tcp.send(peer, encode_frame(0x8, 0, sid, <<0::1, 0::31>>))

      {frame, _ps} = recv_one_frame(peer, ps)
      assert {:rst_stream, ^sid, 0x1} = frame

      # Caller is told the stream was reset so it can finalize.
      assert_receive {:h2_stream, ^ref, {:rst_stream, 0x1}}, 1_000

      # Holder survives with the slot released.
      assert {:ok, %{open_streams: 0, draining?: false}} = H2ConnectionHolder.capacity(holder)
    end

    test "on the connection (stream 0): GOAWAY(PROTOCOL_ERROR) + closed broadcast, no crash" do
      {holder, peer} = loopback_pair_with_holder()

      {:ok, _handle} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          true
        )

      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)

      # Connection-level WINDOW_UPDATE with increment = 0 — orderly
      # GOAWAY(PROTOCOL_ERROR) + close, with live callers notified.
      :ok = :gen_tcp.send(peer, encode_frame(0x8, 0, 0, <<0::1, 0::31>>))

      {frame, _ps} = recv_one_frame(peer, ps)
      assert {:goaway, _last_id, 0x1, _debug} = frame

      assert_receive {:h2_holder, ^holder, {:closed, {:protocol_error, :zero_window_increment}}},
                     1_000

      # Exactly one close notification (terminate/2 must not double-notify).
      refute_receive {:h2_holder, ^holder, {:closed, _}}, 200
    end
  end

  describe "malformed upstream PRIORITY (RFC 9113 §6.3 / §6.4)" do
    test "on a stream we hold: RST_STREAM(FRAME_SIZE_ERROR), slot released" do
      {holder, peer} = loopback_pair_with_holder()

      {:ok, %{upstream_stream_id: sid, ref: ref}} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          true
        )

      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)

      # PRIORITY with a 4-octet payload: §6.3 makes it a STREAM error.
      :ok = :gen_tcp.send(peer, encode_frame(0x2, 0, sid, <<0::32>>))

      {frame, _ps} = recv_one_frame(peer, ps)
      assert {:rst_stream, ^sid, 0x6} = frame

      assert_receive {:h2_stream, ^ref, {:rst_stream, 0x6}}, 1_000
      assert {:ok, %{open_streams: 0}} = H2ConnectionHolder.capacity(holder)
    end

    test "on a stream we never opened: no RST_STREAM, holder survives" do
      # §6.4 forbids RST_STREAM on an idle stream, and a conformant upstream
      # must treat one as a CONNECTION error — which on this shared,
      # multi-tenant holder would take down every tenant's in-flight streams
      # over one malformed PRIORITY. PRIORITY is legal on an idle stream, so
      # the frame can genuinely arrive for a sid we never opened.
      {holder, peer} = loopback_pair_with_holder()

      {:ok, %{upstream_stream_id: sid, ref: ref}} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          true
        )

      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)

      # An even sid is one we can never have opened.
      :ok = :gen_tcp.send(peer, encode_frame(0x2, 0, 2, <<0::32>>))

      # Nothing on the wire for it, and our live stream is untouched.
      refute_receive {:h2_stream, ^ref, {:rst_stream, _}}, 200

      :ok = :gen_tcp.send(peer, encode_frame(0x6, 0, 0, "12345678"))
      {frame, _ps} = recv_one_frame(peer, ps)
      assert {:ping, true, "12345678"} = frame

      assert {:ok, %{open_streams: 1, draining?: false}} = H2ConnectionHolder.capacity(holder)
      assert sid > 0
    end
  end

  describe "terminate/2 close broadcast" do
    test "stopping the holder notifies live stream callers instead of letting them stall" do
      {holder, _peer} = loopback_pair_with_holder()

      {:ok, _handle} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          true
        )

      :ok = GenServer.stop(holder, :normal)

      assert_receive {:h2_holder, ^holder, {:closed, :holder_terminated}}, 1_000
    end

    test "an already-broadcast close path is not double-notified from terminate/2" do
      {holder, peer} = loopback_pair_with_holder()

      {:ok, _handle} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          true
        )

      ps = peer_state()
      {_, _ps} = recv_one_frame(peer, ps)

      # Peer closes the socket — handle_info broadcasts :upstream_closed,
      # then the holder stops and terminate/2 runs. The guard must keep the
      # second broadcast from firing.
      :ok = :gen_tcp.close(peer)

      assert_receive {:h2_holder, ^holder, {:closed, :upstream_closed}}, 1_000
      refute_receive {:h2_holder, ^holder, {:closed, _}}, 200
    end
  end

  describe "trailers behind window-blocked DATA" do
    test "trailing HEADERS is deferred until pending DATA drains — no DATA after END_STREAM" do
      # initial_window_size 256 + max_frame_size 128: a 1024-byte send puts
      # 256 bytes on the wire and buffers 768 in `pending`.
      {holder, peer} =
        loopback_pair_with_holder(peer_settings: [initial_window_size: 256, max_frame_size: 128])

      {:ok, handle} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "POST"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          false
        )

      %{upstream_stream_id: sid, ref: ref} = handle

      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)

      :ok = H2ConnectionHolder.send_data(handle, String.duplicate("a", 1024), false)
      assert_receive {:h2_stream, ^ref, :flow_paused}, 500

      # Trailers sent while 768 bytes are still window-blocked. The holder
      # must queue them, NOT emit HEADERS+END_STREAM ahead of the DATA.
      assert :ok = H2ConnectionHolder.send_trailers(handle, [{"x-checksum", "abc"}])

      # Everything currently on the wire is DATA (256 bytes) — no HEADERS.
      {pre_frames, ps} = recv_frames_until_quiet(peer, ps)
      assert Enum.all?(pre_frames, &match?({:data, ^sid, false, _, _}, &1))

      assert pre_frames |> Enum.map(fn {:data, _, _, d, _} -> byte_size(d) end) |> Enum.sum() ==
               256

      # Open the window; the remaining 768 DATA bytes must arrive BEFORE the
      # trailing HEADERS(+END_STREAM).
      :ok = :gen_tcp.send(peer, encode_frame(0x8, 0, sid, <<0::1, 2048::31>>))
      assert_receive {:h2_stream, ^ref, :flow_resumed}, 500

      {post_frames, _ps} = recv_frames_until_quiet(peer, ps)

      data_bytes =
        post_frames
        |> Enum.filter(&match?({:data, ^sid, _, _, _}, &1))
        |> Enum.map(fn {:data, _, _, d, _} -> byte_size(d) end)
        |> Enum.sum()

      assert data_bytes == 768

      # The trailing HEADERS must be the LAST frame and carry END_STREAM.
      assert {:headers, ^sid, true, true, block} = List.last(post_frames)
      {:ok, decoded, _} = H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), block)
      assert decoded == [{"x-checksum", "abc"}]
    end

    test "trailers with no pending DATA are sent immediately" do
      {holder, peer} = loopback_pair_with_holder()

      {:ok, handle} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "POST"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
          false
        )

      %{upstream_stream_id: sid} = handle

      ps = peer_state()
      {_, ps} = recv_one_frame(peer, ps)

      :ok = H2ConnectionHolder.send_data(handle, "body", false)
      assert :ok = H2ConnectionHolder.send_trailers(handle, [{"x-done", "1"}])

      {dframe, ps} = recv_one_frame(peer, ps)
      assert {:data, ^sid, false, "body", _} = dframe

      {hframe, _ps} = recv_one_frame(peer, ps)
      assert {:headers, ^sid, true, true, _block} = hframe
    end
  end

  # Read and parse frames until the socket goes quiet for 200 ms. Frames
  # already parsed-but-unconsumed (ps.pending) come first to preserve order.
  defp recv_frames_until_quiet(sock, ps) do
    {frames, ps} = do_recv_quiet(sock, %{ps | pending: []}, ps.pending)

    # Drop connection-management control frames (SETTINGS / WINDOW_UPDATE / PING)
    # the codec may interleave at any time — e.g. a MAX_CONCURRENT_STREAMS
    # re-advertisement when the shared StreamBudget is churned by other H2 tests
    # under full-suite load. Callers reason only about content frames
    # (DATA / HEADERS), so filtering here keeps their ordering assertions stable
    # without changing intent.
    content =
      Enum.reject(frames, fn
        {:settings, _, _} -> true
        {:window_update, _, _} -> true
        {:ping, _, _} -> true
        _ -> false
      end)

    {content, ps}
  end

  defp do_recv_quiet(sock, ps, acc) do
    case :gen_tcp.recv(sock, 0, 200) do
      {:ok, bytes} ->
        {:ok, frames, router} = H2FrameRouter.feed(ps.router, bytes)
        do_recv_quiet(sock, %{ps | router: router}, acc ++ frames)

      {:error, :timeout} ->
        {acc, ps}
    end
  end

  # ── select_from_capacities/1: holder reuse + outbound-pressure signal ──────
  # Pure selection over candidate capacity replies. `saturated?` (2nd element of
  # the `:spawn_new` tuple) is what drives `StreamBudget.report_outbound_pressure`
  # in `acquire/5`, so cover its edges precisely.

  # Identity-stable pid for capacity fixtures — needn't stay alive; the function
  # only compares pid identity.
  defp fake_pid, do: spawn(fn -> :ok end)

  describe "select_from_capacities/1" do
    test "empty pool → spawn, NOT saturated (cold start, no pressure)" do
      assert {:spawn_new, false} = H2ConnectionHolder.select_from_capacities([])
    end

    test "a holder with headroom (<80%) is reused" do
      p = fake_pid()

      assert {:ok, ^p} =
               H2ConnectionHolder.select_from_capacities([
                 {p, {:ok, %{open_streams: 50, max_streams: 100, draining?: false}}}
               ])
    end

    test "a lone holder at ≥80% → spawn + saturated (pressure)" do
      p = fake_pid()

      assert {:spawn_new, true} =
               H2ConnectionHolder.select_from_capacities([
                 {p, {:ok, %{open_streams: 90, max_streams: 100, draining?: false}}}
               ])
    end

    test "a holder whose upstream allows no streams is full, and counts against the cap" do
      p = fake_pid()
      zero = [{p, {:ok, %{open_streams: 0, max_streams: 0, draining?: false}}}]

      # Under the cap another connection may be opened, under pressure.
      assert {:spawn_new, true} = H2ConnectionHolder.select_from_capacities(zero)

      assert {:spawn_new, true} =
               H2ConnectionHolder.select_from_capacities(zero, max_holders: 2)

      # At the cap there is nothing to reuse and nothing more to open.
      assert {:exhausted, true} =
               H2ConnectionHolder.select_from_capacities(zero, max_holders: 1)
    end

    test "80% exactly is saturated (>= threshold)" do
      p = fake_pid()

      assert {:spawn_new, true} =
               H2ConnectionHolder.select_from_capacities([
                 {p, {:ok, %{open_streams: 80, max_streams: 100, draining?: false}}}
               ])
    end

    test "picks the least-loaded reusable holder; not saturated when one has headroom" do
      busy = fake_pid()
      idle = fake_pid()

      assert {:ok, ^idle} =
               H2ConnectionHolder.select_from_capacities([
                 {busy, {:ok, %{open_streams: 70, max_streams: 100, draining?: false}}},
                 {idle, {:ok, %{open_streams: 20, max_streams: 100, draining?: false}}}
               ])
    end

    test "all holders ≥80% → spawn + saturated" do
      a = fake_pid()
      b = fake_pid()

      assert {:spawn_new, true} =
               H2ConnectionHolder.select_from_capacities([
                 {a, {:ok, %{open_streams: 90, max_streams: 100, draining?: false}}},
                 {b, {:ok, %{open_streams: 85, max_streams: 100, draining?: false}}}
               ])
    end

    test "draining holders are skipped and are NOT a saturation signal" do
      p = fake_pid()

      assert {:spawn_new, false} =
               H2ConnectionHolder.select_from_capacities([{p, {:ok, %{draining?: true}}}])
    end

    test ":skip candidates (dead / bad reply) are ignored, not saturation" do
      p = fake_pid()
      assert {:spawn_new, false} = H2ConnectionHolder.select_from_capacities([{p, :skip}])
    end

    test "an :infinity-capacity holder is always reusable" do
      p = fake_pid()

      assert {:ok, ^p} =
               H2ConnectionHolder.select_from_capacities([
                 {p, {:ok, %{open_streams: 100_000, max_streams: :infinity, draining?: false}}}
               ])
    end

    test "a saturated holder alongside a draining one still signals saturation" do
      sat = fake_pid()
      draining = fake_pid()

      assert {:spawn_new, true} =
               H2ConnectionHolder.select_from_capacities([
                 {draining, {:ok, %{draining?: true}}},
                 {sat, {:ok, %{open_streams: 95, max_streams: 100, draining?: false}}}
               ])
    end
  end

  # ── select_from_capacities/2: the tenant's busy threshold + connection cap ──
  # `http2_busy_threshold` and `http2_max_connections_per_host` arrive as the
  # `:busy_threshold` / `:max_holders` selection opts.
  describe "select_from_capacities/2 — tenant rules" do
    test "the busy threshold decides when a holder stops being reused" do
      p = fake_pid()
      caps = [{p, {:ok, %{open_streams: 60, max_streams: 100, draining?: false}}}]

      assert {:ok, ^p} = H2ConnectionHolder.select_from_capacities(caps, busy_threshold: 1.0)

      assert {:spawn_new, true} =
               H2ConnectionHolder.select_from_capacities(caps, busy_threshold: 0.5)
    end

    test "at the connection cap the least-loaded holder with a free slot is reused, flagged saturated" do
      fuller = fake_pid()
      emptier = fake_pid()

      caps = [
        {fuller, {:ok, %{open_streams: 99, max_streams: 100, draining?: false}}},
        {emptier, {:ok, %{open_streams: 90, max_streams: 100, draining?: false}}}
      ]

      assert {:spawn_new, true} = H2ConnectionHolder.select_from_capacities(caps, max_holders: 3)

      assert {:ok, ^emptier, :saturated} =
               H2ConnectionHolder.select_from_capacities(caps, max_holders: 2)
    end

    test "at the connection cap with every holder full the acquire is exhausted" do
      a = fake_pid()
      b = fake_pid()

      caps = [
        {a, {:ok, %{open_streams: 100, max_streams: 100, draining?: false}}},
        {b, {:ok, %{open_streams: 100, max_streams: 100, draining?: false}}}
      ]

      assert {:exhausted, true} = H2ConnectionHolder.select_from_capacities(caps, max_holders: 2)
    end

    test "draining holders do not count toward the cap" do
      draining = fake_pid()
      full = fake_pid()

      caps = [
        {draining, {:ok, %{draining?: true}}},
        {full, {:ok, %{open_streams: 100, max_streams: 100, draining?: false}}}
      ]

      assert {:spawn_new, true} = H2ConnectionHolder.select_from_capacities(caps, max_holders: 2)
    end

    test "an :infinity holder is reused at the cap without a saturation flag" do
      p = fake_pid()
      caps = [{p, {:ok, %{open_streams: 5_000, max_streams: :infinity, draining?: false}}}]

      assert {:ok, ^p} = H2ConnectionHolder.select_from_capacities(caps, max_holders: 1)
    end
  end

  # ── pool recreation: stale-generation lookup + close_when_idle/1 ───────────
  describe "pool recreation support" do
    test "stale_holder_pids/2 lists the tenant's holders below a generation" do
      tenant = "gen-tenant-#{System.unique_integer([:positive])}"
      key = {tenant, "upstream.example", 443, :https, false, nil, 0}
      {holder, _peer} = loopback_pair_with_holder(registry_key: key, tenant_id: tenant)

      assert H2ConnectionHolder.stale_holder_pids(tenant, 0) == []
      assert H2ConnectionHolder.stale_holder_pids(tenant, 1) == [holder]
      assert H2ConnectionHolder.stale_holder_pids("other-tenant", 1) == []
    end

    test "close_when_idle/1 on an idle holder sends GOAWAY and stops it" do
      {holder, peer} = loopback_pair_with_holder()
      Process.unlink(holder)
      ref = Process.monitor(holder)

      :ok = H2ConnectionHolder.close_when_idle(holder)

      assert_receive {:DOWN, ^ref, :process, ^holder, :normal}, 2_000
      assert goaway_received?(peer)
    end

    test "close_when_idle/1 on a busy holder waits for its last stream" do
      {holder, _peer} = loopback_pair_with_holder()
      Process.unlink(holder)
      ref = Process.monitor(holder)

      {:ok, handle} =
        H2ConnectionHolder.open_stream(
          holder,
          [{":method", "GET"}, {":scheme", "https"}, {":path", "/"}, {":authority", "u"}],
          true
        )

      :ok = H2ConnectionHolder.close_when_idle(holder)

      # Retired: no longer selectable, but the open stream keeps it alive.
      assert {:ok, %{draining?: true, open_streams: 1}} = H2ConnectionHolder.capacity(holder)
      refute_receive {:DOWN, ^ref, :process, ^holder, _}, 200

      GenServer.cast(holder, {:reset_stream, handle.upstream_stream_id, 0x8})
      assert_receive {:DOWN, ^ref, :process, ^holder, :normal}, 2_000
    end
  end

  # Scan the peer socket for a GOAWAY frame (type 0x7) among whatever the
  # holder wrote, one frame at a time.
  defp goaway_received?(peer, acc \\ <<>>) do
    case :gen_tcp.recv(peer, 0, 1_000) do
      {:ok, bytes} ->
        scan_for_goaway(acc <> bytes, peer)

      {:error, _} ->
        scan_frames(acc)
    end
  end

  defp scan_for_goaway(buf, peer) do
    case scan_frames(buf) do
      true -> true
      false -> goaway_received?(peer, buf)
    end
  end

  defp scan_frames(<<len::24, type, _flags, _sid::32, rest::binary>>)
       when byte_size(rest) >= len do
    <<_payload::binary-size(^len), tail::binary>> = rest
    type == 0x7 or scan_frames(tail)
  end

  defp scan_frames(_), do: false
end

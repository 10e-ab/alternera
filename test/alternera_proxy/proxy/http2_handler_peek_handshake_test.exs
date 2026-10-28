defmodule AlterneraProxy.Proxy.Http2HandlerPeekHandshakeTest do
  @moduledoc """
  The HEADERS-peek loop in `Http2Handler.attempt_streaming_forward/4` is the
  H2 endpoint for every forward-door H2 connection until the first HEADERS
  arrives. RFC 9113 §6.5.3: a SETTINGS frame MUST be acknowledged
  immediately — and a client that completes the handshake before opening a
  stream (h2spec, strict nghttp2-based tooling) waits for that ACK before
  it sends any request. Until 2026-08-23 the peek loop answered only PINGs
  inline and left the SETTINGS ACK to the codec, which never ran because the
  request never came: finding F13, 43 of 44 h2spec `generic` cases timing
  out on the forward door. This file pins the handshake half of the fix;
  `H2HolderCodecTest` pins the no-double-ACK half.

  Async: the dispatcher is started with `TestHelpers.spawn_link_in_tree/1`,
  so it carries the test's `$callers` and reaches the test's private sandbox
  connections (`checkout_proxy_repos!(shared: false)`).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Http2Handler
  alias AlterneraProxy.Proxy.Streaming.H2FrameRouter

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!(shared: false)
    :ok
  end

  defp loopback_pair do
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

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    server =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "loopback accept timeout"
      end

    {client, server}
  end

  defp encode_frame(type, flags, stream_id, payload) do
    <<byte_size(payload)::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  # Every frame the peer sends within `timeout_ms` of silence.
  defp recv_frames(sock, timeout_ms) do
    recv_frames(sock, timeout_ms, H2FrameRouter.new(), [])
  end

  defp recv_frames(sock, timeout_ms, router, acc) do
    case :gen_tcp.recv(sock, 0, timeout_ms) do
      {:ok, bytes} ->
        {:ok, frames, router} = H2FrameRouter.feed(router, bytes)
        recv_frames(sock, timeout_ms, router, acc ++ frames)

      # A refusal sends its GOAWAY and then closes, so the frames already
      # read are the answer.
      {:error, reason} when reason in [:timeout, :closed] ->
        acc
    end
  end

  # Every frame the peer sends up to its ACK of a sentinel PING, sentinel
  # excluded. The peek answers frames in the order it reads them, so once the
  # ACK is here nothing sent before the PING can still be pending — the answer
  # is complete without waiting out a silence timeout.
  @sentinel "sentinel"
  defp sentinel_ping, do: encode_frame(0x6, 0x0, 0, @sentinel)

  defp recv_through_sentinel(sock, timeout_ms) do
    recv_through_sentinel(sock, timeout_ms, H2FrameRouter.new(), [])
  end

  defp recv_through_sentinel(sock, timeout_ms, router, acc) do
    case Enum.split_while(acc, &(&1 != {:ping, true, @sentinel})) do
      {before, [_ack | _]} ->
        before

      {_, []} ->
        case :gen_tcp.recv(sock, 0, timeout_ms) do
          {:ok, bytes} ->
            {:ok, frames, router} = H2FrameRouter.feed(router, bytes)
            recv_through_sentinel(sock, timeout_ms, router, acc ++ frames)

          {:error, reason} when reason in [:timeout, :closed] ->
            flunk("no ACK for the sentinel PING; got #{inspect(acc)}")
        end
    end
  end

  # Runs the dispatcher the way the plain h2c listener does
  # (`HttpProxyServer.handle_http2_connection/4`): preface already validated,
  # no tenant, everything after the preface in `:remaining_data`.
  defp start_dispatcher(server_sock, remaining_data) do
    parent = self()

    pid =
      spawn_link(fn ->
        receive do
          :start ->
            result =
              Http2Handler.dispatch_streaming_or_handle(server_sock, nil,
                protocol: :http2_prior_knowledge,
                remaining_data: remaining_data,
                connection_id: nil,
                client_ip: "127.0.0.1",
                user_id: nil,
                ip_auth_info: %{},
                auth_info: %{},
                socket_type: :gen_tcp,
                settings_sent: false
              )

            send(parent, {:dispatcher_done, result})
        end
      end)

    :ok = :gen_tcp.controlling_process(server_sock, pid)
    send(pid, :start)
    pid
  end

  test "the client's SETTINGS is ACKed during the HEADERS peek, before any request" do
    {client, server} = loopback_pair()
    Process.flag(:trap_exit, true)

    # The listener hands the dispatcher whatever followed the preface in the
    # first read; h2spec writes preface + SETTINGS in one go.
    client_settings = encode_frame(0x4, 0x0, 0, <<>>)
    _pid = start_dispatcher(server, client_settings <> sentinel_ping())

    # Server preface: SETTINGS, its WINDOW_UPDATE lift — and now the ACK.
    # No HEADERS has been sent and none will be.
    frames = recv_through_sentinel(client, 5_000)

    assert [{:settings, false, _}, {:window_update, 0, _} | rest] = frames,
           "expected the server preface first, got #{inspect(frames)}"

    assert [{:settings, true, []}] == rest,
           "the peek loop must ACK the client's SETTINGS without waiting for HEADERS; " <>
             "after the preface it sent #{inspect(rest)}"

    # A second SETTINGS mid-peek (h2spec's 6.5.x cases do this before any
    # stream) is ACKed the same way.
    :ok =
      :gen_tcp.send(client, encode_frame(0x4, 0x0, 0, <<0x3::16, 100::32>>) <> sentinel_ping())

    assert [{:settings, true, []}] == recv_through_sentinel(client, 5_000)

    # ACK the server's SETTINGS — acknowledging ours is already done, so the
    # handshake completes from the client's point of view; it would now send
    # HEADERS. We hang up instead, which the dispatcher reports as a closed
    # peek (info-level; the client went away before asking for anything).
    :ok = :gen_tcp.send(client, encode_frame(0x4, 0x1, 0, <<>>))
    :gen_tcp.close(client)

    assert_receive {:dispatcher_done, {:error, {:recv_for_headers, :closed}}}, 5_000
  end

  test "PING during the peek is still answered inline alongside the SETTINGS ACK" do
    {client, server} = loopback_pair()
    Process.flag(:trap_exit, true)

    # Nothing after the preface in the first read this time.
    _pid = start_dispatcher(server, sentinel_ping())

    assert [{:settings, false, _}, {:window_update, 0, _}] =
             recv_through_sentinel(client, 5_000)

    :ok =
      :gen_tcp.send(
        client,
        encode_frame(0x4, 0x0, 0, <<>>) <>
          encode_frame(0x6, 0x0, 0, "h2spec!!") <> sentinel_ping()
      )

    assert [{:settings, true, []}, {:ping, true, "h2spec!!"}] ==
             recv_through_sentinel(client, 5_000)

    :gen_tcp.close(client)
    assert_receive {:dispatcher_done, {:error, {:recv_for_headers, :closed}}}, 5_000
  end

  describe "SETTINGS values are validated before they are ACKed (RFC 9113 §6.5.2)" do
    # An ACK asserts the settings were applied (§6.5.3). ACKing a value we
    # are required to reject tells the peer two contradictory things, and
    # made the forward door disagree with the reverse door — which has no
    # peek — on h2spec's 6.5.2 cases (F15).
    for {name, payload, code} <- [
          {"ENABLE_PUSH other than 0/1", <<0x2::16, 2::32>>, 0x1},
          {"MAX_FRAME_SIZE below 2^14", <<0x5::16, 1::32>>, 0x1},
          {"INITIAL_WINDOW_SIZE above 2^31-1", <<0x4::16, 2_147_483_648::32>>, 0x3}
        ] do
      test "#{name} is refused with GOAWAY, not ACKed" do
        {client, server} = loopback_pair()
        Process.flag(:trap_exit, true)

        _pid = start_dispatcher(server, encode_frame(0x4, 0x0, 0, unquote(payload)))

        frames = recv_frames(client, 1_000)

        refute Enum.any?(frames, &match?({:settings, true, _}, &1)),
               "an invalid SETTINGS must not be ACKed; got #{inspect(frames)}"

        # PROTOCOL_ERROR / FLOW_CONTROL_ERROR from the validator itself —
        # not the generic HTTP_1_1_REQUIRED refusal code.
        assert Enum.any?(frames, &match?({:goaway, _, unquote(code), _}, &1)),
               "expected GOAWAY(#{unquote(code)}), got #{inspect(frames)}"

        assert_receive {:dispatcher_done, {:error, {:invalid_settings, unquote(code), _}}}, 5_000

        :gen_tcp.close(client)
      end
    end
  end

  describe "a framing error in the peek is coded as one, not HTTP_1_1_REQUIRED (candidate #21)" do
    # The peek's router runs in front of the codec for everything up to the
    # first HEADERS, and `refuse_connection/3` coded EVERY reason but invalid
    # SETTINGS as HTTP_1_1_REQUIRED (0x0D) — telling the peer to retry over
    # HTTP/1.1 for a framing mistake HTTP/1.1 cannot fix, and leaving the two
    # doors answering the same bytes differently (the reverse listener has no
    # peek: its codec answers PROTOCOL_ERROR). Without this map the F20/F21
    # router fixes turn forward-door timeouts into wrong-code GOAWAYs and the
    # h2spec cases stay red.
    test "PRIORITY interleaved in a header block → GOAWAY(PROTOCOL_ERROR)" do
      {client, server} = loopback_pair()
      Process.flag(:trap_exit, true)

      # HEADERS without END_HEADERS, then a PRIORITY frame: RFC 9113 §6.10
      # says the sequence must be aborted with a connection PROTOCOL_ERROR.
      interleaved =
        encode_frame(0x1, 0x0, 1, "partial-block") <>
          encode_frame(0x2, 0x0, 1, <<0::1, 3::31, 15::8>>)

      _pid = start_dispatcher(server, interleaved)

      frames = recv_frames(client, 2_000)

      assert Enum.any?(frames, &match?({:goaway, _, 0x1, _}, &1)),
             "expected GOAWAY(PROTOCOL_ERROR=0x1), got #{inspect(frames)}"

      refute Enum.any?(frames, &match?({:goaway, _, 0x0D, _}, &1)),
             "HTTP_1_1_REQUIRED is a lie for a framing error; got #{inspect(frames)}"

      assert_receive {:dispatcher_done, {:error, {:frame_parse, :continuation_interleaved}}},
                     5_000

      :gen_tcp.close(client)
    end

    test "PRIORITY on stream 0 → GOAWAY(PROTOCOL_ERROR)" do
      {client, server} = loopback_pair()
      Process.flag(:trap_exit, true)

      _pid = start_dispatcher(server, encode_frame(0x2, 0x0, 0, <<0::1, 1::31, 15::8>>))

      frames = recv_frames(client, 2_000)

      assert Enum.any?(frames, &match?({:goaway, _, 0x1, _}, &1)),
             "expected GOAWAY(PROTOCOL_ERROR=0x1), got #{inspect(frames)}"

      assert_receive {:dispatcher_done, {:error, {:frame_parse, :protocol_error}}}, 5_000

      :gen_tcp.close(client)
    end

    test "a frame larger than SETTINGS_MAX_FRAME_SIZE → GOAWAY(FRAME_SIZE_ERROR)" do
      {client, server} = loopback_pair()
      Process.flag(:trap_exit, true)

      # A 9-byte header claiming a payload above the 2^14 default. The router
      # refuses on the header alone, so the payload need not follow.
      oversized = <<16_385::24, 0x6::8, 0x0::8, 0::1, 0::31>>
      _pid = start_dispatcher(server, oversized)

      frames = recv_frames(client, 2_000)

      assert Enum.any?(frames, &match?({:goaway, _, 0x6, _}, &1)),
             "expected GOAWAY(FRAME_SIZE_ERROR=0x6), got #{inspect(frames)}"

      assert_receive {:dispatcher_done, {:error, {:frame_parse, :frame_size_error}}}, 5_000

      :gen_tcp.close(client)
    end
  end

  describe "an empty :authority in the peek" do
    test "is refused as a missing authority, not dialed as host \"\"" do
      # HPACK static index 1 is `:authority` with an EMPTY value, and
      # `H2HpackCodecPair` normalizes the decoded `nil` to `""` — so the
      # peek's `if authority` presence check saw a truthy empty string and
      # dispatched a dial to host "", turning a malformed request into an
      # upstream error blamed on the backend.
      {client, server} = loopback_pair()
      Process.flag(:trap_exit, true)

      headers = encode_frame(0x1, 0x5, 1, <<0x81>>)
      _pid = start_dispatcher(server, headers)

      assert_receive {:dispatcher_done, {:error, :missing_authority}}, 5_000
      :gen_tcp.close(client)
    end
  end

  describe "the peek answers the connection-level errors it used to ignore (F15)" do
    # Passing these through was not harmless deferral. The codec that would
    # catch them only starts once a HEADERS has named an `:authority`, and none
    # of these cases ever sends one — so the frame was ignored, no HEADERS came,
    # and the peer waited out its timeout. Four h2spec cases on the forward door
    # (`6.9/1`, `6.9.1/2`, `8.2/1`) plus the four idle-stream cases the reverse
    # door already answered from the codec.
    defp peek_refusal_frames(remaining_data) do
      {client, server} = loopback_pair()
      Process.flag(:trap_exit, true)
      _pid = start_dispatcher(server, remaining_data)
      frames = recv_frames(client, 2_000)
      {client, frames}
    end

    # For a frame the peek must NOT refuse: the connection stays open, so read
    # up to a sentinel PING sent behind it instead of waiting for silence.
    defp peek_passthrough_frames(remaining_data) do
      {client, server} = loopback_pair()
      Process.flag(:trap_exit, true)
      _pid = start_dispatcher(server, remaining_data <> sentinel_ping())
      {client, recv_through_sentinel(client, 5_000)}
    end

    defp assert_goaway(frames, code, label) do
      assert Enum.any?(frames, &match?({:goaway, _, ^code, _}, &1)),
             "#{label}: expected GOAWAY(#{code}), got #{inspect(frames)}"
    end

    test "a client-sent PUSH_PROMISE → GOAWAY(PROTOCOL_ERROR) (h2spec 8.2/1)" do
      # PUSH_PROMISE on stream 1: promised stream id 2, END_HEADERS, empty block.
      pp = encode_frame(0x5, 0x4, 1, <<0::1, 2::31>>)
      {client, frames} = peek_refusal_frames(pp)

      assert_goaway(frames, 0x1, "client PUSH_PROMISE")
      assert_receive {:dispatcher_done, {:error, :client_push_promise}}, 5_000
      :gen_tcp.close(client)
    end

    test "a connection WINDOW_UPDATE with increment 0 → GOAWAY(PROTOCOL_ERROR) (h2spec 6.9/1)" do
      wu = encode_frame(0x8, 0x0, 0, <<0::1, 0::31>>)
      {client, frames} = peek_refusal_frames(wu)

      assert_goaway(frames, 0x1, "WINDOW_UPDATE increment 0")
      assert_receive {:dispatcher_done, {:error, :window_update_zero_increment}}, 5_000
      :gen_tcp.close(client)
    end

    test "connection WINDOW_UPDATEs summing past 2^31-1 → GOAWAY(FLOW_CONTROL_ERROR) (h2spec 6.9.1/2)" do
      # Neither frame overflows on its own — the peek has to keep a running
      # total across them, which is why the window is threaded through the read
      # loop rather than checked per frame.
      half = 2_147_483_647 - 65_535

      wus =
        encode_frame(0x8, 0x0, 0, <<0::1, half::31>>) <>
          encode_frame(0x8, 0x0, 0, <<0::1, 1::31>>)

      {client, frames} = peek_refusal_frames(wus)

      assert_goaway(frames, 0x3, "WINDOW_UPDATE overflow")
      assert_receive {:dispatcher_done, {:error, :connection_window_overflow}}, 5_000
      :gen_tcp.close(client)
    end

    test "a single connection WINDOW_UPDATE below the cap is still passed through" do
      # The counter is a CHECK, not a refusal machine: a legal credit must not
      # be answered at all, and the peek must go on waiting for HEADERS.
      wu = encode_frame(0x8, 0x0, 0, <<0::1, 1_000::31>>)
      {client, frames} = peek_passthrough_frames(wu)

      refute Enum.any?(frames, &match?({:goaway, _, _, _}, &1)),
             "a legal WINDOW_UPDATE must not be refused; got #{inspect(frames)}"

      :gen_tcp.close(client)
      assert_receive {:dispatcher_done, {:error, {:recv_for_headers, :closed}}}, 5_000
    end

    for {label, frame_bytes, kind} <- [
          {"DATA", {0x0, 0x0, 1, "hello"}, :data},
          {"RST_STREAM", {0x3, 0x0, 1, <<8::32>>}, :rst_stream},
          {"a stream WINDOW_UPDATE", {0x8, 0x0, 1, <<0::1, 100::31>>}, :window_update}
        ] do
      test "#{label} before any HEADERS is an idle-stream connection error (h2spec 5.1/x)" do
        {type, flags, sid, payload} = unquote(Macro.escape(frame_bytes))
        {client, frames} = peek_refusal_frames(encode_frame(type, flags, sid, payload))

        assert_goaway(frames, 0x1, "#{unquote(label)} on an idle stream")

        assert_receive {:dispatcher_done, {:error, {:idle_stream, unquote(kind)}}}, 5_000

        :gen_tcp.close(client)
      end
    end

    # A PRIORITY frame the router rejects is a STREAM error, so it is emitted
    # as a frame rather than an `{:error, _}` — which is what the codec needs
    # to RST one stream instead of tearing down the shared holder connection.
    # Before any HEADERS there is no stream to reset (§6.4 forbids RST_STREAM
    # on an idle stream), and the peek used to drop these on its catch-all and
    # go on waiting for a HEADERS that h2spec never sends, because h2spec was
    # waiting for our GOAWAY. The codec escalates the idle case; so must this.
    for {label, sid, payload, reason, code} <- [
          {"self-dependency", 1, <<0::1, 1::31, 15::8>>, :self_dependency, 0x1},
          {"a length other than 5 octets", 1, <<0::1, 1::31>>, :frame_size, 0x6}
        ] do
      test "a PRIORITY frame with #{label} before any HEADERS → GOAWAY (h2spec 5.3.1/2, 6.3/1)" do
        priority = encode_frame(0x2, 0x0, unquote(sid), unquote(payload))
        {client, frames} = peek_refusal_frames(priority)

        assert_goaway(frames, unquote(code), "PRIORITY with #{unquote(label)} on an idle stream")

        assert_receive {:dispatcher_done, {:error, {:idle_priority_error, unquote(reason)}}},
                       5_000

        :gen_tcp.close(client)
      end
    end

    test "a well-formed PRIORITY before any HEADERS is still passed through" do
      # §5.3.2 deprecates the priority signal, so a legal PRIORITY carries
      # nothing we act on — and refusing it would break every client that
      # still sends one ahead of its first request.
      priority = encode_frame(0x2, 0x0, 1, <<0::1, 3::31, 15::8>>)
      {client, frames} = peek_passthrough_frames(priority)

      refute Enum.any?(frames, &match?({:goaway, _, _, _}, &1)),
             "a legal PRIORITY must not be refused; got #{inspect(frames)}"

      :gen_tcp.close(client)
      assert_receive {:dispatcher_done, {:error, {:recv_for_headers, :closed}}}, 5_000
    end
  end
end

defmodule AlterneraProxy.Proxy.Streaming.H2FrameRouterTest do
  @moduledoc """
  TDD Phase 3.2 (T009) — failing-first tests for the streaming H2 frame router.

  Adapted from `test/alternera_proxy/proxy/h2_frame_router_test.exs` (which
  targets the feature-022 module path) onto the new `Streaming.*` namespace.
  Both tests coexist on disk during the migration; this one fails-to-compile
  until T032 lands.

  Contract: `specs/023-streaming-proxy/contracts/h2-codec.md` (sub-module
  H2FrameRouter).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.H2FrameRouter

  # RFC 7540 §6 frame type codes
  @data 0x0
  @headers 0x1
  @priority 0x2
  @rst_stream 0x3
  @settings 0x4
  @push_promise 0x5
  @ping 0x6
  @goaway 0x7
  @window_update 0x8
  @continuation 0x9
  @altsvc 0xA
  @origin 0xC
  @priority_update 0x10

  # Flags
  @flag_end_stream 0x1
  @flag_ack 0x1
  @flag_end_headers 0x4
  @flag_padded 0x8
  @flag_priority 0x20

  # Settings identifiers (RFC 7540 §6.5.2)
  @settings_header_table_size 0x1
  @settings_enable_push 0x2
  @settings_max_concurrent_streams 0x3
  @settings_initial_window_size 0x4
  @settings_max_frame_size 0x5
  @settings_max_header_list_size 0x6

  defp frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  defp feed_all(bytes) do
    {:ok, frames, _state} = H2FrameRouter.feed(H2FrameRouter.new(), bytes)
    frames
  end

  describe "DATA frames" do
    test "decodes a plain DATA frame without END_STREAM" do
      bin = frame(@data, 0, 7, "hello")
      assert [{:data, 7, false, "hello", 5}] = feed_all(bin)
    end

    test "decodes DATA with END_STREAM flag set" do
      bin = frame(@data, @flag_end_stream, 9, "bye")
      assert [{:data, 9, true, "bye", 3}] = feed_all(bin)
    end

    test "strips padding from DATA frames and emits the un-padded payload" do
      pad_len = 3
      payload = <<pad_len::8, "hello"::binary, 0, 0, 0>>
      bin = frame(@data, @flag_padded, 1, payload)
      assert [{:data, 1, false, "hello", 9}] = feed_all(bin)
    end
  end

  describe "HEADERS frames" do
    test "decodes a HEADERS frame with END_HEADERS and no END_STREAM" do
      block = <<0x82>>
      bin = frame(@headers, @flag_end_headers, 1, block)
      assert [{:headers, 1, false, true, ^block}] = feed_all(bin)
    end

    test "decodes a HEADERS frame with END_STREAM and END_HEADERS set" do
      block = <<0x82>>
      bin = frame(@headers, @flag_end_stream ||| @flag_end_headers, 3, block)
      assert [{:headers, 3, true, true, ^block}] = feed_all(bin)
    end

    test "decodes a HEADERS frame with priority bits and strips them" do
      block = <<0x82>>
      payload = <<0::1, 0::31, 15::8, block::binary>>
      bin = frame(@headers, @flag_end_headers ||| @flag_priority, 5, payload)
      assert [{:headers, 5, false, true, ^block}] = feed_all(bin)
    end

    test "reassembles HEADERS + CONTINUATION into one logical :headers frame" do
      block1 = <<0x82>>
      block2 = <<0x83>>
      headers_bin = frame(@headers, 0, 1, block1)
      cont_bin = frame(@continuation, @flag_end_headers, 1, block2)

      assert [{:headers, 1, false, true, <<0x82, 0x83>>}] = feed_all(headers_bin <> cont_bin)
    end
  end

  describe "CONTINUATION reassembly (RFC 7540 §6.10)" do
    test "preserves END_STREAM from the initiating HEADERS frame" do
      bin =
        frame(@headers, @flag_end_stream, 3, <<0x82>>) <>
          frame(@continuation, 0, 3, <<0x83>>) <>
          frame(@continuation, @flag_end_headers, 3, <<0x84>>)

      assert [{:headers, 3, true, true, <<0x82, 0x83, 0x84>>}] = feed_all(bin)
    end

    test "counts empty CONTINUATION fragments until they are taken" do
      bin =
        frame(@headers, 0, 1, <<0x82>>) <>
          frame(@continuation, 0, 1, <<>>) <>
          frame(@continuation, 0, 1, <<0x83>>) <>
          frame(@continuation, @flag_end_headers, 1, <<>>)

      {:ok, [{:headers, 1, false, true, <<0x82, 0x83>>}], state} =
        H2FrameRouter.feed(H2FrameRouter.new(), bin)

      assert {2, state} = H2FrameRouter.take_empty_continuations(state)
      assert {0, _state} = H2FrameRouter.take_empty_continuations(state)
    end

    test "buffers a partial header-block sequence across feed/2 calls" do
      state = H2FrameRouter.new()

      {:ok, [], state} = H2FrameRouter.feed(state, frame(@headers, 0, 1, <<0x82>>))
      {:ok, [], state} = H2FrameRouter.feed(state, frame(@continuation, 0, 1, <<0x83>>))

      {:ok, frames, _state} =
        H2FrameRouter.feed(state, frame(@continuation, @flag_end_headers, 1, <<0x84>>))

      assert frames == [{:headers, 1, false, true, <<0x82, 0x83, 0x84>>}]
    end

    test "reassembles a fragmented PUSH_PROMISE header block" do
      pp_payload = <<0::1, 4::31, 0x82>>

      bin =
        frame(@push_promise, 0, 1, pp_payload) <>
          frame(@continuation, @flag_end_headers, 1, <<0x83>>)

      assert [{:push_promise, 1, 4, <<0x82, 0x83>>}] = feed_all(bin)
    end

    test "bare CONTINUATION (no preceding HEADERS) is a protocol error" do
      bin = frame(@continuation, @flag_end_headers, 1, <<0x82>>)
      assert {:error, :unexpected_continuation} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "any frame interleaved in a header-block sequence is a protocol error" do
      bin = frame(@headers, 0, 1, <<0x82>>) <> frame(@data, 0, 1, "x")
      assert {:error, :continuation_interleaved} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "CONTINUATION for a different stream id is a protocol error" do
      bin =
        frame(@headers, 0, 1, <<0x82>>) <> frame(@continuation, @flag_end_headers, 3, <<0x83>>)

      assert {:error, :continuation_interleaved} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "accumulated header block beyond the 1 MiB sanity cap is an error" do
      fragment = :binary.copy(<<0>>, 16_384)

      bin =
        frame(@headers, 0, 1, fragment) <>
          (1..64
           |> Enum.map(fn _ -> frame(@continuation, 0, 1, fragment) end)
           |> IO.iodata_to_binary())

      assert {:error, :header_block_too_large} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "a header block of more frames than the cap is an error, however small they are" do
      # An empty CONTINUATION adds no bytes, so the size cap never sees it.
      empties = fn count ->
        1..count
        |> Enum.map(fn _ -> frame(@continuation, 0, 1, <<>>) end)
        |> IO.iodata_to_binary()
      end

      flood = frame(@headers, 0, 1, <<0x82>>) <> empties.(300)
      assert {:error, :header_block_too_large} = H2FrameRouter.feed(H2FrameRouter.new(), flood)

      # A block split into many frames, under the cap, is still reassembled.
      split =
        frame(@headers, 0, 1, <<0x82>>) <>
          empties.(100) <> frame(@continuation, @flag_end_headers, 1, <<0x83>>)

      assert {:ok, [{:headers, 1, false, true, <<0x82, 0x83>>}], _router} =
               H2FrameRouter.feed(H2FrameRouter.new(), split)
    end
  end

  # The byte and frame caps bound how much a header block holds, not how long
  # it stays open: every CONTINUATION is socket activity, so a peer that sends
  # one inside each idle timeout kept its block, and its connection, for 256
  # idle timeouts. The clock is the third argument of `feed/3`.
  describe "an open header block has a deadline" do
    test "a block still open 30 seconds after its first frame is refused" do
      {:ok, [], router} =
        H2FrameRouter.feed(H2FrameRouter.new(), frame(@headers, 0, 1, <<0x82>>), 0)

      # Inside the deadline a CONTINUATION is taken, and does not extend it.
      {:ok, [], router} = H2FrameRouter.feed(router, frame(@continuation, 0, 1, <<>>), 29_000)

      assert {:error, :header_block_timeout} =
               H2FrameRouter.feed(router, frame(@continuation, 0, 1, <<>>), 30_001)

      # Ending the block does not excuse it either.
      assert {:error, :header_block_timeout} =
               H2FrameRouter.feed(
                 router,
                 frame(@continuation, @flag_end_headers, 1, <<0x83>>),
                 30_001
               )
    end

    test "a block that ends inside the deadline is reassembled" do
      {:ok, [], router} =
        H2FrameRouter.feed(H2FrameRouter.new(), frame(@headers, 0, 1, <<0x82>>), 0)

      assert {:ok, [{:headers, 1, false, true, <<0x82, 0x83>>}], _router} =
               H2FrameRouter.feed(
                 router,
                 frame(@continuation, @flag_end_headers, 1, <<0x83>>),
                 30_000
               )
    end

    test "the next block starts its own deadline" do
      first =
        frame(@headers, 0, 1, <<0x82>>) <> frame(@continuation, @flag_end_headers, 1, <<0x83>>)

      {:ok, [_headers], router} = H2FrameRouter.feed(H2FrameRouter.new(), first, 0)
      {:ok, [], router} = H2FrameRouter.feed(router, frame(@headers, 0, 3, <<0x82>>), 100_000)

      assert {:ok, [{:headers, 3, false, true, <<0x82, 0x83>>}], _router} =
               H2FrameRouter.feed(
                 router,
                 frame(@continuation, @flag_end_headers, 3, <<0x83>>),
                 120_000
               )
    end
  end

  describe "encode_headers_with_continuation/4" do
    test "a block that fits emits a single HEADERS frame with END_HEADERS" do
      iodata = H2FrameRouter.encode_headers_with_continuation(5, <<0x82, 0x83>>, false, 16_384)

      assert [{:headers, 5, false, true, <<0x82, 0x83>>}] =
               feed_all(IO.iodata_to_binary(iodata))
    end

    test "sets END_STREAM on the HEADERS frame when end_stream? is true" do
      iodata = H2FrameRouter.encode_headers_with_continuation(5, <<0x82>>, true, 16_384)
      assert [{:headers, 5, true, true, <<0x82>>}] = feed_all(IO.iodata_to_binary(iodata))
    end

    test "splits an oversized block into HEADERS + CONTINUATION, none above max_frame_size" do
      block = :crypto.strong_rand_bytes(40_000)

      bin =
        IO.iodata_to_binary(
          H2FrameRouter.encode_headers_with_continuation(7, block, true, 16_384)
        )

      # Raw wire check: 3 frames (16_384 + 16_384 + 7_232), END_HEADERS only
      # on the last, END_STREAM only on the first.
      assert [
               {0x1, @flag_end_stream, 16_384},
               {0x9, 0x0, 16_384},
               {0x9, @flag_end_headers, 7_232}
             ] = raw_frame_meta(bin)

      # Round-trip: feeding the output back through the router yields ONE
      # logical :headers frame with the original block.
      assert [{:headers, 7, true, true, ^block}] = feed_all(bin)
    end

    test "round-trips an exact multiple of max_frame_size" do
      block = :binary.copy(<<0xAB>>, 32_768)

      bin =
        IO.iodata_to_binary(
          H2FrameRouter.encode_headers_with_continuation(9, block, false, 16_384)
        )

      assert [{:headers, 9, false, true, ^block}] = feed_all(bin)
    end
  end

  defp raw_frame_meta(<<>>), do: []

  defp raw_frame_meta(<<length::24, type::8, flags::8, _r::1, _sid::31, rest::binary>>) do
    <<_payload::binary-size(^length), tail::binary>> = rest
    [{type, flags, length} | raw_frame_meta(tail)]
  end

  describe "SETTINGS frames" do
    test "decodes a SETTINGS frame with multiple parameters into a keyword list" do
      payload =
        <<@settings_header_table_size::16, 4096::32>> <>
          <<@settings_enable_push::16, 0::32>> <>
          <<@settings_max_concurrent_streams::16, 100::32>> <>
          <<@settings_initial_window_size::16, 65_535::32>> <>
          <<@settings_max_frame_size::16, 16_384::32>> <>
          <<@settings_max_header_list_size::16, 8_192::32>>

      bin = frame(@settings, 0, 0, payload)

      assert [{:settings, false, params}] = feed_all(bin)
      assert Keyword.get(params, :header_table_size) == 4096
      assert Keyword.get(params, :enable_push) == 0
      assert Keyword.get(params, :max_concurrent_streams) == 100
      assert Keyword.get(params, :initial_window_size) == 65_535
      assert Keyword.get(params, :max_frame_size) == 16_384
      assert Keyword.get(params, :max_header_list_size) == 8_192
    end

    test "decodes a SETTINGS ACK frame with empty params" do
      bin = frame(@settings, @flag_ack, 0, <<>>)
      assert [{:settings, true, []}] = feed_all(bin)
    end
  end

  describe "WINDOW_UPDATE frames" do
    test "decodes connection-level WINDOW_UPDATE (stream_id 0)" do
      bin = frame(@window_update, 0, 0, <<0::1, 65_535::31>>)
      assert [{:window_update, 0, 65_535}] = feed_all(bin)
    end

    test "decodes stream-level WINDOW_UPDATE" do
      bin = frame(@window_update, 0, 7, <<0::1, 1024::31>>)
      assert [{:window_update, 7, 1024}] = feed_all(bin)
    end
  end

  describe "RST_STREAM frames" do
    test "decodes RST_STREAM with the error code" do
      bin = frame(@rst_stream, 0, 11, <<8::32>>)
      assert [{:rst_stream, 11, 8}] = feed_all(bin)
    end
  end

  describe "PUSH_PROMISE frames" do
    test "decodes PUSH_PROMISE preserving promised_stream_id and header block" do
      block = <<0x82>>
      payload = <<0::1, 4::31, block::binary>>
      bin = frame(@push_promise, @flag_end_headers, 1, payload)
      assert [{:push_promise, 1, 4, ^block}] = feed_all(bin)
    end
  end

  describe "PING frames" do
    test "decodes PING (non-ACK) preserving the 8-byte opaque payload" do
      payload = <<1, 2, 3, 4, 5, 6, 7, 8>>
      bin = frame(@ping, 0, 0, payload)
      assert [{:ping, false, ^payload}] = feed_all(bin)
    end

    test "decodes PING ACK" do
      payload = <<0, 0, 0, 0, 0, 0, 0, 0>>
      bin = frame(@ping, @flag_ack, 0, payload)
      assert [{:ping, true, ^payload}] = feed_all(bin)
    end
  end

  describe "GOAWAY frames" do
    test "decodes GOAWAY preserving last_stream_id, error_code, debug_data" do
      payload = <<0::1, 5::31, 0::32, "debug">>
      bin = frame(@goaway, 0, 0, payload)
      assert [{:goaway, 5, 0, "debug"}] = feed_all(bin)
    end
  end

  describe "ALTSVC and ORIGIN frames" do
    test "decodes ALTSVC with stream_id and full payload" do
      payload = "h3=\":443\""
      bin = frame(@altsvc, 0, 0, payload)
      assert [{:altsvc, 0, ^payload}] = feed_all(bin)
    end

    test "decodes ORIGIN with full payload" do
      payload = <<0, 21, "https://example.com:443"::binary>>
      bin = frame(@origin, 0, 0, payload)
      assert [{:origin, ^payload}] = feed_all(bin)
    end
  end

  describe "PRIORITY_UPDATE frames (RFC 9218)" do
    test "decodes PRIORITY_UPDATE preserving stream_id and priority field value" do
      priority_value = "u=1, i"
      payload = <<0::1, 7::31, priority_value::binary>>
      bin = frame(@priority_update, 0, 0, payload)
      assert [{:priority_update, 7, ^priority_value}] = feed_all(bin)
    end
  end

  describe "incremental feeding" do
    test "buffers fragments across multiple feed/2 calls and emits the complete frame" do
      bin = frame(@data, 0, 1, "hello world")
      <<chunk1::binary-size(5), chunk2::binary>> = bin

      state = H2FrameRouter.new()
      assert {:ok, [], state} = H2FrameRouter.feed(state, chunk1)
      assert {:ok, frames, _state} = H2FrameRouter.feed(state, chunk2)
      assert frames == [{:data, 1, false, "hello world", 11}]
    end

    test "emits multiple frames in order when fed in one chunk" do
      bin =
        frame(@settings, @flag_ack, 0, <<>>) <>
          frame(@data, 0, 1, "a") <>
          frame(@window_update, 0, 0, <<0::1, 100::31>>)

      assert [
               {:settings, true, []},
               {:data, 1, false, "a", 1},
               {:window_update, 0, 100}
             ] = feed_all(bin)
    end

    test "splits one chunk that spans multiple frames mid-frame correctly" do
      bin =
        frame(@settings, @flag_ack, 0, <<>>) <>
          frame(@data, 0, 1, "abc")

      <<first::binary-size(11), rest::binary>> = bin

      state = H2FrameRouter.new()
      {:ok, frames1, state} = H2FrameRouter.feed(state, first)
      {:ok, frames2, _state} = H2FrameRouter.feed(state, rest)

      assert frames1 ++ frames2 ==
               [{:settings, true, []}, {:data, 1, false, "abc", 3}]
    end
  end

  describe "error cases" do
    test "returns an error when a frame's declared length exceeds MAX_FRAME_SIZE" do
      huge = String.duplicate("x", 100_000)
      bin = frame(@data, 0, 1, huge)
      assert {:error, _reason} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "returns an error on padded DATA where pad length exceeds payload length" do
      payload = <<100::8, "hello"::binary>>
      bin = frame(@data, @flag_padded, 1, payload)
      assert {:error, _reason} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end
  end

  describe "malformed control frames are connection errors, not silent skips (W8.9)" do
    # Pre-fix these all fell through to the unknown-frame catch-all and were
    # silently discarded — a peer desyncing its flow-control/stream state got
    # no error and no trace. RFC 9113 §6.4/§6.5/§6.7/§6.8/§6.9 mandate
    # FRAME_SIZE_ERROR / PROTOCOL_ERROR connection errors.

    test "WINDOW_UPDATE with a non-4-byte payload → :frame_size_error" do
      bin = frame(@window_update, 0, 1, <<0, 0, 1>>)
      assert {:error, :frame_size_error} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "RST_STREAM with a non-4-byte payload → :frame_size_error" do
      bin = frame(@rst_stream, 0, 1, <<0, 0, 0, 8, 9>>)
      assert {:error, :frame_size_error} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "RST_STREAM on stream 0 → :protocol_error" do
      bin = frame(@rst_stream, 0, 0, <<0, 0, 0, 8>>)
      assert {:error, :protocol_error} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "PING with a non-8-byte payload → :frame_size_error" do
      bin = frame(@ping, 0, 0, "short")
      assert {:error, :frame_size_error} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "PING on a non-zero stream → :protocol_error" do
      bin = frame(@ping, 0, 3, :binary.copy(<<0>>, 8))
      assert {:error, :protocol_error} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "SETTINGS on a non-zero stream → :protocol_error" do
      bin = frame(@settings, 0, 1, <<>>)
      assert {:error, :protocol_error} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "GOAWAY on a non-zero stream → :protocol_error" do
      payload = <<0::1, 0::31, 0::32>>
      bin = frame(@goaway, 0, 5, payload)
      assert {:error, :protocol_error} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "GOAWAY with a payload shorter than 8 bytes → :frame_size_error" do
      bin = frame(@goaway, 0, 0, <<0, 1, 2>>)
      assert {:error, :frame_size_error} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "genuinely unknown frame types are still discarded per RFC (§4.1)" do
      bin = frame(0xBF, 0, 3, "whatever")
      assert {:ok, [], _state} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    # Stream-bound frame types on stream 0 (RFC 9113 §6.1/§6.2/§6.6/§6.10):
    # previously fell through to the unknown-type catch-all and were silently
    # skipped; a skipped stream-0 HEADERS additionally desyncs the HPACK
    # decoder from the peer's encoder dynamic table.

    test "DATA on stream 0 → :protocol_error" do
      bin = frame(@data, 0, 0, "payload")
      assert {:error, :protocol_error} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "HEADERS on stream 0 → :protocol_error" do
      bin = frame(@headers, @flag_end_headers, 0, <<0x82>>)
      assert {:error, :protocol_error} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "CONTINUATION on stream 0 → :protocol_error" do
      bin = frame(@continuation, @flag_end_headers, 0, <<0x84>>)
      assert {:error, :protocol_error} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "PUSH_PROMISE on stream 0 → :protocol_error" do
      payload = <<0::1, 2::31, 0x82>>
      bin = frame(@push_promise, @flag_end_headers, 0, payload)
      assert {:error, :protocol_error} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end
  end

  # ── F20 / F21 ───────────────────────────────────────────────────────────
  #
  # PRIORITY was `:skip`ped before a byte was read (RFC 9113 §5.3.2 deprecates
  # the SCHEME, not the frame's own rules), and because `parse_loop/2` consumes
  # a skip WITHOUT calling `integrate/2`, every skipped type — PRIORITY and any
  # unknown extension frame — also slipped past the CONTINUATION interleave
  # check that §6.10 requires. h2spec `http2/6.3/{1,2}`, `5.3.1/{1,2}`,
  # `4.3/2`, `5.5/2`, `6.2/1`.
  describe "PRIORITY frames (RFC 9113 §6.3, §5.3.1) — F20" do
    test "a well-formed PRIORITY frame decodes instead of being discarded" do
      # exclusive=0, stream dependency = 1, weight = 15
      bin = frame(@priority, 0, 3, <<0::1, 1::31, 15::8>>)

      assert [{:priority, 3, 1}] = feed_all(bin)
    end

    test "PRIORITY on stream 0 is a connection PROTOCOL_ERROR (§6.3)" do
      bin = frame(@priority, 0, 0, <<0::1, 1::31, 15::8>>)

      assert {:error, :protocol_error} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "PRIORITY with a length other than 5 is a STREAM FRAME_SIZE_ERROR (§6.3)" do
      # §6.3 is explicit that this one is a stream error, so the router emits a
      # frame the codec can answer with RST_STREAM rather than tearing the
      # whole connection down.
      bin = frame(@priority, 0, 1, <<0::1, 1::31>>)

      assert [{:priority_error, 1, :frame_size}] = feed_all(bin)
    end

    test "a PRIORITY frame that depends on its own stream is a STREAM PROTOCOL_ERROR (§5.3.1)" do
      # §5.3.1 prescribes a STREAM error, so — like the §6.3 length rule —
      # the router emits a frame the codec answers with RST_STREAM rather
      # than an `{:error, _}` that would tear the whole (multi-tenant, on
      # the upstream side) connection down.
      bin = frame(@priority, 0, 1, <<0::1, 1::31, 15::8>>)

      assert [{:priority_error, 1, :self_dependency}] = feed_all(bin)
    end

    test "a HEADERS frame whose priority field depends on its own stream is a STREAM PROTOCOL_ERROR (§5.3.1)" do
      # Same stream-error treatment; the header block rides along so the
      # consumer can keep its HPACK decoder in step before resetting the
      # stream.
      payload = <<0::1, 5::31, 15::8, "block">>
      bin = frame(@headers, @flag_end_headers ||| @flag_priority, 5, payload)

      assert [{:headers_priority_error, 5, "block"}] = feed_all(bin)
    end

    test "a HEADERS frame with a self-dependent priority field but no END_HEADERS is a connection PROTOCOL_ERROR" do
      # The refused stream would need CONTINUATION reassembly the router does
      # not do for error shapes — the connection error is the conservative
      # answer for this pathological combination.
      payload = <<0::1, 5::31, 15::8, "block">>
      bin = frame(@headers, @flag_priority, 5, payload)

      assert {:error, :protocol_error} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "a HEADERS frame with a priority field on another stream still decodes" do
      payload = <<0::1, 3::31, 15::8, "block">>
      bin = frame(@headers, @flag_end_headers ||| @flag_priority, 5, payload)

      assert [{:headers, 5, false, true, "block"}] = feed_all(bin)
    end
  end

  describe "skipped frame types still hit the CONTINUATION interleave check — F21" do
    test "PRIORITY interleaved in a header block is a PROTOCOL_ERROR (§6.10)" do
      bin =
        frame(@headers, 0, 1, "part1") <>
          frame(@priority, 0, 3, <<0::1, 1::31, 15::8>>) <>
          frame(@continuation, @flag_end_headers, 1, "part2")

      assert {:error, :continuation_interleaved} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "an unknown extension frame interleaved in a header block is a PROTOCOL_ERROR (§6.10)" do
      bin =
        frame(@headers, 0, 1, "part1") <>
          frame(0x2A, 0, 1, "extension") <>
          frame(@continuation, @flag_end_headers, 1, "part2")

      assert {:error, :continuation_interleaved} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "HEADERS without END_HEADERS followed by PRIORITY is a PROTOCOL_ERROR (h2spec 6.2/1)" do
      bin = frame(@headers, 0, 1, "part1") <> frame(@priority, 0, 1, <<0::1, 3::31, 15::8>>)

      assert {:error, :continuation_interleaved} = H2FrameRouter.feed(H2FrameRouter.new(), bin)
    end

    test "an unknown extension frame OUTSIDE a header block is still discarded (§4.1)" do
      bin = frame(0x2A, 0, 1, "extension") <> frame(@data, @flag_end_stream, 1, "hi")

      assert [{:data, 1, true, "hi", 2}] = feed_all(bin)
    end
  end

  describe "validate_settings/1 (RFC 9113 §6.5.2)" do
    test "accepts in-range values" do
      assert :ok =
               H2FrameRouter.validate_settings(%{
                 initial_window_size: 2_147_483_647,
                 max_frame_size: 16_384,
                 enable_push: 0
               })

      assert :ok = H2FrameRouter.validate_settings(%{})
    end

    test "rejects INITIAL_WINDOW_SIZE > 2^31-1 with FLOW_CONTROL_ERROR" do
      assert {:error, 0x3, _} =
               H2FrameRouter.validate_settings(%{initial_window_size: 2_147_483_648})
    end

    test "rejects MAX_FRAME_SIZE out of range with PROTOCOL_ERROR" do
      assert {:error, 0x1, _} = H2FrameRouter.validate_settings(%{max_frame_size: 0})
      assert {:error, 0x1, _} = H2FrameRouter.validate_settings(%{max_frame_size: 16_383})
      assert {:error, 0x1, _} = H2FrameRouter.validate_settings(%{max_frame_size: 16_777_216})
    end

    test "rejects ENABLE_PUSH outside 0/1 with PROTOCOL_ERROR" do
      assert {:error, 0x1, _} = H2FrameRouter.validate_settings(%{enable_push: 2})
    end
  end

  defp left ||| right, do: Bitwise.bor(left, right)
end

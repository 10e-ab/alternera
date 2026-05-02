defmodule ReactiveProxy.Proxy.Streaming.H2FrameRouterTest do
  @moduledoc """
  TDD Phase 3.2 (T009) — failing-first tests for the streaming H2 frame router.

  Adapted from `test/reactive_proxy/proxy/h2_frame_router_test.exs` (which
  targets the feature-022 module path) onto the new `Streaming.*` namespace.
  Both tests coexist on disk during the migration; this one fails-to-compile
  until T032 lands.

  Contract: `specs/023-streaming-proxy/contracts/h2-codec.md` (sub-module
  H2FrameRouter).
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.H2FrameRouter

  # RFC 7540 §6 frame type codes
  @data 0x0
  @headers 0x1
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
      assert [{:data, 7, false, "hello"}] = feed_all(bin)
    end

    test "decodes DATA with END_STREAM flag set" do
      bin = frame(@data, @flag_end_stream, 9, "bye")
      assert [{:data, 9, true, "bye"}] = feed_all(bin)
    end

    test "strips padding from DATA frames and emits the un-padded payload" do
      pad_len = 3
      payload = <<pad_len::8, "hello"::binary, 0, 0, 0>>
      bin = frame(@data, @flag_padded, 1, payload)
      assert [{:data, 1, false, "hello"}] = feed_all(bin)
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

    test "emits HEADERS followed by CONTINUATION when END_HEADERS not yet set" do
      block1 = <<0x82>>
      block2 = <<0x83>>
      headers_bin = frame(@headers, 0, 1, block1)
      cont_bin = frame(@continuation, @flag_end_headers, 1, block2)

      assert [
               {:headers, 1, false, false, ^block1},
               {:continuation, 1, true, ^block2}
             ] = feed_all(headers_bin <> cont_bin)
    end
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
      assert frames == [{:data, 1, false, "hello world"}]
    end

    test "emits multiple frames in order when fed in one chunk" do
      bin =
        frame(@settings, @flag_ack, 0, <<>>) <>
          frame(@data, 0, 1, "a") <>
          frame(@window_update, 0, 0, <<0::1, 100::31>>)

      assert [
               {:settings, true, []},
               {:data, 1, false, "a"},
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
               [{:settings, true, []}, {:data, 1, false, "abc"}]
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

  defp left ||| right, do: Bitwise.bor(left, right)
end

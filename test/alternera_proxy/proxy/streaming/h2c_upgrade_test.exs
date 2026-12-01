defmodule AlterneraProxy.Proxy.Streaming.H2cUpgradeTest do
  @moduledoc """
  Contract test for `AlterneraProxy.Proxy.Streaming.H2cUpgrade` (T056).

  Covers `detect_upgrade?/1`, `decode_http2_settings/1`, and
  `build_stream1_frames/2` purely. End-to-end socket flow (101 send,
  preface read, handoff) is exercised by the system tests T060/T061.
  """

  use ExUnit.Case, async: true
  import Bitwise

  alias AlterneraProxy.Proxy.Streaming.H2cUpgrade
  alias AlterneraProxy.Proxy.Streaming.H2HpackCodecPair
  alias AlterneraProxy.Proxy.Streaming.Http1Head

  # Split a raw H2 frame stream into {type, flags, payload} tuples.
  defp parse_frames(<<>>), do: []

  defp parse_frames(<<len::24, type::8, flags::8, _r::1, _sid::31, rest::binary>>) do
    <<payload::binary-size(^len), tail::binary>> = rest
    [{type, flags, payload} | parse_frames(tail)]
  end

  describe "detect_upgrade?/1" do
    test "returns true for compliant h2c upgrade headers" do
      headers = [
        {"host", "example.test"},
        {"connection", "Upgrade, HTTP2-Settings"},
        {"upgrade", "h2c"},
        {"http2-settings", "AAMAAABkAAQAoAAAAAIAAAAA"}
      ]

      assert H2cUpgrade.detect_upgrade?(headers)
    end

    # H1 names are case-insensitive: the parse lower-cases them once, and
    # the detection reads the parsed list it is given.
    test "returns true for a head spelled in any case, once parsed" do
      headers =
        Http1Head.parse_header_lines([
          "Connection: Upgrade, HTTP2-Settings",
          "UPGRADE: h2c",
          "Http2-Settings: AAMAAABk"
        ])

      assert H2cUpgrade.detect_upgrade?(headers)
    end

    test "returns false when Upgrade is not h2c (e.g., websocket)" do
      headers = [
        {"connection", "Upgrade"},
        {"upgrade", "websocket"},
        {"http2-settings", "AAMAAABk"}
      ]

      refute H2cUpgrade.detect_upgrade?(headers)
    end

    test "returns false when HTTP2-Settings is missing" do
      headers = [
        {"connection", "Upgrade"},
        {"upgrade", "h2c"}
      ]

      refute H2cUpgrade.detect_upgrade?(headers)
    end

    test "returns false when Connection does not include Upgrade" do
      headers = [
        {"connection", "keep-alive"},
        {"upgrade", "h2c"},
        {"http2-settings", "AAMAAABk"}
      ]

      refute H2cUpgrade.detect_upgrade?(headers)
    end

    test "returns false for a plain HTTP/1.1 request" do
      headers = [{"host", "example.test"}, {"accept", "*/*"}]
      refute H2cUpgrade.detect_upgrade?(headers)
    end
  end

  describe "decode_http2_settings/1" do
    test "decodes a single SETTINGS entry" do
      # SETTINGS_MAX_CONCURRENT_STREAMS (0x3) = 100 (0x64)
      payload = <<0x3::16, 100::32>>
      encoded = Base.url_encode64(payload, padding: false)

      assert {:ok, [{0x3, 100}]} = H2cUpgrade.decode_http2_settings(encoded)
    end

    test "decodes multiple SETTINGS entries" do
      # 0x3 = 100, 0x4 = 0xA000, 0x2 = 0 (disable push)
      payload = <<0x3::16, 100::32, 0x4::16, 0xA000::32, 0x2::16, 0::32>>
      encoded = Base.url_encode64(payload, padding: false)

      assert {:ok, [{0x3, 100}, {0x4, 0xA000}, {0x2, 0}]} =
               H2cUpgrade.decode_http2_settings(encoded)
    end

    test "empty payload yields an empty settings list" do
      assert {:ok, []} = H2cUpgrade.decode_http2_settings(Base.url_encode64(<<>>, padding: false))
    end

    test "malformed base64 returns :base64_decode_failed" do
      assert {:error, :base64_decode_failed} =
               H2cUpgrade.decode_http2_settings("not-valid-base64!!!")
    end

    test "partial entry (not a multiple of 6 bytes) returns :malformed_settings_payload" do
      bad = Base.url_encode64(<<1, 2, 3, 4>>, padding: false)
      assert {:error, :malformed_settings_payload} = H2cUpgrade.decode_http2_settings(bad)
    end
  end

  describe "build_stream1_frames/2" do
    test "builds HEADERS frame with END_STREAM when body is empty" do
      parsed = %{
        method: "GET",
        path: "/path?q=1",
        headers: [
          {"host", "127.0.0.1:8080"},
          {"upgrade", "h2c"},
          {"connection", "Upgrade, HTTP2-Settings"},
          {"http2-settings", "AAMAAABk"},
          {"accept", "text/html"}
        ]
      }

      {:ok, bytes} = H2cUpgrade.build_stream1_frames(parsed, <<>>)

      # Frame header: 3-byte length + 1-byte type + 1-byte flags + 4-byte stream id
      <<_len::24, type::8, flags::8, _r::1, sid::31, _payload::binary>> = bytes
      assert type == 0x1, "expected HEADERS frame"
      assert sid == 1, "stream 1"
      # END_STREAM (0x1) | END_HEADERS (0x4) = 0x5
      assert flags == 0x5
    end

    test "builds HEADERS + DATA when body bytes present, no END_STREAM on HEADERS" do
      parsed = %{
        method: "POST",
        path: "/upload",
        headers: [
          {"host", "127.0.0.1:8080"},
          {"upgrade", "h2c"},
          {"connection", "Upgrade, HTTP2-Settings"},
          {"http2-settings", "AAMAAABk"},
          {"content-type", "text/plain"},
          {"content-length", "5"}
        ]
      }

      body = "hello"

      {:ok, bytes} = H2cUpgrade.build_stream1_frames(parsed, body)

      # Parse first frame (HEADERS)
      <<headers_len::24, type::8, flags::8, _r::1, sid::31, rest::binary>> = bytes
      assert type == 0x1
      assert sid == 1
      # END_HEADERS only (no END_STREAM since body follows)
      assert flags == 0x4

      <<_header_block::binary-size(^headers_len), data_frame::binary>> = rest

      <<data_len::24, dtype::8, dflags::8, _r2::1, dsid::31, payload::binary>> = data_frame
      assert dtype == 0x0, "expected DATA frame"
      assert dsid == 1
      # END_STREAM on DATA
      assert dflags == 0x1
      assert data_len == byte_size(body)
      assert payload == body
    end

    test "splits an oversized stream-1 HEADERS block into HEADERS + CONTINUATION" do
      # A ~20 KiB unique cookie value produces a header block above the 16 KiB
      # SETTINGS_MAX_FRAME_SIZE floor, which would be a FRAME_SIZE_ERROR if
      # emitted as one HEADERS frame.
      big = String.duplicate("x", 20_000)

      parsed = %{
        method: "GET",
        path: "/big",
        headers: [{"host", "example.test"}, {"cookie", big}]
      }

      {:ok, bytes} = H2cUpgrade.build_stream1_frames(parsed, <<>>)
      frames = parse_frames(bytes)

      assert length(frames) > 1, "oversized block should split across frames"

      [{first_type, first_flags, _} | conts] = frames
      assert first_type == 0x1, "first frame must be HEADERS"
      assert (first_flags &&& 0x4) == 0, "first HEADERS frame must NOT set END_HEADERS"
      assert (first_flags &&& 0x1) == 0x1, "bodyless request → END_STREAM on the HEADERS frame"

      assert Enum.all?(conts, fn {t, _, _} -> t == 0x9 end),
             "trailing frames must be CONTINUATION"

      {_last_type, last_flags, _} = List.last(frames)
      assert (last_flags &&& 0x4) == 0x4, "only the last frame sets END_HEADERS"

      assert Enum.all?(frames, fn {_, _, p} -> byte_size(p) <= 16_384 end),
             "no frame may exceed SETTINGS_MAX_FRAME_SIZE"

      # Reassembled block decodes and preserves the large cookie verbatim.
      block = frames |> Enum.map(fn {_, _, p} -> p end) |> IO.iodata_to_binary()
      {:ok, decoded, _} = H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), block)
      assert {"cookie", big} in decoded
      assert {":path", "/big"} in decoded
    end

    test "drops upgrade-specific headers from translated stream 1" do
      parsed = %{
        method: "GET",
        path: "/",
        headers: [
          {"host", "example.test"},
          {"upgrade", "h2c"},
          {"connection", "Upgrade, HTTP2-Settings"},
          {"http2-settings", "AAMAAABk"},
          {"x-custom", "preserved"}
        ]
      }

      {:ok, bytes} = H2cUpgrade.build_stream1_frames(parsed, <<>>)

      # Decode the HEADERS payload to verify upgrade headers are absent.
      <<header_len::24, _type::8, _flags::8, _r::1, _sid::31, rest::binary>> = bytes
      <<header_block::binary-size(^header_len), _::binary>> = rest

      hpack = H2HpackCodecPair.new(4096, 4096)

      {:ok, decoded, _} =
        H2HpackCodecPair.decode(hpack, header_block)

      header_names = Enum.map(decoded, fn {k, _} -> k end)

      refute "upgrade" in header_names
      refute "http2-settings" in header_names
      refute "connection" in header_names

      assert {":method", "GET"} in decoded
      assert {":path", "/"} in decoded
      assert {":authority", "example.test"} in decoded
      assert {"x-custom", "preserved"} in decoded
    end

    test ":scheme reflects the upstream scheme (https for a TLS h2 upstream)" do
      parsed = %{
        method: "GET",
        path: "/",
        headers: [{"host", "example.test"}, {"upgrade", "h2c"}]
      }

      decode = fn bytes ->
        <<header_len::24, _type::8, _flags::8, _r::1, _sid::31, rest::binary>> = bytes
        <<header_block::binary-size(^header_len), _::binary>> = rest
        hpack = H2HpackCodecPair.new(4096, 4096)

        {:ok, decoded, _} =
          H2HpackCodecPair.decode(hpack, header_block)

        decoded
      end

      # Default (omitted) stays :http for backward compatibility.
      {:ok, http_bytes} = H2cUpgrade.build_stream1_frames(parsed, <<>>)
      assert {":scheme", "http"} in decode.(http_bytes)

      # TLS upstream → :scheme must be https, else strict H2 servers reject the
      # stream with PROTOCOL_ERROR right after the h2c handshake.
      {:ok, https_bytes} = H2cUpgrade.build_stream1_frames(parsed, <<>>, :https)
      assert {":scheme", "https"} in decode.(https_bytes)
    end
  end
end

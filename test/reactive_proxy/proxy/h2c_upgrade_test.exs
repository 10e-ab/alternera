defmodule ReactiveProxy.Proxy.H2cUpgradeTest do
  @moduledoc """
  Tests for HTTP/2 cleartext (h2c) upgrade handling.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Http2Handler
  alias ReactiveProxy.Proxy.ProtocolDetector

  describe "build_settings_frame/0" do
    test "returns a valid HTTP/2 SETTINGS frame" do
      frame = Http2Handler.build_settings_frame()

      # SETTINGS frame structure: length (3 bytes) + type (1 byte) + flags (1 byte) + stream_id (4 bytes) + payload
      assert is_binary(frame)
      assert byte_size(frame) >= 9

      # Parse the frame header
      <<length::24, type::8, flags::8, _reserved::1, stream_id::31, payload::binary>> = frame

      # Type 0x04 is SETTINGS
      assert type == 0x04
      # Flags should be 0x00 (not ACK)
      assert flags == 0x00
      # Stream ID must be 0 for SETTINGS
      assert stream_id == 0
      # Payload length should match
      assert byte_size(payload) == length
      # Each setting is 6 bytes (2 byte identifier + 4 byte value)
      assert rem(length, 6) == 0
    end

    test "includes expected settings" do
      frame = Http2Handler.build_settings_frame()
      <<_length::24, _type::8, _flags::8, _stream_id::32, payload::binary>> = frame

      # Parse settings
      settings = parse_settings(payload, %{})

      # SETTINGS_ENABLE_PUSH (0x02) should be 0 (disabled for proxies)
      assert Map.get(settings, 0x02) == 0
      # SETTINGS_MAX_CONCURRENT_STREAMS (0x03) should be set
      assert Map.has_key?(settings, 0x03)
      # SETTINGS_INITIAL_WINDOW_SIZE (0x04) should be set
      assert Map.has_key?(settings, 0x04)
      # SETTINGS_MAX_FRAME_SIZE (0x05) should be set
      assert Map.has_key?(settings, 0x05)
    end
  end

  describe "ProtocolDetector.has_h2c_upgrade?/1" do
    test "detects h2c upgrade headers" do
      headers = %{
        "upgrade" => "h2c",
        "connection" => "Upgrade, HTTP2-Settings",
        "http2-settings" => "AAMAAABkAAQAAP__"
      }

      assert ProtocolDetector.has_h2c_upgrade?(headers)
    end

    test "returns false without upgrade header" do
      headers = %{
        "connection" => "keep-alive"
      }

      refute ProtocolDetector.has_h2c_upgrade?(headers)
    end

    test "returns false with different upgrade value" do
      headers = %{
        "upgrade" => "websocket",
        "connection" => "Upgrade"
      }

      refute ProtocolDetector.has_h2c_upgrade?(headers)
    end

    test "works with header list format" do
      headers = [
        {"Upgrade", "h2c"},
        {"Connection", "Upgrade, HTTP2-Settings"},
        {"HTTP2-Settings", "AAMAAABkAAQAAP__"}
      ]

      assert ProtocolDetector.has_h2c_upgrade?(headers)
    end
  end

  describe "ProtocolDetector.get_http2_settings/1" do
    test "extracts HTTP2-Settings header" do
      headers = %{
        "http2-settings" => "AAMAAABkAAQAAP__"
      }

      assert ProtocolDetector.get_http2_settings(headers) == "AAMAAABkAAQAAP__"
    end

    test "returns nil when header is missing" do
      headers = %{"host" => "example.com"}

      assert ProtocolDetector.get_http2_settings(headers) == nil
    end
  end

  # Helper to parse SETTINGS payload
  defp parse_settings(<<>>, acc), do: acc

  defp parse_settings(<<id::16, value::32, rest::binary>>, acc) do
    parse_settings(rest, Map.put(acc, id, value))
  end
end

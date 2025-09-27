#!/usr/bin/env elixir

# Simple HTTP/2 client test script
# Tests the HTTP/2 protocol detection in the proxy

defmodule Http2ClientTest do
  @http2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  def test_http2_detection(host \\ "localhost", port \\ 8888) do
    IO.puts("Testing HTTP/2 detection on #{host}:#{port}...")

    case :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false]) do
      {:ok, socket} ->
        IO.puts("Connected. Sending HTTP/2 preface...")

        # Send HTTP/2 connection preface
        :ok = :gen_tcp.send(socket, @http2_preface)

        # Read response (should be SETTINGS frame)
        case :gen_tcp.recv(socket, 0, 5000) do
          {:ok, data} ->
            IO.puts("Received response (#{byte_size(data)} bytes)")

            # Parse first frame header
            case data do
              <<length::24, type::8, flags::8, stream_id::32, _rest::binary>> ->
                IO.puts("Frame received:")
                IO.puts("  Length: #{length}")
                IO.puts("  Type: #{frame_type_name(type)}")
                IO.puts("  Flags: 0x#{Integer.to_string(flags, 16)}")
                IO.puts("  Stream ID: #{stream_id}")

                if type == 0x04 do
                  IO.puts("\n✅ SUCCESS: Received SETTINGS frame - HTTP/2 is working!")
                else
                  IO.puts("\n⚠️  Unexpected frame type")
                end
              _ ->
                IO.puts("Response doesn't look like HTTP/2 frame")
                IO.inspect(data, limit: 50)
            end

          {:error, reason} ->
            IO.puts("Failed to read response: #{inspect(reason)}")
        end

        :gen_tcp.close(socket)

      {:error, reason} ->
        IO.puts("Failed to connect: #{inspect(reason)}")
    end
  end

  defp frame_type_name(0x00), do: "DATA"
  defp frame_type_name(0x01), do: "HEADERS"
  defp frame_type_name(0x02), do: "PRIORITY"
  defp frame_type_name(0x03), do: "RST_STREAM"
  defp frame_type_name(0x04), do: "SETTINGS"
  defp frame_type_name(0x05), do: "PUSH_PROMISE"
  defp frame_type_name(0x06), do: "PING"
  defp frame_type_name(0x07), do: "GOAWAY"
  defp frame_type_name(0x08), do: "WINDOW_UPDATE"
  defp frame_type_name(0x09), do: "CONTINUATION"
  defp frame_type_name(type), do: "UNKNOWN(0x#{Integer.to_string(type, 16)})"
end

# Run the test
Http2ClientTest.test_http2_detection()
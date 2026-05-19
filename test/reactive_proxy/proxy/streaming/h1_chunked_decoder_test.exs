defmodule ReactiveProxy.Proxy.Streaming.H1ChunkedDecoderTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.H1ChunkedDecoder

  # Helper: feed an entire byte sequence through the decoder one byte at a
  # time, accumulating every `consumed` chunk returned. Exercises the state
  # machine under socket-sized fragmentation — was where the size_line
  # `\r\n` scan-against-bytes-only bug used to silently drop chunk data.
  defp feed_byte_by_byte(decoder, bytes) do
    Enum.reduce_while(:binary.bin_to_list(bytes), {decoder, <<>>}, fn b, {dec, acc} ->
      case H1ChunkedDecoder.feed(dec, <<b>>) do
        {:more, c, dec2} -> {:cont, {dec2, acc <> c}}
        {:done, c, leftover, _trailers} -> {:halt, {:done, acc <> c, leftover}}
        {:error, e} -> {:halt, {:error, e}}
      end
    end)
  end

  defp build_chunked(parts) when is_list(parts) do
    parts
    |> Enum.map(fn p ->
      [Integer.to_string(byte_size(p), 16), "\r\n", p, "\r\n"]
    end)
    |> IO.iodata_to_binary()
    |> Kernel.<>("0\r\n\r\n")
  end

  describe "legacy mode (framing-verbatim, used by H1→H1 forwarding)" do
    test "single-feed: consumed mirrors the entire chunked wire format" do
      wire = build_chunked(["Hello", " world"])
      d = H1ChunkedDecoder.new()
      assert {:done, consumed, leftover, _trailers} = H1ChunkedDecoder.feed(d, wire)
      assert consumed == wire
      assert leftover == <<>>
    end

    test "byte-by-byte feed: cumulative consumed matches the wire" do
      wire = build_chunked(["abc", "defghij"])
      assert {:done, acc, leftover} = feed_byte_by_byte(H1ChunkedDecoder.new(), wire)
      assert acc == wire
      assert leftover == <<>>
    end

    test "preserves bytes past the terminator as leftover" do
      wire = build_chunked(["payload"])
      trailing = "GET /next HTTP/1.1\r\n"

      assert {:done, consumed, leftover, _trailers} =
               H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), wire <> trailing)

      assert consumed == wire
      assert leftover == trailing
    end
  end

  describe "unwrap mode (used by H2→H1 bridge — strips chunked framing)" do
    test "single-feed: consumed contains only chunk data, framing dropped" do
      body = "Hello, world! This is the body of a chunked response."
      {a, rest1} = String.split_at(body, 10)
      {b, c} = String.split_at(rest1, 20)
      wire = build_chunked([a, b, c])

      d = H1ChunkedDecoder.new(unwrap: true)
      assert {:done, consumed, leftover, _trailers} = H1ChunkedDecoder.feed(d, wire)
      assert consumed == body
      assert leftover == <<>>
    end

    test "parses trailer header lines into {:done, _, _, trailers}" do
      body = "abc"

      wire =
        IO.iodata_to_binary([
          Integer.to_string(byte_size(body), 16),
          "\r\n",
          body,
          "\r\n",
          "0\r\n",
          "X-Secret-Token: super-secret-value\r\n",
          "X-Checksum: abc123\r\n",
          "\r\n"
        ])

      assert {:done, _consumed, <<>>, trailers} =
               H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), wire)

      assert trailers == [
               {"x-secret-token", "super-secret-value"},
               {"x-checksum", "abc123"}
             ]
    end

    # Regression for the size_line streaming bug (May 2026): the decoder
    # matched `\r\n` only against the CURRENT input bytes, never against
    # `size_buf <> bytes`. When upstream delivered bytes one at a time
    # (slow socket, or just a single-byte test feed), `\r` and `\n`
    # arrived in separate calls; neither single-byte input contained the
    # pattern; the state machine stalled in `:size_line` forever,
    # accumulating every subsequent byte into `size_buf`. Legacy mode
    # hid it because all bytes were forwarded verbatim regardless;
    # unwrap mode surfaced it as silently dropped chunk data → broken
    # gzip downstream → main.59e6ed07e10931c8.js corrupted at the H2
    # client.
    test "byte-by-byte feed: state machine makes progress through size_line" do
      body = "Hello, world! This is the body of a chunked response."
      {a, rest1} = String.split_at(body, 10)
      {b, c} = String.split_at(rest1, 20)
      wire = build_chunked([a, b, c])

      assert {:done, acc, leftover} =
               feed_byte_by_byte(H1ChunkedDecoder.new(unwrap: true), wire)

      assert acc == body,
             "byte-by-byte unwrap must yield the original body; got #{inspect(acc)}"

      assert leftover == <<>>
    end

    test "chunk-size boundary split across feed calls" do
      # The CRLF after "A" is split across two feed calls — used to
      # stall the state machine in the byte-by-byte regression above.
      parts = [
        "A\r\nHello, wor",
        "\r",
        "\n",
        "14\r\nld! This is the body\r\n",
        "17\r\n of a chu",
        "nked response.\r\n0\r\n\r\n"
      ]

      body = "Hello, world! This is the body of a chunked response."
      d = H1ChunkedDecoder.new(unwrap: true)

      result =
        Enum.reduce_while(parts, {d, <<>>}, fn part, {dec, acc} ->
          case H1ChunkedDecoder.feed(dec, part) do
            {:more, c, dec2} -> {:cont, {dec2, acc <> c}}
            {:done, c, leftover, _trailers} -> {:halt, {:done, acc <> c, leftover}}
            {:error, e} -> {:halt, {:error, e}}
          end
        end)

      assert {:done, ^body, <<>>} = result
    end

    test "leftover bytes past terminator surface even in unwrap mode" do
      wire = build_chunked(["payload"])
      trailing = "GET /next HTTP/1.1\r\n"

      assert {:done, consumed, leftover, _trailers} =
               H1ChunkedDecoder.feed(H1ChunkedDecoder.new(unwrap: true), wire <> trailing)

      assert consumed == "payload"
      assert leftover == trailing
    end

    test "handles binary bodies with embedded \\r\\n bytes" do
      # The decoder must use chunk-size-declared lengths, not pattern
      # matching, to determine chunk-data boundaries. A chunk body that
      # incidentally contains \r\n must not confuse the state machine.
      body = <<"abc", 0xFF, "\r\n", 0x00, "def", "\r\n", "ghi">>
      wire = build_chunked([body])

      assert {:done, consumed, <<>>, _trailers} =
               H1ChunkedDecoder.feed(H1ChunkedDecoder.new(unwrap: true), wire)

      assert consumed == body
    end

    test "gzip-shaped body round-trips through the decoder" do
      body = :zlib.gzip("Quick brown fox jumps over the lazy dog. " |> String.duplicate(40))
      wire = build_chunked([body])

      assert {:done, consumed, <<>>, _trailers} =
               H1ChunkedDecoder.feed(H1ChunkedDecoder.new(unwrap: true), wire)

      assert consumed == body

      assert :zlib.gunzip(consumed) ==
               String.duplicate("Quick brown fox jumps over the lazy dog. ", 40)
    end
  end
end

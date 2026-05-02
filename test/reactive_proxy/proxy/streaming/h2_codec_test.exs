defmodule ReactiveProxy.Proxy.Streaming.H2CodecTest do
  @moduledoc """
  TDD Phase 3.2 (T008) — failing-first tests for the streaming HTTP/2 codec.

  Contract: `specs/023-streaming-proxy/contracts/h2-codec.md`
  Module under test: `ReactiveProxy.Proxy.Streaming.H2Codec`
  Re-anchors: `lib/reactive_proxy/proxy/byte_faithful_h2_forward.ex` from feature 022.

  These tests model an inbound/outbound feed API:

      state                       = H2Codec.new(opts)
      {:ok, frames_out, state}    = H2Codec.feed_inbound(state, bytes)
      {:ok, frames_in, state}     = H2Codec.feed_outbound(state, bytes)

  where `frames_out` are bytes/frames the codec wants to emit toward the
  upstream side after consuming inbound bytes, and `frames_in` are bytes/
  frames it wants to emit toward the inbound peer (e.g. RST_STREAM,
  GOAWAY) after consuming outbound bytes.

  The exact tuple shapes are an inferred surface. Implementations are
  free to use a different decomposition as long as the asserted
  behaviours hold.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.H2Codec

  import Bitwise

  # RFC 7540 §6 frame type codes
  @data 0x0
  @headers 0x1
  @rst_stream 0x3
  @settings 0x4
  @push_promise 0x5
  @goaway 0x7
  @altsvc 0xA
  @origin 0xC

  # Flags
  @flag_end_stream 0x1
  @flag_end_headers 0x4

  # RFC 7540 §7 error codes
  @refused_stream 0x7
  @cancel 0x8

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  # Build a raw H2 frame.
  defp frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  defp default_opts(extra \\ []) do
    Keyword.merge(
      [
        tenant_id: Ecto.UUID.generate(),
        entry_point: :alpn_h2,
        outbound_max_frame_size: 16_384
      ],
      extra
    )
  end

  # Encode a header list with HPAX so we can build wire-format HEADERS for tests.
  defp hpack_encode(headers) do
    {block, _table} = HPAX.encode(headers, HPAX.new(4096))
    IO.iodata_to_binary(block)
  end

  defp hpack_decode(block) do
    {:ok, headers, _table} = HPAX.decode(block, HPAX.new(4096))
    headers
  end

  # Drain emitted frames from the codec; the implementation may surface
  # them either as raw bytes (which we re-parse) or as decoded tuples.
  # We accept either and unify into a list of decoded {type, flags,
  # stream_id, payload} tuples.
  defp emitted_frames(out) when is_binary(out), do: parse_frames(out)
  defp emitted_frames(out) when is_list(out), do: List.flatten(Enum.map(out, &emitted_frames/1))

  defp emitted_frames({:frame, type, flags, stream_id, payload}),
    do: [{type, flags, stream_id, payload}]

  defp emitted_frames({:bytes, bin}), do: parse_frames(bin)

  defp parse_frames(<<>>), do: []

  defp parse_frames(<<length::24, type::8, flags::8, _r::1, stream_id::31, rest::binary>>) do
    <<payload::binary-size(length), tail::binary>> = rest
    [{type, flags, stream_id, payload} | parse_frames(tail)]
  end

  describe "HPACK round-trip preserves header list order" do
    test "decoded view of re-encoded HEADERS is byte-identical and order-preserving" do
      headers = [
        {":method", "POST"},
        {":scheme", "https"},
        {":path", "/api/v1/widgets"},
        {":authority", "example.com"},
        {"content-type", "application/json"},
        {"x-trace-id", "abc-123-xyz"},
        {"accept", "application/json"},
        {"user-agent", "test/1.0"}
      ]

      block = hpack_encode(headers)

      state = H2Codec.new(default_opts())

      # Send preface + empty SETTINGS to get the codec past handshake.
      {:ok, _out, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _out, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      {:ok, out, _state} =
        H2Codec.feed_inbound(
          state,
          frame(@headers, @flag_end_headers ||| @flag_end_stream, 1, block)
        )

      # Find the HEADERS frame the codec emitted toward upstream and decode it.
      headers_frame =
        emitted_frames(out)
        |> Enum.find(fn {type, _f, _s, _p} -> type == @headers end)

      assert headers_frame, "codec must emit a HEADERS frame toward upstream"
      {_type, _flags, _stream_id, emitted_block} = headers_frame
      assert hpack_decode(emitted_block) == headers
    end
  end

  describe "DATA byte equality" do
    test "DATA payload forwarded verbatim" do
      payload = :crypto.strong_rand_bytes(8_192)

      state = H2Codec.new(default_opts())
      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      {:ok, _, state} =
        H2Codec.feed_inbound(
          state,
          frame(
            @headers,
            @flag_end_headers,
            1,
            hpack_encode([
              {":method", "POST"},
              {":path", "/"},
              {":scheme", "https"},
              {":authority", "x"}
            ])
          )
        )

      {:ok, out, _state} = H2Codec.feed_inbound(state, frame(@data, @flag_end_stream, 1, payload))

      data_concat =
        emitted_frames(out)
        |> Enum.filter(fn {type, _f, _s, _p} -> type == @data end)
        |> Enum.map(fn {_t, _f, _s, p} -> p end)
        |> Enum.join()

      assert data_concat == payload
    end
  end

  describe "MAX_FRAME_SIZE re-fragmentation" do
    test "outbound max_frame_size 16384 splits 50_000-byte DATA into >= 4 frames" do
      payload = :crypto.strong_rand_bytes(50_000)

      state = H2Codec.new(default_opts(outbound_max_frame_size: 16_384))
      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      {:ok, _, state} =
        H2Codec.feed_inbound(
          state,
          frame(
            @headers,
            @flag_end_headers,
            1,
            hpack_encode([
              {":method", "POST"},
              {":path", "/"},
              {":scheme", "https"},
              {":authority", "x"}
            ])
          )
        )

      {:ok, out, _state} = H2Codec.feed_inbound(state, frame(@data, @flag_end_stream, 1, payload))

      data_frames =
        emitted_frames(out)
        |> Enum.filter(fn {type, _f, _s, _p} -> type == @data end)

      assert length(data_frames) >= 4,
             "expected ≥4 DATA frames (50_000 / 16_384), got #{length(data_frames)}"

      assert data_frames |> Enum.map(fn {_, _, _, p} -> p end) |> Enum.join() == payload
    end
  end

  describe "PUSH_PROMISE refused" do
    test "RST_STREAM with REFUSED_STREAM emitted on the promised stream id; promise NOT forwarded to client" do
      state = H2Codec.new(default_opts())
      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      # Open a request stream so a server-pushed PUSH_PROMISE has a parent.
      {:ok, _, state} =
        H2Codec.feed_inbound(
          state,
          frame(
            @headers,
            @flag_end_headers ||| @flag_end_stream,
            1,
            hpack_encode([
              {":method", "GET"},
              {":path", "/"},
              {":scheme", "https"},
              {":authority", "x"}
            ])
          )
        )

      # Upstream sends PUSH_PROMISE on stream 1 promising stream 2.
      block =
        hpack_encode([
          {":method", "GET"},
          {":path", "/pushed"},
          {":scheme", "https"},
          {":authority", "x"}
        ])

      promise_payload = <<0::1, 2::31, block::binary>>

      {:ok, out_to_inbound, _state} =
        H2Codec.feed_outbound(state, frame(@push_promise, @flag_end_headers, 1, promise_payload))

      frames_to_client = emitted_frames(out_to_inbound)

      refute Enum.any?(frames_to_client, fn {t, _f, _s, _p} -> t == @push_promise end),
             "PUSH_PROMISE MUST NOT be forwarded to the client"

      # Either toward upstream or via a dedicated outbound queue, RST_STREAM
      # with REFUSED_STREAM on stream 2 must be emitted. We accept it anywhere
      # in the codec's output for this feed call.
      all_emitted = emitted_frames(out_to_inbound)

      assert Enum.any?(all_emitted, fn
               {@rst_stream, _flags, 2, <<@refused_stream::32>>} -> true
               _ -> false
             end),
             "expected RST_STREAM(REFUSED_STREAM=0x7) on promised stream 2, got: #{inspect(all_emitted)}"
    end
  end

  describe "ALTSVC and ORIGIN dropped" do
    test "ALTSVC frame from upstream is dropped (not forwarded to client)" do
      state = H2Codec.new(default_opts())
      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      altsvc_payload = "h3=\":443\""
      {:ok, out, _state} = H2Codec.feed_outbound(state, frame(@altsvc, 0, 0, altsvc_payload))

      refute Enum.any?(emitted_frames(out), fn {t, _, _, _} -> t == @altsvc end),
             "ALTSVC MUST be dropped"
    end

    test "ORIGIN frame from upstream is dropped" do
      state = H2Codec.new(default_opts())
      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      origin_payload = <<0, 21, "https://example.com:443"::binary>>
      {:ok, out, _state} = H2Codec.feed_outbound(state, frame(@origin, 0, 0, origin_payload))

      refute Enum.any?(emitted_frames(out), fn {t, _, _, _} -> t == @origin end),
             "ORIGIN MUST be dropped"
    end
  end

  describe "RST_STREAM propagation" do
    test "RST received from one side is propagated to the remapped stream on the other" do
      state = H2Codec.new(default_opts())
      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      block =
        hpack_encode([
          {":method", "GET"},
          {":path", "/"},
          {":scheme", "https"},
          {":authority", "x"}
        ])

      {:ok, _, state} =
        H2Codec.feed_inbound(
          state,
          frame(@headers, @flag_end_headers ||| @flag_end_stream, 1, block)
        )

      # Inbound peer aborts.
      {:ok, out_to_upstream, _state} =
        H2Codec.feed_inbound(state, frame(@rst_stream, 0, 1, <<@cancel::32>>))

      assert Enum.any?(emitted_frames(out_to_upstream), fn
               {@rst_stream, _f, _s, <<_::32>>} -> true
               _ -> false
             end),
             "expected RST_STREAM propagated to upstream, got: #{inspect(emitted_frames(out_to_upstream))}"
    end
  end

  describe "GOAWAY semantics" do
    test "after GOAWAY received, codec stops accepting new streams on that side" do
      state = H2Codec.new(default_opts())
      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      goaway = frame(@goaway, 0, 0, <<0::1, 0::31, 0::32>>)
      {:ok, _, state} = H2Codec.feed_outbound(state, goaway)

      block =
        hpack_encode([
          {":method", "GET"},
          {":path", "/"},
          {":scheme", "https"},
          {":authority", "x"}
        ])

      {:ok, out, _state} =
        H2Codec.feed_inbound(
          state,
          frame(@headers, @flag_end_headers ||| @flag_end_stream, 1, block)
        )

      # The codec MUST NOT open a new upstream stream after upstream's GOAWAY.
      refute Enum.any?(emitted_frames(out), fn
               {@headers, _, _, _} -> true
               _ -> false
             end),
             "no new HEADERS toward upstream after GOAWAY received from upstream"
    end
  end

  describe "trailers preserved" do
    test "HEADERS after DATA with END_STREAM is preserved as trailers" do
      state = H2Codec.new(default_opts())
      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      headers_block =
        hpack_encode([
          {":method", "POST"},
          {":path", "/"},
          {":scheme", "https"},
          {":authority", "x"},
          {"content-type", "text/plain"}
        ])

      trailers = [{"x-checksum", "abc123"}]
      trailer_block = hpack_encode(trailers)

      {:ok, _, state} =
        H2Codec.feed_inbound(state, frame(@headers, @flag_end_headers, 1, headers_block))

      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@data, 0, 1, "hello"))

      {:ok, out, _state} =
        H2Codec.feed_inbound(
          state,
          frame(@headers, @flag_end_headers ||| @flag_end_stream, 1, trailer_block)
        )

      trailer_frames =
        emitted_frames(out)
        |> Enum.filter(fn {t, flags, _s, _p} ->
          t == @headers and (flags &&& @flag_end_stream) != 0
        end)

      assert trailer_frames != [], "expected trailer HEADERS frame to be emitted toward upstream"
      [{_, _, _, emitted_block} | _] = trailer_frames
      assert hpack_decode(emitted_block) == trailers
    end
  end

  describe "h2c prior-knowledge entry" do
    test "24-byte preface alone is detected and connection establishes" do
      state = H2Codec.new(default_opts(entry_point: :h2c_prior_knowledge))

      # Just the preface, plus the initial empty SETTINGS the client must send.
      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      # After preface+settings the codec is ready — feeding more bytes does
      # not error.
      assert match?({:ok, _, _}, H2Codec.feed_inbound(state, <<>>))
    end
  end
end

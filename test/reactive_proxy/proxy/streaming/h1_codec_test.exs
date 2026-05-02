defmodule ReactiveProxy.Proxy.Streaming.H1CodecTest do
  @moduledoc """
  TDD Phase 3.2 (T007) — failing-first tests for the streaming HTTP/1.1 codec.

  Contract: `specs/023-streaming-proxy/contracts/h1-codec.md`
  Module under test: `ReactiveProxy.Proxy.Streaming.H1Codec`
  Re-anchors: `lib/reactive_proxy/proxy/http1_request_parser.ex` +
              `lib/reactive_proxy/proxy/http1_body_tee.ex` from feature 021.

  Per the contract the codec parses the request line + headers as a side
  effect of forwarding bytes verbatim:

  - Decoded `headers` (Mint-style normalized form) AND `raw_headers` (verbatim
    wire bytes including original case) are both surfaced.
  - Body framing (Content-Length / chunked / no-body) is determined from
    the parsed headers; bytes are forwarded as they arrive (no buffering).
  - Trailers are forwarded verbatim.
  - Keep-alive returns the connection to the inbound listener iff neither
    side requested `Connection: close`.

  These tests model a synchronous-feed API:

      state                       = H1Codec.new(opts)
      {:request, parsed, state}   = H1Codec.feed(state, header_bytes)
      {:body_chunk, chunk, state} = H1Codec.feed(state, body_bytes)
      {:trailers, trailers, state}= H1Codec.feed(state, trailer_bytes)
      {:done, summary, state}     = H1Codec.feed(state, "")

  The exact event tuples are an inferred surface — the implementation is
  free to refine, but the behaviours below MUST hold either way.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.H1Codec

  defp drain(events_acc, _state, []), do: Enum.reverse(events_acc)

  defp drain(events_acc, state, [chunk | rest]) do
    {events, state} = feed_collect(state, chunk)
    drain(events ++ events_acc, state, rest)
  end

  # Wrapper that normalizes either-or APIs the implementer might pick:
  # either `feed/2` returning a list of events, or returning a single
  # tagged tuple. Both shapes are reduced to `{events_list, state}`.
  defp feed_collect(state, bytes) do
    case H1Codec.feed(state, bytes) do
      {:events, events, new_state} -> {events, new_state}
      {:more, new_state} -> {[], new_state}
      {:done, new_state} -> {[{:done}], new_state}
      {tag, payload, new_state} -> {[{tag, payload}], new_state}
      {tag, _meta, payload, new_state} -> {[{tag, payload}], new_state}
    end
  end

  describe "request parsing" do
    test "parses request line and decoded headers" do
      raw =
        "GET /widgets?x=1 HTTP/1.1\r\n" <>
          "Host: example.com\r\n" <>
          "User-Agent: rp-test/1.0\r\n" <>
          "Accept: text/html\r\n" <>
          "\r\n"

      state = H1Codec.new([])
      events = drain([], state, [raw])

      assert Enum.any?(events, fn
               {:request, parsed} ->
                 parsed.method == "GET" and
                   parsed.target == "/widgets?x=1" and
                   parsed.version == {1, 1} and
                   (is_map(parsed.headers) or is_list(parsed.headers))

               _ ->
                 false
             end),
             "expected a :request event with parsed method/target/version, got: #{inspect(events)}"
    end

    test "preserves raw_headers verbatim including original case" do
      raw =
        "GET / HTTP/1.1\r\n" <>
          "Host: example.com\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Upgrade: websocket\r\n" <>
          "\r\n"

      state = H1Codec.new([])
      events = drain([], state, [raw])

      parsed =
        Enum.find_value(events, fn
          {:request, p} -> p
          _ -> nil
        end)

      assert parsed, "expected :request event, got: #{inspect(events)}"
      raw_headers = parsed.raw_headers

      # raw_headers must be the wire bytes (or an exact-case header list);
      # either way, "Connection: Upgrade" with that exact case must round-trip.
      stringified =
        case raw_headers do
          bin when is_binary(bin) -> bin
          list when is_list(list) -> Enum.map_join(list, "\r\n", fn {k, v} -> "#{k}: #{v}" end)
        end

      assert stringified =~ "Connection: Upgrade",
             "raw_headers must preserve original case 'Connection: Upgrade', got: #{inspect(raw_headers)}"

      refute stringified =~ "connection: upgrade",
             "raw_headers must NOT be lowercased"
    end
  end

  describe "chunked body" do
    test "forwards chunks preserving original chunk boundaries" do
      head =
        "POST /upload HTTP/1.1\r\n" <>
          "Host: example.com\r\n" <>
          "Transfer-Encoding: chunked\r\n" <>
          "\r\n"

      chunk1 = "5\r\nhello\r\n"
      chunk2 = "6\r\n world\r\n"
      finish = "0\r\n\r\n"

      state = H1Codec.new([])
      events = drain([], state, [head, chunk1, chunk2, finish])

      body_chunks =
        Enum.flat_map(events, fn
          {:body_chunk, c} -> [c]
          {:body, c} -> [c]
          _ -> []
        end)

      # Two distinct emissions (one per inbound chunk), preserving boundaries.
      assert length(body_chunks) >= 2,
             "expected at least two emitted body chunks, got: #{inspect(body_chunks)}"
    end

    test "trailers are forwarded verbatim after chunked body" do
      head =
        "POST /upload HTTP/1.1\r\n" <>
          "Host: example.com\r\n" <>
          "Transfer-Encoding: chunked\r\n" <>
          "Trailer: X-Checksum\r\n" <>
          "\r\n"

      body =
        "5\r\nhello\r\n" <>
          "0\r\n" <>
          "X-Checksum: abc123\r\n" <>
          "\r\n"

      state = H1Codec.new([])
      events = drain([], state, [head, body])

      trailers =
        Enum.find_value(events, fn
          {:trailers, t} -> t
          _ -> nil
        end)

      assert trailers, "expected :trailers event, got: #{inspect(events)}"

      stringified =
        case trailers do
          bin when is_binary(bin) -> bin
          list when is_list(list) -> Enum.map_join(list, "\r\n", fn {k, v} -> "#{k}: #{v}" end)
          map when is_map(map) -> map |> Enum.map_join("\r\n", fn {k, v} -> "#{k}: #{v}" end)
        end

      assert stringified =~ "X-Checksum",
             "trailers must include X-Checksum, got: #{inspect(trailers)}"
    end
  end

  describe "keep-alive" do
    test "two sequential GETs on the same byte stream are both parsed" do
      req1 = "GET /a HTTP/1.1\r\nHost: example.com\r\n\r\n"
      req2 = "GET /b HTTP/1.1\r\nHost: example.com\r\n\r\n"

      state = H1Codec.new([])
      events = drain([], state, [req1, req2])

      parsed_targets =
        Enum.flat_map(events, fn
          {:request, p} -> [p.target]
          _ -> []
        end)

      assert "/a" in parsed_targets and "/b" in parsed_targets,
             "expected both /a and /b parsed in keep-alive, got: #{inspect(parsed_targets)}"
    end

    test "Connection: close signals codec NOT to return socket to listener" do
      raw =
        "GET / HTTP/1.1\r\n" <>
          "Host: example.com\r\n" <>
          "Connection: close\r\n" <>
          "\r\n"

      state = H1Codec.new([])
      events = drain([], state, [raw])

      parsed =
        Enum.find_value(events, fn
          {:request, p} -> p
          _ -> nil
        end)

      assert parsed
      # Either an explicit field or a derived flag — we accept both.
      keep_alive? =
        Map.get(parsed, :keep_alive?, Map.get(parsed, :keep_alive, true))

      refute keep_alive?,
             "Connection: close MUST disable keep-alive on the inbound socket"
    end
  end

  describe "Content-Length-bounded body streaming (no buffering)" do
    test "body chunks emit before the full body is fed" do
      head =
        "POST /upload HTTP/1.1\r\n" <>
          "Host: example.com\r\n" <>
          "Content-Length: 200\r\n" <>
          "\r\n"

      part1 = String.duplicate("a", 50)
      part2 = String.duplicate("b", 150)

      state = H1Codec.new([])

      {events_after_head, state} = feed_collect(state, head)
      {events_after_part1, _state} = feed_collect(state, part1)

      first_emit_chunks =
        Enum.flat_map(events_after_head ++ events_after_part1, fn
          {:body_chunk, c} -> [c]
          {:body, c} -> [c]
          _ -> []
        end)

      assert first_emit_chunks != [],
             "expected the codec to emit body bytes BEFORE the full Content-Length is fed (streaming), but got nothing after #{byte_size(part1)} of 200 bytes"

      total_emitted = Enum.reduce(first_emit_chunks, 0, &(byte_size(&1) + &2))

      assert total_emitted == byte_size(part1),
             "the streamed bytes so far should equal what was fed (#{byte_size(part1)}); got #{total_emitted}"

      # Sanity: feeding the rest still works.
      {_, _state2} = feed_collect(state, part2)
    end
  end
end

defmodule AlterneraProxy.Proxy.Streaming.H1ChunkedDecoderTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.H1ChunkedDecoder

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

  describe "chunk-size grammar (RFC 9112 §7.1) — F1" do
    # `chunk-size = 1*HEXDIG`. Each of these was accepted before, and then the
    # ORIGINAL bytes were forwarded to the upstream unchanged — accepting
    # leniently and forwarding verbatim is what hands the framing disagreement
    # to the backend. All three reference proxies in the HTTP Garden answer 400.
    test "refuses a signed chunk size" do
      # `Integer.parse/2` accepts a leading sign: `+5` read as 5 and `-0` as 0,
      # i.e. as the terminating chunk. (`-1` was already refused, but only by
      # the `n >= 0` guard, not by the grammar.)
      for size <- ["+5", "-0", "-1", "+0"] do
        assert {:error, :invalid_chunk_size} =
                 H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), size <> "\r\nhello\r\n0\r\n\r\n"),
               "expected #{inspect(size)} to be refused as a chunk size"
      end
    end

    test "refuses a chunk size no 64-bit signed integer holds" do
      # Forwarded as written: a next hop that parses `10000000000000005` into a
      # 64-bit integer without an overflow check reads a 5-byte chunk.
      for size <- ["8000000000000000", "10000000000000005", String.duplicate("f", 4_000)] do
        assert {:error, :invalid_chunk_size} =
                 H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), size <> "\r\nhello\r\n0\r\n\r\n"),
               "expected #{String.slice(size, 0, 20)} to be refused as a chunk size"
      end

      assert {:more, _consumed, _decoder} =
               H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), "7fffffffffffffff\r\nhello")
    end

    test "refuses whitespace around the chunk size, including a bare CR" do
      # `String.trim/1` stripped leading and trailing whitespace INCLUDING
      # `\r`, so `2\r\r;a` parsed as size 2. That is `trophy/03-cr-in-chunk-ext`,
      # which hides a second request behind exactly that line.
      for size <- ["\t5", "           0", " 5", "5 ", "2\r"] do
        assert {:error, :invalid_chunk_size} =
                 H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), size <> "\r\nhello\r\n0\r\n\r\n"),
               "expected #{inspect(size)} to be refused as a chunk size"
      end
    end

    test "refuses a chunk size that is not pure hex" do
      # NB "0b1" belongs on the ACCEPT side — it is three hex digits (0xB1),
      # not a binary literal.
      for size <- ["5_", "0x5", "5xyz", "", "5g", "٥"] do
        assert {:error, :invalid_chunk_size} =
                 H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), size <> "\r\nhello\r\n0\r\n\r\n"),
               "expected #{inspect(size)} to be refused as a chunk size"
      end
    end

    test "accepts hex in either case, and a chunk extension" do
      assert {:done, _, <<>>, _} =
               H1ChunkedDecoder.feed(
                 H1ChunkedDecoder.new(unwrap: true),
                 "A\r\n0123456789\r\n0\r\n\r\n"
               )

      assert {:done, "hello", <<>>, _} =
               H1ChunkedDecoder.feed(
                 H1ChunkedDecoder.new(unwrap: true),
                 "5;name=value\r\nhello\r\n0\r\n\r\n"
               )

      assert {:done, "hello", <<>>, _} =
               H1ChunkedDecoder.feed(
                 H1ChunkedDecoder.new(unwrap: true),
                 "5;n=\"v;x\"\r\nhello\r\n0\r\n\r\n"
               )
    end

    test "caps the chunk-size line whether or not the CRLF arrives with it" do
      # The 4 KiB cap was enforced only on the "still arriving" branch, so a
      # peer that wrote the whole line AND its CRLF in one go skipped it: this
      # 80 KB of syntactically VALID extensions was accepted and forwarded.
      # Read boundaries are not a security boundary — both paths must refuse.
      line = "5" <> String.duplicate(";a=b", 20_000)
      whole = line <> "\r\nhello\r\n0\r\n\r\n"

      assert {:error, :chunk_size_line_too_long} =
               H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), whole)

      # Split so the CRLF lands in a later feed — the branch that always
      # worked. The first part must stay UNDER the cap, or it is refused on
      # the "still arriving" branch and the second branch is never reached.
      {head, tail} = String.split_at(whole, 3_000)
      {:more, _, d} = H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), head)
      assert {:error, :chunk_size_line_too_long} = H1ChunkedDecoder.feed(d, tail)
    end

    test "refuses a control character inside a chunk extension" do
      # A CTL inside an extension is where a stricter or sloppier hop would end
      # the line somewhere else than we do.
      for ext <- [";a\rb", ";a\0b", ";a\x7Fb"] do
        assert {:error, :invalid_chunk_ext} =
                 H1ChunkedDecoder.feed(
                   H1ChunkedDecoder.new(),
                   "5" <> ext <> "\r\nhello\r\n0\r\n\r\n"
                 ),
               "expected #{inspect(ext)} to be refused as a chunk extension"
      end
    end

    test "refuses a chunk extension that is not the RFC 9112 §7.1.1 grammar" do
      # `;` with no name is SMUG-CHUNK-BARE-SEMICOLON; `;bad[=x` is
      # SMUG-CHUNK-EXT-INVALID-TOKEN. Both were forwarded with a 200 until
      # 2026-08-24 — see the note above `scan_trailer_section/1`.
      refusals = [
        ";",
        ";;a",
        ";a;",
        ";bad[=x",
        # `=` with no value, and a value that is neither token nor quoted-string
        ";a=",
        ";a=b[c",
        # unterminated quoted-string, and a quoted-string with a bare CR in it
        ";a=\"unterminated",
        ";a=\"v\rx\"",
        # a token may not be quoted halfway through
        ";a=b\"c\"",
        # trailing junk after a complete quoted-string value
        ";a=\"v\"x"
      ]

      for ext <- refusals do
        assert {:error, :invalid_chunk_ext} =
                 H1ChunkedDecoder.feed(
                   H1ChunkedDecoder.new(),
                   "5" <> ext <> "\r\nhello\r\n0\r\n\r\n"
                 ),
               "expected #{inspect(ext)} to be refused as a chunk extension"
      end
    end

    test "accepts every chunk extension the grammar allows" do
      accepted = [
        ";a",
        ";a=b",
        ";a;b",
        ";a=b;c=d",
        # quoted-string values, including a quoted `;` and a quoted-pair
        ";a=\"v;x\"",
        ";a=\"v\\\"x\"",
        ";a=\"\"",
        # BWS is in the ABNF for chunk-ext (unlike the chunk-size itself, N6)
        ";a = b",
        "; a ; b = \"c\"",
        # the one extension deployed at scale: AWS SigV4 streaming uploads
        ";chunk-signature=1a2b3c"
      ]

      for ext <- accepted do
        assert {:done, "hello", <<>>, []} =
                 H1ChunkedDecoder.feed(
                   H1ChunkedDecoder.new(unwrap: true),
                   "5" <> ext <> "\r\nhello\r\n0\r\n\r\n"
                 ),
               "expected #{inspect(ext)} to be accepted as a chunk extension"
      end
    end
  end

  describe "trailer section" do
    test "refuses a bare LF where the trailer section should be" do
      # SMUG-CHUNK-LF-TRAILER. This used to buffer the `\n` and wait for bytes
      # that never arrive, so the client timed out instead of getting an answer.
      assert {:error, :malformed_trailer} =
               H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), "5\r\nhello\r\n0\r\n\n")
    end

    test "refuses a bare CR or LF inside a trailer line, and obs-fold" do
      for tail <- [
            "X-A: b\r\n\n",
            "X-A: b\nX-B: c\r\n\r\n",
            "X-A: b\rX-B: c\r\n\r\n",
            " X-A: b\r\n\r\n"
          ] do
        assert {:error, :malformed_trailer} =
                 H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), "0\r\n" <> tail),
               "expected trailer section #{inspect(tail)} to be refused"
      end
    end

    test "still accepts a valid trailer section, whole or split" do
      assert {:done, _, <<>>, [{"x-a", "b"}]} =
               H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), "0\r\nX-A: b\r\n\r\n")

      # A partial line, and a `\r` whose `\n` has not arrived yet, are not
      # errors — the scan has to say "valid so far" or byte-at-a-time input
      # would be refused.
      {:more, _, d} = H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), "0\r\nX-A: b\r")
      assert {:done, _, <<>>, [{"x-a", "b"}]} = H1ChunkedDecoder.feed(d, "\n\r\n")
    end

    test "caps the trailer section however the reads happen to split" do
      # The cap used to be checked only on the "still arriving" branch, so a
      # section whose terminator landed in the SAME feed was never measured:
      # the identical bytes were accepted or refused depending on where TCP
      # split the read — the wrong-side-of-the-branch shape F12 fixed for the
      # chunk-size line.
      line = "x-pad: " <> String.duplicate("a", 100) <> "\r\n"
      oversized = "0\r\n" <> String.duplicate(line, 200) <> "\r\n"

      assert byte_size(oversized) > 16 * 1024

      assert {:error, :trailer_section_too_long} =
               H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), oversized)

      # Split across two feeds: the same answer.
      half = div(byte_size(oversized), 2)
      {first, second} = String.split_at(oversized, half)

      assert {:error, :trailer_section_too_long} =
               (case H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), first) do
                  {:more, _, d} -> H1ChunkedDecoder.feed(d, second)
                  other -> other
                end)
    end

    test "accepts a message with no trailers at all" do
      assert {:done, _, <<>>, []} =
               H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), "5\r\nhello\r\n0\r\n\r\n")
    end
  end

  describe "trailer-section field-line grammar" do
    # The scan used to check line endings and the first byte only, so these
    # lines were ACCEPTED and replayed verbatim to the other hop while
    # `parse_trailer_lines/1` dropped them — the proxy forwarding a field that
    # nothing it records, matches or reports could ever see.
    defp trailered(trailer_section) do
      "0\r\n" <> trailer_section <> "\r\n"
    end

    test "refuses a colon-less trailer line" do
      d = H1ChunkedDecoder.new()

      assert {:error, :malformed_trailer} =
               H1ChunkedDecoder.feed(d, trailered("X-Injected\r\nTrailer: v\r\n"))
    end

    test "refuses a space before the colon" do
      d = H1ChunkedDecoder.new()

      assert {:error, :malformed_trailer} =
               H1ChunkedDecoder.feed(d, trailered("X-Checksum : v\r\n"))
    end

    test "refuses a NUL in a trailer value" do
      d = H1ChunkedDecoder.new()

      assert {:error, :malformed_trailer} =
               H1ChunkedDecoder.feed(d, trailered("X-Checksum: a\0b\r\n"))
    end

    test "accepts an ordinary trailer section" do
      d = H1ChunkedDecoder.new()

      assert {:done, _consumed, <<>>, trailers} =
               H1ChunkedDecoder.feed(d, trailered("X-Checksum: v\r\nX-Other: 1\r\n"))

      assert trailers == [{"x-checksum", "v"}, {"x-other", "1"}]
    end

    test "obs-text in a trailer value is still allowed" do
      d = H1ChunkedDecoder.new()

      assert {:done, _consumed, <<>>, [{"x-checksum", value}]} =
               H1ChunkedDecoder.feed(d, trailered("X-Checksum: caf\xC3\xA9\r\n"))

      assert value == "caf\xC3\xA9"
    end

    test "the incremental scan reaches the same verdict byte by byte" do
      # `trailer_scan_pos` resumes the scan at the last validated line
      # boundary; a per-byte feed is what proves the resume point is right.
      wire = trailered("X-Checksum: v\r\nX-Other: 1\r\n")

      assert {:done, _consumed, <<>>} = feed_byte_by_byte(H1ChunkedDecoder.new(), wire)

      bad = trailered("X-Checksum: v\r\nX-Injected\r\n")
      assert {:error, :malformed_trailer} = feed_byte_by_byte(H1ChunkedDecoder.new(), bad)
    end
  end

  describe "trailer-section forbidden fields (RFC 9110 §6.5.1)" do
    # The H1 -> H1 path replays the raw chunked stream — trailers included — so
    # a field we cannot drop is a field we must refuse: forwarded, a
    # trailer-merging next hop re-derives framing from it and desyncs from this
    # hop, which is the smuggling / response-splitting primitive. The H2 bridge
    # strips the same set instead, because it is rewriting the section rather
    # than replaying it (`Bridge.TrailerTranslator`). One list, in `H1Grammar`.
    #
    # Note the decoder also parses UPSTREAM response bodies, so the same
    # refusal answers 400 request-side and 502 response-side.
    for field <- ~w(content-length transfer-encoding host trailer te
                    authorization proxy-authorization content-encoding
                    content-type content-range) do
      test "refuses #{field} in a trailer section" do
        d = H1ChunkedDecoder.new()

        assert {:error, :forbidden_trailer_field} =
                 H1ChunkedDecoder.feed(d, trailered("#{unquote(field)}: v\r\n"))
      end
    end

    test "refuses a forbidden field regardless of case" do
      d = H1ChunkedDecoder.new()

      assert {:error, :forbidden_trailer_field} =
               H1ChunkedDecoder.feed(d, trailered("Content-Length: 5\r\n"))

      assert {:error, :forbidden_trailer_field} =
               H1ChunkedDecoder.feed(
                 H1ChunkedDecoder.new(),
                 trailered("TRANSFER-ENCODING: x\r\n")
               )
    end

    test "refuses a forbidden field that follows a legitimate one" do
      d = H1ChunkedDecoder.new()

      assert {:error, :forbidden_trailer_field} =
               H1ChunkedDecoder.feed(
                 d,
                 trailered("X-Checksum: abc\r\nTransfer-Encoding: chunked\r\n")
               )
    end

    test "reaches the same verdict byte by byte" do
      wire = trailered("X-Checksum: abc\r\nContent-Length: 5\r\n")

      assert {:error, :forbidden_trailer_field} =
               feed_byte_by_byte(H1ChunkedDecoder.new(), wire)
    end

    test "a grammar error still reports malformed_trailer, not the field tag" do
      # The two refusals are distinct on purpose: one is the line's shape, the
      # other its identity, and an operator reading the log wants to know which.
      d = H1ChunkedDecoder.new()

      assert {:error, :malformed_trailer} =
               H1ChunkedDecoder.feed(d, trailered("Content-Length\r\n"))
    end

    test "still accepts trailers a real client sends" do
      d = H1ChunkedDecoder.new()

      assert {:done, _consumed, <<>>, trailers} =
               H1ChunkedDecoder.feed(
                 d,
                 trailered("grpc-status: 0\r\ngrpc-message: ok\r\nX-Checksum: abc\r\n")
               )

      assert trailers == [{"grpc-status", "0"}, {"grpc-message", "ok"}, {"x-checksum", "abc"}]
    end

    test "unwrap mode (H2 bridge capture) refuses the same set" do
      # `unwrap: true` is the capture/bridge decoder. The refusal is in the
      # shared scan, so it cannot apply to only one mode.
      d = H1ChunkedDecoder.new(unwrap: true)

      assert {:error, :forbidden_trailer_field} =
               H1ChunkedDecoder.feed(d, trailered("Host: evil\r\n"))
    end
  end

  describe "an incomplete chunk-size line is held, not forwarded" do
    # The pass-through mode hands `consumed` to the caller, who writes it to
    # the other hop. Returning a size line before it had parsed forwarded up
    # to 4 KiB that no grammar had seen: a bare-LF "body" carrying a second
    # request went upstream verbatim.

    test "a bare-LF body carrying a second request is refused with nothing consumed" do
      smuggle = "0\n\nPOST /admin HTTP/1.1\nHost: other\nContent-Length: 0\n\n"

      assert {:error, :invalid_chunk_size} =
               H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), smuggle)
    end

    test "bytes of a partial size line are not returned until the line parses" do
      assert {:more, <<>>, d} =
               H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), "POST /admin HTTP/1.1")

      assert {:error, :invalid_chunk_size} = H1ChunkedDecoder.feed(d, "\r\n")
    end

    test "a size line split across feeds goes out whole, once complete" do
      d = H1ChunkedDecoder.new()
      assert {:more, <<>>, d} = H1ChunkedDecoder.feed(d, "5")
      assert {:more, <<>>, d} = H1ChunkedDecoder.feed(d, ";a=b\r")
      assert {:more, "5;a=b\r\nhel", d} = H1ChunkedDecoder.feed(d, "\nhel")
      assert {:done, "lo\r\n0\r\n\r\n", "", []} = H1ChunkedDecoder.feed(d, "lo\r\n0\r\n\r\n")
    end

    test "byte-at-a-time input still reproduces the wire bytes" do
      body = build_chunked(["hello", "world!"])

      assert {:done, ^body, ""} = feed_byte_by_byte(H1ChunkedDecoder.new(), body)
    end

    test "a bare CR inside a partial size line is refused at once" do
      assert {:error, :invalid_chunk_size} =
               H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), "5\rx")
    end
  end
end

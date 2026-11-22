defmodule AlterneraProxy.CompressionTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Compression

  @codings ["gzip", "deflate", "br", "zstd"]

  doctest AlterneraProxy.Compression,
    only: [accepted?: 2, negotiate: 2, serve_time_encodings: 0, canonical_coding: 1],
    import: true

  describe "accepted?/2" do
    test "a listed coding is accepted, an unlisted one is not" do
      assert Compression.accepted?("gzip, deflate, br", "gzip")
      assert Compression.accepted?("gzip, deflate, br", "br")
      refute Compression.accepted?("gzip, deflate, br", "zstd")
    end

    test "q=0 refuses a coding, a positive q accepts it" do
      refute Compression.accepted?("gzip;q=0, br", "gzip")
      assert Compression.accepted?("gzip;q=0.5", "gzip")
      assert Compression.accepted?("gzip; q=1.0", "gzip")
    end

    test "* stands for every coding not named explicitly" do
      assert Compression.accepted?("*", "zstd")
      assert Compression.accepted?("gzip, *;q=0.1", "br")
      refute Compression.accepted?("gzip, *;q=0", "br")
      refute Compression.accepted?("*, gzip;q=0", "gzip")
    end

    test "x-gzip and gzip are the same coding, case-insensitively" do
      assert Compression.accepted?("x-gzip", "gzip")
      assert Compression.accepted?("GZIP", "gzip")
      assert Compression.accepted?("gzip", "x-gzip")
    end

    test "a missing, empty or malformed header accepts nothing" do
      refute Compression.accepted?(nil, "gzip")
      refute Compression.accepted?("", "gzip")
      refute Compression.accepted?("identity", "gzip")
      refute Compression.accepted?(",,;", "gzip")
    end
  end

  describe "negotiate/2" do
    @candidates ~w(gzip br zstd deflate)

    test "the client's q decides" do
      assert Compression.negotiate("gzip;q=0.3, br;q=0.8, zstd;q=0.5", @candidates) == "br"
      assert Compression.negotiate("br;q=0.8, zstd;q=0.9", @candidates) == "zstd"
    end

    test "equal weights fall to the first candidate" do
      assert Compression.negotiate("br, zstd, gzip, deflate", @candidates) == "gzip"
      assert Compression.negotiate("br, zstd", @candidates) == "br"
      assert Compression.negotiate("br, zstd", ["zstd", "br"]) == "zstd"
    end

    test "* covers the unnamed codings at its own weight" do
      assert Compression.negotiate("*", @candidates) == "gzip"
      assert Compression.negotiate("*;q=0.1, br;q=0.5", @candidates) == "br"
      assert Compression.negotiate("*, gzip;q=0", @candidates) == "br"
    end

    test "refused or unknown codings are never picked" do
      assert Compression.negotiate("gzip;q=0, br;q=0", @candidates) == nil
      assert Compression.negotiate("identity, compress", @candidates) == nil
      assert Compression.negotiate("x-gzip", @candidates) == "gzip"
    end

    test "a missing or empty header picks nothing" do
      assert Compression.negotiate(nil, @candidates) == nil
      assert Compression.negotiate("", @candidates) == nil
    end
  end

  describe "decompress_capped/3 (storage-path bomb guard)" do
    test "roundtrips under the cap for every encoding" do
      data = String.duplicate("hello capped world ", 100)

      for encoding <- ["gzip", "deflate", "br", "zstd"] do
        {:ok, compressed} = Compression.compress(data, encoding)

        assert {:ok, ^data} = Compression.decompress_capped(compressed, encoding, 1_000_000),
               "roundtrip failed for #{encoding}"
      end
    end

    test "identity passes through regardless of size" do
      data = String.duplicate("x", 1000)
      assert {:ok, ^data} = Compression.decompress_capped(data, "identity", 10)
    end

    test "a decompression bomb aborts at the ceiling instead of materializing" do
      # 1 MiB of zeros compresses to ~1 KB; with a 64 KB ceiling the capped
      # variant must abort, never producing the full megabyte.
      bomb_plain = :binary.copy(<<0>>, 1024 * 1024)

      for encoding <- ["gzip", "deflate", "br", "zstd"] do
        {:ok, bomb} = Compression.compress(bomb_plain, encoding)
        assert byte_size(bomb) < 64 * 1024, "bomb setup failed for #{encoding}"

        assert {:error, :decompressed_too_large} =
                 Compression.decompress_capped(bomb, encoding, 64 * 1024),
               "ceiling not enforced for #{encoding}"
      end
    end

    test "corrupted input returns an error, not a crash" do
      assert {:error, _} = Compression.decompress_capped("not gzip", "gzip", 1000)
    end

    test "every truncation of a small body is an error, never its decoded prefix" do
      data = String.duplicate("x", 100)

      for encoding <- @codings do
        {:ok, compressed} = Compression.compress(data, encoding)

        for size <- 1..(byte_size(compressed) - 1) do
          truncated = binary_part(compressed, 0, size)

          assert {:error, :incomplete_stream} =
                   Compression.decompress_capped(truncated, encoding, 1_000),
                 "#{encoding} cut to #{size} of #{byte_size(compressed)} B decoded"
        end
      end
    end

    test "a truncated body spanning several input slices and blocks is an error" do
      # Incompressible, so the compressed body spans many 16 KB input slices
      # and several 128 KB zstd blocks; each cut leaves whole blocks decoded.
      data = Base.encode64(:crypto.strong_rand_bytes(300_000))

      for encoding <- @codings do
        {:ok, compressed} = Compression.compress(data, encoding)
        size = byte_size(compressed)
        assert size > 16 * 1024 * 4, "setup: #{encoding} body must span several slices"

        assert {:ok, ^data} = Compression.decompress_capped(compressed, encoding, 1_000_000)

        for cut <- [10, 16 * 1024, div(size, 2), size - 4, size - 1] do
          assert {:error, :incomplete_stream} =
                   Compression.decompress_capped(
                     binary_part(compressed, 0, cut),
                     encoding,
                     1_000_000
                   ),
                 "#{encoding} cut to #{cut} of #{size} B decoded"
        end
      end
    end

    test "a truncated body is logged" do
      {:ok, compressed} = Compression.compress(String.duplicate("x", 100), "zstd")
      truncated = binary_part(compressed, 0, div(byte_size(compressed), 2))

      # The test env runs at `level: :none`; a module level lets the warning
      # through without the global `Logger.configure/1` an async file can't use.
      Logger.put_module_level(Compression, :warning)
      on_exit(fn -> Logger.delete_module_level(Compression) end)

      log =
        capture_log(fn ->
          assert {:error, :incomplete_stream} =
                   Compression.decompress_capped(truncated, "zstd", 1_000)
        end)

      assert log =~ "zstd body of #{byte_size(truncated)} B does not finish its stream"
    end

    test "an empty body decodes to empty for every encoding" do
      for encoding <- @codings do
        assert {:ok, ""} = Compression.decompress_capped("", encoding, 1_000)
      end
    end
  end

  describe "streaming_decompress_finish/1" do
    test "is :ok after a complete stream fed in pieces of every size" do
      data = String.duplicate("hello streaming finish ", 20)

      for encoding <- @codings do
        {:ok, compressed} = Compression.compress(data, encoding)

        for piece <- 1..byte_size(compressed) do
          assert {:ok, ^data} = stream_decode(compressed, encoding, piece),
                 "#{encoding} in #{piece}-byte pieces"
        end
      end
    end

    test "an empty chunk after the end of the stream keeps it complete" do
      for encoding <- @codings do
        {:ok, compressed} = Compression.compress("done", encoding)
        {:ok, stream} = Compression.streaming_decompress_init(encoding)
        {:ok, "done", stream} = Compression.streaming_decompress_chunk(stream, compressed)
        {:ok, "", stream} = Compression.streaming_decompress_chunk(stream, "")

        assert :ok = Compression.streaming_decompress_finish(stream), encoding
      end
    end

    test "is {:error, :incomplete_stream} when the input stopped short" do
      for encoding <- @codings do
        {:ok, compressed} = Compression.compress(String.duplicate("x", 100), encoding)
        {:ok, stream} = Compression.streaming_decompress_init(encoding)

        {:ok, _prefix, stream} =
          Compression.streaming_decompress_chunk(
            stream,
            binary_part(compressed, 0, byte_size(compressed) - 1)
          )

        assert {:error, :incomplete_stream} = Compression.streaming_decompress_finish(stream),
               encoding
      end
    end
  end

  describe "a body of several gzip members or zstd frames" do
    # RFC 1952 §2.2 and RFC 8878 §3.1 both allow it; each part is compressed
    # on its own and the parts are concatenated.
    @parts ["hello ", "multi-part ", "world"]

    for encoding <- ["gzip", "zstd"] do
      test "#{encoding}: decodes every part, whole and in pieces of every size" do
        body = compress_parts(@parts, unquote(encoding))
        text = Enum.join(@parts)

        assert {:ok, ^text} = Compression.decompress_capped(body, unquote(encoding), 1_000)

        for piece <- 1..byte_size(body) do
          assert {:ok, ^text} = stream_decode(body, unquote(encoding), piece),
                 "#{piece}-byte pieces"
        end
      end

      test "#{encoding}: cut on a part boundary it is the parts before; anywhere else it is incomplete" do
        compressed = Enum.map(@parts, &elem(Compression.compress(&1, unquote(encoding)), 1))
        body = Enum.join(compressed)

        # {compressed size, text} of every whole-part prefix.
        boundaries =
          compressed
          |> Enum.zip(@parts)
          |> Enum.scan({0, ""}, fn {part, text}, {size, acc} ->
            {size + byte_size(part), acc <> text}
          end)
          |> Map.new()

        for size <- 1..(byte_size(body) - 1) do
          cut = binary_part(body, 0, size)
          result = Compression.decompress_capped(cut, unquote(encoding), 1_000)

          case boundaries do
            %{^size => text} ->
              assert {:ok, ^text} = result, "cut to #{size} B"

            _ ->
              assert {:error, :incomplete_stream} = result, "cut to #{size} B"
          end
        end
      end
    end

    test "zstd: skippable frames anywhere are dropped" do
      body =
        skippable_frame(0, "meta") <>
          compress_parts(["hello "], "zstd") <>
          skippable_frame(15, "") <> compress_parts(["world"], "zstd") <> skippable_frame(3, "x")

      assert {:ok, "hello world"} = Compression.decompress_capped(body, "zstd", 1_000)

      for piece <- 1..byte_size(body) do
        assert {:ok, "hello world"} = stream_decode(body, "zstd", piece), "#{piece}-byte pieces"
      end
    end

    test "zstd: a checksummed frame and an RLE block decode, whole and in pieces" do
      # `zstd --check` output for "checksummed zstd frame" — ezstd writes no
      # checksum — then a single-segment frame of one RLE block, 40 × "z".
      checksummed =
        <<0x28, 0xB5, 0x2F, 0xFD, 0x04, 0x58, 0xB1, 0x00, 0x00, "checksummed zstd frame", 0xCF,
          0xAC, 0x64, 0xD3>>

      rle = <<0x28, 0xB5, 0x2F, 0xFD, 0x20, 40, 40 * 8 + 3::little-24, ?z>>
      body = checksummed <> rle
      text = "checksummed zstd frame" <> String.duplicate("z", 40)

      for piece <- 1..byte_size(body) do
        assert {:ok, ^text} = stream_decode(body, "zstd", piece), "#{piece}-byte pieces"
      end
    end
  end

  describe "bytes after the end of the body" do
    # A body is decoded whole or not at all: bytes that are not another gzip
    # member or zstd frame would otherwise vanish from the stored body
    # without a trace. deflate and br are one stream each, so anything after
    # it is refused, a second stream included. Zero padding after gzip is the
    # one exception, and only `decompress_capped/3` makes it.
    test "are an error for every encoding, whole or in a chunk of their own" do
      for encoding <- @codings, trailer <- ["garbage!", <<0, 0, 0, 0>>, <<0>>] do
        {:ok, body} = Compression.compress("hello", encoding)

        unless encoding == "gzip" and trailer != "garbage!" do
          assert {:error, _} = Compression.decompress_capped(body <> trailer, encoding, 1_000),
                 "#{encoding} + #{inspect(trailer)}"
        end

        assert {:error, _} = stream_decode_chunks([body, trailer], encoding),
               "#{encoding} + #{inspect(trailer)} in its own chunk"
      end
    end

    test "a second deflate or br stream is refused" do
      for encoding <- ["deflate", "br"] do
        body = compress_parts(["hello ", "world"], encoding)
        assert {:error, _} = Compression.decompress_capped(body, encoding, 1_000), encoding
      end
    end
  end

  describe "decompress_capped/3 and zero padding after gzip" do
    test "the zeros are dropped, whatever their length" do
      # A trailer under 16 MiB of content ends in zero bytes itself, so every
      # case here needs a cut past the start of the zero run.
      for encoding <- ["gzip", "x-gzip"], padding <- [1, 2, 4, 9, 512, 9813] do
        {:ok, body} = Compression.compress("hello padded world", "gzip")

        assert {:ok, "hello padded world"} =
                 Compression.decompress_capped(
                   body <> :binary.copy(<<0>>, padding),
                   encoding,
                   1_000
                 ),
               "#{encoding} + #{padding} zero bytes"
      end
    end

    test "after several members, and after content that ends in zeros" do
      body = compress_parts(["hello ", "world"], "gzip") <> :binary.copy(<<0>>, 100)
      assert {:ok, "hello world"} = Compression.decompress_capped(body, "gzip", 1_000)

      zeros = :binary.copy(<<0>>, 5000)
      {:ok, body} = Compression.compress(zeros, "gzip")
      assert {:ok, ^zeros} = Compression.decompress_capped(body <> <<0, 0, 0>>, "gzip", 10_000)
    end

    test "garbage, truncation and bodies of zeros alone are still errors" do
      {:ok, body} = Compression.compress("hello", "gzip")

      for bad <- [
            body <> "garbage!" <> <<0, 0>>,
            body <> <<0, 0>> <> "garbage!",
            binary_part(body, 0, byte_size(body) - 5) <> <<0, 0, 0, 0>>,
            <<0, 0, 0, 0>>
          ] do
        assert {:error, _} = Compression.decompress_capped(bad, "gzip", 1_000), inspect(bad)
      end
    end

    test "the ceiling still holds" do
      {:ok, bomb} = Compression.compress(:binary.copy(<<0>>, 1024 * 1024), "gzip")

      assert {:error, :decompressed_too_large} =
               Compression.decompress_capped(bomb <> <<0, 0, 0, 0>>, "gzip", 64 * 1024)
    end

    test "only gzip gets the exception" do
      for encoding <- ["deflate", "br", "zstd"] do
        {:ok, body} = Compression.compress("hello", encoding)

        assert {:error, _} =
                 Compression.decompress_capped(body <> <<0, 0, 0, 0>>, encoding, 1_000),
               encoding
      end
    end
  end

  describe "zstd compress/decompress" do
    test "compresses and decompresses a binary" do
      data = "hello from zstd compression test"
      assert {:ok, compressed} = Compression.compress(data, "zstd")
      assert is_binary(compressed)
      assert byte_size(compressed) > 0
      assert {:ok, ^data} = Compression.decompress_capped(compressed, "zstd", 1_000)
    end

    test "compress accepts iodata list input" do
      data = ["hello ", "from ", "zstd"]
      assert {:ok, compressed} = Compression.compress(data, "zstd")
      assert is_binary(compressed)
      assert {:ok, "hello from zstd"} = Compression.decompress_capped(compressed, "zstd", 1_000)
    end

    test "decompress returns error for corrupted data" do
      assert {:error, _} = Compression.decompress_capped(<<"not zstd data">>, "zstd", 1_000)
    end

    test "listed as a supported encoding" do
      assert Compression.supported?("zstd")
    end
  end

  describe "brotli compress/3 round-trip" do
    # The library's one-shot `:brotli.encode/2` lost input on large,
    # compressible bodies: `{:error, {:brotli_error, :nf}}` at 17 MiB, and a
    # stream that decoded short (720 KiB of 12 MiB of zeros at quality 5) with
    # no error at all. The sizes straddle the 16 KiB slice and the sizes it
    # failed at; random data stays small because it is slow at quality 11.
    @mib 1024 * 1024
    @compressible_sizes [0, 1, 16_383, 16_384, 16_385, @mib, 12 * @mib, 17 * @mib]
    @random_sizes [0, 1, 16_383, 16_384, 16_385, 256 * 1024]

    defp brotli_round_trip!(data, opts) do
      label = "#{byte_size(data)} B with #{inspect(opts)}"
      assert {:ok, compressed} = Compression.compress(data, "br", opts), label

      assert {:ok, decoded} =
               Compression.decompress_capped(compressed, "br", byte_size(data) + 1),
             label

      assert byte_size(decoded) == byte_size(data), label
      identical? = decoded == data
      assert identical?, "#{label}: decoded bytes differ from the input"
    end

    for quality <- [1, 3, 5, nil] do
      @opts if(quality, do: [brotli_quality: quality], else: [])

      test "zero bytes round-trip at #{inspect(@opts)}" do
        for size <- @compressible_sizes do
          brotli_round_trip!(:binary.copy(<<0>>, size), @opts)
        end
      end

      test "repetitive text round-trips at #{inspect(@opts)}" do
        for size <- @compressible_sizes do
          text = :binary.copy("lorem ipsum dolor sit amet ", div(size, 27) + 1)
          brotli_round_trip!(binary_part(text, 0, size), @opts)
        end
      end

      test "random bytes round-trip at #{inspect(@opts)}" do
        for size <- @random_sizes do
          brotli_round_trip!(:crypto.strong_rand_bytes(size), @opts)
        end
      end
    end
  end

  describe "streaming compress" do
    defp stream_compress(data, coding, chunk_size, opts) do
      {:ok, stream} = Compression.streaming_compress_init(coding, opts)

      {out, stream} =
        data
        |> chunk_every_bytes(chunk_size)
        |> Enum.reduce({[], stream}, fn chunk, {acc, stream} ->
          {:ok, out, stream} = Compression.streaming_compress_chunk(stream, chunk)
          {[acc | out], stream}
        end)

      {:ok, tail} = Compression.streaming_compress_finish(stream)
      IO.iodata_to_binary([out | tail])
    end

    test "decodes to the input for every coding, whatever the chunks" do
      json = Jason.encode!(for i <- 1..20_000, do: %{"id" => i, "name" => "n#{i}"})
      random = :crypto.strong_rand_bytes(300_000)

      for coding <- @codings, data <- [json, random, "", "x"], chunk <- [1_000, 65_537] do
        encoded = stream_compress(data, coding, chunk, size_hint: byte_size(data))

        assert {:ok, ^data} =
                 Compression.decompress_capped(encoded, coding, max(byte_size(data), 1)),
               "#{coding}, #{byte_size(data)} B in #{chunk} B chunks"
      end
    end

    # zstd flushes at every chunk, so only its bytes differ.
    test "writes what compress/3 writes for gzip, deflate and br" do
      json = Jason.encode!(for i <- 1..20_000, do: %{"id" => i})

      for coding <- ["gzip", "deflate", "br"] do
        assert stream_compress(json, coding, 16_384, brotli_quality: 4) ==
                 elem(Compression.compress(json, coding, brotli_quality: 4), 1)
      end
    end

    test "an abandoned stream is given up, twice over as well" do
      for coding <- ~w(gzip deflate br zstd) do
        {:ok, stream} = Compression.streaming_compress_init(coding)
        {:ok, _out, stream} = Compression.streaming_compress_chunk(stream, "some bytes")
        assert Compression.streaming_compress_abort(stream) == :ok
        assert Compression.streaming_compress_abort(stream) == :ok
      end

      {:ok, {:gzip, z} = stream} = Compression.streaming_compress_init("gzip")
      Compression.streaming_compress_abort(stream)
      assert_raise ErlangError, fn -> :zlib.deflate(z, "more") end
    end

    test "refuses identity and an unknown coding" do
      assert Compression.streaming_compress_init("identity") == {:error, :identity_no_compression}
      assert Compression.streaming_compress_init("lzma") == {:error, :unsupported_encoding}
    end
  end

  describe "deflate, zlib-wrapped or raw" do
    # A deflate body as a server sent it: the zlib format (RFC 1950), its
    # last block after a sync flush, then the Adler-32.
    @zlib_body Base.decode64!(
                 "eJxkjr0OgjAUhd/lzpXcFqqF1cHJjb1BvJom0JrSMmh4J5/BJ7MYf+N6fr5zLtA1wYS4J6hkmeVClQw6Z49PjasMVyKXKwZHsuRT2NlgetL9ABVmKDhHxKIQEgulhGIQQ6vd4TBQ0AO1zu7nIIO5dHY2MWGzreEj6Ga38zSaB/rtUkfjU5k/MGij92SDjtaERLw8+iluBqeWyFPF2EB+bLokvobTCvWn+Xb0pEWfrNt1DdMb9wUSKJYLjgvOa55Xhfwhloj/rDKT03QHAAD//wMAkANmug=="
               )

    defp raw_deflate(data) do
      z = :zlib.open()
      :ok = :zlib.deflateInit(z, :default, :deflated, -15, 8, :default)
      raw = IO.iodata_to_binary(:zlib.deflate(z, data, :finish))
      :zlib.close(z)
      raw
    end

    test "a zlib body with a sync flush before its last block decodes" do
      assert {:ok, json} = Compression.decompress_capped(@zlib_body, "deflate", 10_000)
      assert %{"timezone_abbreviation" => "GMT"} = Jason.decode!(json)
    end

    test "raw deflate (RFC 1951) sent as deflate decodes too, in pieces of every size" do
      data = String.duplicate("raw deflate body ", 20)
      raw = raw_deflate(data)

      assert {:ok, ^data} = Compression.decompress_capped(raw, "deflate", 10_000)

      for piece <- 1..byte_size(raw) do
        assert {:ok, ^data} = stream_decode(raw, "deflate", piece), "#{piece}-byte pieces"
      end
    end

    test "a raw body whose first two bytes pass as a zlib header decodes as raw" do
      # A non-final stored block whose padding bits make the first byte 0x08
      # and whose length (29) makes the pair a valid zlib header, then an
      # empty final stored block.
      data = String.duplicate("a", 29)
      nlen = Bitwise.bxor(29, 0xFFFF)

      raw =
        <<0x08, 29::little-16, nlen::little-16>> <>
          data <> <<0x01, 0::little-16, 0xFFFF::little-16>>

      # The streaming decoder takes it for zlib and fails ...
      assert {:error, _reason} = stream_decode(raw, "deflate", byte_size(raw))
      # ... the whole-body decode tries raw deflate after that.
      assert Compression.decompress_capped(raw, "deflate", 10_000) == {:ok, data}
    end

    test "the retry as the other format keeps the cap" do
      # The same body: its 29 bytes decoded on the retry are over a cap of 10.
      nlen = Bitwise.bxor(29, 0xFFFF)

      raw =
        <<0x08, 29::little-16, nlen::little-16>> <>
          String.duplicate("a", 29) <> <<0x01, 0::little-16, 0xFFFF::little-16>>

      assert {:error, :decompressed_too_large} = Compression.decompress_capped(raw, "deflate", 10)
    end

    test "a raw deflate body cut short is incomplete, as a zlib one is" do
      raw = raw_deflate(String.duplicate("x", 100))

      assert {:error, :incomplete_stream} =
               Compression.decompress_capped(
                 binary_part(raw, 0, byte_size(raw) - 1),
                 "deflate",
                 10_000
               )
    end

    test "a stream that ended before its first two bytes is incomplete" do
      {:ok, stream} = Compression.streaming_decompress_init("deflate")
      {:ok, "", stream} = Compression.streaming_decompress_chunk(stream, <<0x78>>)
      assert {:error, :incomplete_stream} = Compression.streaming_decompress_finish(stream)
    end

    test "bytes that are neither zlib nor raw deflate are refused" do
      assert {:error, _reason} =
               Compression.decompress_capped("not deflate at all", "deflate", 10_000)
    end
  end

  describe "streaming_decompress_init" do
    test "streaming_decompress_init returns a context for zstd" do
      assert {:ok, {:zstd, _ctx}} = Compression.streaming_decompress_init("zstd")
    end

    test "streaming_decompress_init returns a context for brotli" do
      assert {:ok, {:brotli, _decoder}} = Compression.streaming_decompress_init("br")
    end

    test "zstd streaming decompress round-trip" do
      data = String.duplicate("hello zstd streaming ", 100)
      {:ok, compressed} = Compression.compress(data, "zstd")

      {:ok, state} = Compression.streaming_decompress_init("zstd")

      # Feed as two chunks
      mid = div(byte_size(compressed), 2)
      chunk1 = binary_part(compressed, 0, mid)
      chunk2 = binary_part(compressed, mid, byte_size(compressed) - mid)

      {:ok, part1, state} = Compression.streaming_decompress_chunk(state, chunk1)
      {:ok, part2, state} = Compression.streaming_decompress_chunk(state, chunk2)

      assert part1 <> part2 == data
      assert :ok = Compression.streaming_decompress_finish(state)
    end

    test "zstd streaming decompress returns error for corrupted data" do
      {:ok, state} = Compression.streaming_decompress_init("zstd")

      assert {:error, {:zstd_error, _}} =
               Compression.streaming_decompress_chunk(state, <<"not zstd data">>)
    end

    test "zstd streaming decompress waits for more data on a truncated frame, and finish says so" do
      {:ok, compressed} = Compression.compress(String.duplicate("x", 100), "zstd")
      truncated = binary_part(compressed, 0, div(byte_size(compressed), 2))

      # A chunk ending mid-frame is partial input, not an error; the frame
      # is only known to be cut short once no more input comes.
      {:ok, state} = Compression.streaming_decompress_init("zstd")
      assert {:ok, "", state} = Compression.streaming_decompress_chunk(state, truncated)
      assert {:error, :incomplete_stream} = Compression.streaming_decompress_finish(state)
    end
  end

  describe "streaming_decompress_chunk_capped/3 output bound" do
    # One chunk smaller than an input slice that inflates far past the
    # budget: slicing the input does not bound it, the decoder has to stop.
    @inflated 32 * 1024 * 1024
    @budget 1024 * 1024

    for {encoding, opts, step} <- [
          # A brotli decoder yields at most one window per step, and RFC 7932
          # caps the window at 16 MiB.
          {"br", [brotli_quality: 5], 16 * 1024 * 1024},
          # The zstd context decodes into a 128 KiB buffer.
          {"zstd", [], 128 * 1024}
        ] do
      test "#{encoding}: decoding stops within one decoder step of the budget" do
        {:ok, chunk} =
          Compression.compress(
            :binary.copy(<<0>>, @inflated),
            unquote(encoding),
            unquote(opts)
          )

        assert byte_size(chunk) < 16 * 1024

        {:ok, stream} = Compression.streaming_decompress_init(unquote(encoding))

        assert {:capped, prefix, _stream} =
                 Compression.streaming_decompress_chunk_capped(stream, chunk, @budget)

        assert byte_size(prefix) > @budget
        assert byte_size(prefix) <= @budget + unquote(step)
        assert prefix == :binary.copy(<<0>>, byte_size(prefix))
      end

      test "#{encoding}: under the budget the output is what the uncapped decoder returns" do
        plain = :crypto.strong_rand_bytes(300_000) <> :binary.copy("abc", 200_000)
        {:ok, body} = Compression.compress(plain, unquote(encoding), unquote(opts))

        for piece <- [byte_size(body), 40_000, 1_000] do
          {:ok, stream} = Compression.streaming_decompress_init(unquote(encoding))

          {decoded, stream} =
            body
            |> chunk_every_bytes(piece)
            |> Enum.reduce({[], stream}, fn chunk, {acc, stream} ->
              assert {:ok, out, stream} =
                       Compression.streaming_decompress_chunk_capped(stream, chunk, 2_000_000)

              {[acc, out], stream}
            end)

          assert IO.iodata_to_binary(decoded) == plain
          assert :ok = Compression.streaming_decompress_finish(stream)
        end
      end
    end
  end

  defp compress_parts(parts, encoding) do
    Enum.map_join(parts, fn part ->
      {:ok, compressed} = Compression.compress(part, encoding)
      compressed
    end)
  end

  defp skippable_frame(variant, data),
    do: <<0x184D2A50 + variant::little-32, byte_size(data)::little-32, data::binary>>

  defp stream_decode(body, encoding, piece),
    do: stream_decode_chunks(chunk_every_bytes(body, piece), encoding)

  # Feeds `chunks` through a streaming decoder and finishes it:
  # `{:ok, decoded}` or the first error.
  defp stream_decode_chunks(chunks, encoding) do
    {:ok, stream} = Compression.streaming_decompress_init(encoding)

    fed =
      Enum.reduce_while(chunks, {:ok, [], stream}, fn chunk, {:ok, acc, stream} ->
        case Compression.streaming_decompress_chunk(stream, chunk) do
          {:ok, out, stream} -> {:cont, {:ok, [acc | out], stream}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    with {:ok, acc, stream} <- fed,
         :ok <- Compression.streaming_decompress_finish(stream) do
      {:ok, IO.iodata_to_binary(acc)}
    end
  end

  defp chunk_every_bytes(<<>>, _size), do: []

  defp chunk_every_bytes(data, size) when byte_size(data) <= size, do: [data]

  defp chunk_every_bytes(data, size) do
    <<chunk::binary-size(^size), rest::binary>> = data
    [chunk | chunk_every_bytes(rest, size)]
  end
end

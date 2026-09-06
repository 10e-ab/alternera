defmodule ReactiveProxy.CompressionTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Compression

  doctest ReactiveProxy.Compression,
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
  end

  describe "zstd compress/decompress" do
    test "compresses and decompresses a binary" do
      data = "hello from zstd compression test"
      assert {:ok, compressed} = Compression.compress(data, "zstd")
      assert is_binary(compressed)
      assert byte_size(compressed) > 0
      assert {:ok, ^data} = Compression.decompress(compressed, "zstd")
    end

    test "compress accepts iodata list input" do
      data = ["hello ", "from ", "zstd"]
      assert {:ok, compressed} = Compression.compress(data, "zstd")
      assert is_binary(compressed)
      assert {:ok, "hello from zstd"} = Compression.decompress(compressed, "zstd")
    end

    test "decompress returns error for corrupted data" do
      assert {:error, {:zstd_error, _}} = Compression.decompress(<<"not zstd data">>, "zstd")
    end

    test "decompress returns error for truncated zstd frame" do
      {:ok, compressed} = Compression.compress(String.duplicate("x", 100), "zstd")
      truncated = binary_part(compressed, 0, div(byte_size(compressed), 2))
      assert {:error, {:zstd_error, _}} = Compression.decompress(truncated, "zstd")
    end

    test "listed as a supported encoding" do
      assert "zstd" in Compression.supported_encodings()
      assert Compression.supported?("zstd")
    end
  end

  describe "streaming_compress_init/streaming_decompress_init for zstd" do
    test "streaming_compress_init returns not_supported for zstd" do
      assert {:error, :zstd_streaming_not_supported} =
               Compression.streaming_compress_init("zstd")
    end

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

    test "zstd streaming decompress returns empty output for truncated frame (waits for more data)" do
      {:ok, compressed} = Compression.compress(String.duplicate("x", 100), "zstd")
      truncated = binary_part(compressed, 0, div(byte_size(compressed), 2))

      # Streaming NIF treats incomplete frames as partial input, not an error
      {:ok, state} = Compression.streaming_decompress_init("zstd")
      assert {:ok, _, _state} = Compression.streaming_decompress_chunk(state, truncated)
    end
  end
end

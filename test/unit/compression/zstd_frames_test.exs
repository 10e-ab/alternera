defmodule AlterneraProxy.Compression.ZstdFramesTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias AlterneraProxy.Compression.ZstdFrames

  @magic <<0x28, 0xB5, 0x2F, 0xFD>>

  # `zstd --check` output for "checksummed zstd frame": a window descriptor,
  # no content size, one raw block and a 4-byte content checksum.
  @checksummed <<0x28, 0xB5, 0x2F, 0xFD, 0x04, 0x58, 0xB1, 0x00, 0x00, "checksummed zstd frame",
                 0xCF, 0xAC, 0x64, 0xD3>>

  describe "split/2" do
    test "hands back each frame as a segment of its own" do
      a = :ezstd.compress("hello ")
      b = :ezstd.compress("world")

      assert {:ok, [^a, ^b], scan} = ZstdFrames.split(ZstdFrames.new(), a <> b)
      assert ZstdFrames.complete?(scan)
    end

    test "no segment spans two frames, whatever size the pieces are" do
      frames = [:ezstd.compress("hello "), @checksummed, rle_frame(?z, 40), :ezstd.compress("")]
      body = Enum.join(frames)

      # The byte range each frame occupies in the concatenated segments.
      {ranges, _end} =
        Enum.map_reduce(frames, 0, fn frame, start ->
          {start..(start + byte_size(frame) - 1), start + byte_size(frame)}
        end)

      for piece <- 1..byte_size(body) do
        {segments, scan} = split_in_pieces(body, piece)

        assert Enum.join(segments) == body
        assert ZstdFrames.complete?(scan)

        Enum.reduce(segments, 0, fn segment, start ->
          last = start + byte_size(segment) - 1

          assert Enum.any?(ranges, &(start in &1 and last in &1)),
                 "#{piece}-byte pieces: segment #{start}..#{last} spans frames"

          last + 1
        end)
      end
    end

    test "drops skippable frames, including empty ones" do
      a = :ezstd.compress("hello ")
      body = skippable(0, "meta") <> a <> skippable(15, "") <> skippable(7, "x")

      for piece <- 1..byte_size(body) do
        {segments, scan} = split_in_pieces(body, piece)
        assert Enum.join(segments) == a, "#{piece}-byte pieces"
        assert ZstdFrames.complete?(scan)
      end
    end

    test "refuses bytes that start no frame" do
      a = :ezstd.compress("hello ")

      assert {:error, {:bad_frame_magic, _}} = ZstdFrames.split(ZstdFrames.new(), "garbage!")
      assert {:error, {:bad_frame_magic, 0}} = ZstdFrames.split(ZstdFrames.new(), a <> <<0::32>>)
    end

    test "refuses a frame header with the reserved bit set" do
      assert {:error, :reserved_frame_header_bit} =
               ZstdFrames.split(ZstdFrames.new(), @magic <> <<0x28>>)
    end

    test "refuses the reserved block type" do
      # Single-segment frame of content size 1, then a last block of type 3.
      assert {:error, :reserved_block_type} =
               ZstdFrames.split(ZstdFrames.new(), @magic <> <<0x20, 1, 0b111, 0, 0>>)
    end
  end

  describe "complete?/1" do
    test "is false before any input" do
      refute ZstdFrames.complete?(ZstdFrames.new())
    end

    test "is true only once the input ends on a frame boundary" do
      body = @checksummed <> rle_frame(?a, 5)

      for size <- 1..byte_size(body) do
        {:ok, _segments, scan} = ZstdFrames.split(ZstdFrames.new(), binary_part(body, 0, size))

        on_boundary? = size in [byte_size(@checksummed), byte_size(body)]

        assert ZstdFrames.complete?(scan) == on_boundary?,
               "cut to #{size} of #{byte_size(body)} B"
      end
    end
  end

  test "the hand-built fixtures are frames libzstd decodes" do
    assert decode(@checksummed) == "checksummed zstd frame"
    assert decode(rle_frame(?a, 5)) == "aaaaa"
  end

  defp decode(frame) do
    :ezstd.create_decompression_context(1024)
    |> :ezstd.decompress_streaming(frame)
    |> IO.iodata_to_binary()
  end

  # A single-segment frame holding one RLE block: `byte` repeated `count` times.
  defp rle_frame(byte, count) when count < 256 do
    block_header = count <<< 3 ||| 1 <<< 1 ||| 1
    @magic <> <<0x20, count, block_header::little-24, byte>>
  end

  defp skippable(variant, data) when variant in 0..15,
    do: <<0x184D2A50 + variant::little-32, byte_size(data)::little-32, data::binary>>

  defp split_in_pieces(body, piece) do
    body
    |> pieces(piece)
    |> Enum.reduce({[], ZstdFrames.new()}, fn chunk, {segments, scan} ->
      {:ok, new, scan} = ZstdFrames.split(scan, chunk)
      {segments ++ new, scan}
    end)
  end

  defp pieces(<<>>, _size), do: []
  defp pieces(data, size) when byte_size(data) <= size, do: [data]

  defp pieces(data, size) do
    <<chunk::binary-size(^size), rest::binary>> = data
    [chunk | pieces(rest, size)]
  end
end

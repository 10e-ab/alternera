defmodule AlterneraProxy.Compression.ZstdFrames do
  @moduledoc """
  Finds the frame boundaries of a zstd body as it arrives, without decoding
  it (RFC 8878 §3.1).

  A zstd body is one or more frames, and the ezstd NIF cannot be fed more
  than one at a time: once libzstd finishes a frame, the NIF returns without
  the input offset and the rest of that call's input is lost. It also cannot
  say whether its input stopped mid-frame. This scanner reads only the
  structure — frame magic, frame header sizes, block headers, the optional
  content checksum — so `split/2` can hand back each frame's bytes as a
  segment of its own, and `complete?/1` can say whether the input ended on a
  frame boundary.

  Skippable frames (§3.1.2) carry no content and are dropped. Four bytes
  that start neither kind of frame where a frame must start — trailing
  garbage after the last frame, or a body that is not zstd — are an error.
  Block contents are not checked here; the decoder does that.
  """

  import Bitwise

  @zstd_magic 0xFD2FB528

  # The 16 skippable-frame magic numbers are 0x184D2A50..0x184D2A5F.
  @skippable_magic_prefix 0x184D2A5

  # Stages whose bytes are parsed, and so collected in `buf` until complete.
  @header_stages [:magic, :frame_header_descriptor, :block_header, :skippable_size]

  # Header stages whose bytes belong to a zstd frame and go to the decoder.
  # `:magic` is held back until it is known to start a zstd frame.
  @decoded_header_stages [:frame_header_descriptor, :block_header]

  @typedoc "Scanner state; build it with `new/0`."
  @type t :: %{
          stage: atom(),
          need: non_neg_integer(),
          buf: binary(),
          last_block?: boolean(),
          checksum?: boolean(),
          frames: non_neg_integer()
        }

  @doc "A scanner at the start of a body."
  @spec new() :: t()
  def new, do: between_frames(0)

  @doc """
  Whether the input so far ends on a frame boundary after at least one
  frame. `false` for input that stopped mid-frame, and for no input at all.
  """
  @spec complete?(t()) :: boolean()
  def complete?(%{stage: :magic, buf: <<>>, frames: frames}), do: frames > 0
  def complete?(_scan), do: false

  @doc """
  Scans the next piece of the body.

  Returns the bytes to decode as a list of segments, one per zstd frame the
  piece touches, in order. The first may continue a frame an earlier piece
  began and the last may stop mid-frame; no segment spans two frames.
  """
  @spec split(t(), binary()) :: {:ok, [binary()], t()} | {:error, term()}
  def split(scan, data) when is_binary(data), do: scan_bytes(data, scan, [], [])

  # A payload stage with nothing left to read completes before anything
  # else, so a zero-length one completes even at the end of the input.
  defp scan_bytes(data, %{stage: stage, need: 0} = scan, done, cur)
       when stage not in @header_stages,
       do: payload_complete(data, scan, done, cur)

  defp scan_bytes(<<>>, scan, done, cur), do: {:ok, Enum.reverse(close_segment(done, cur)), scan}

  defp scan_bytes(data, %{stage: stage, need: need, buf: buf} = scan, done, cur)
       when stage in @header_stages do
    take = min(need - byte_size(buf), byte_size(data))
    <<bytes::binary-size(^take), rest::binary>> = data
    buf = buf <> bytes
    cur = if stage in @decoded_header_stages, do: [cur | bytes], else: cur

    if byte_size(buf) == need do
      header_complete(rest, buf, %{scan | buf: <<>>}, done, cur)
    else
      scan_bytes(rest, %{scan | buf: buf}, done, cur)
    end
  end

  defp scan_bytes(data, %{stage: stage, need: need} = scan, done, cur) do
    take = min(need, byte_size(data))
    <<bytes::binary-size(^take), rest::binary>> = data
    cur = if stage == :skippable_data, do: cur, else: [cur | bytes]
    scan_bytes(rest, %{scan | need: need - take}, done, cur)
  end

  defp header_complete(rest, <<magic::little-32>> = bytes, %{stage: :magic} = scan, done, cur) do
    cond do
      magic == @zstd_magic ->
        scan_bytes(rest, goto(scan, :frame_header_descriptor, 1), done, [cur | bytes])

      magic >>> 4 == @skippable_magic_prefix ->
        scan_bytes(rest, goto(scan, :skippable_size, 4), done, cur)

      true ->
        {:error, {:bad_frame_magic, magic}}
    end
  end

  defp header_complete(
         rest,
         <<fcs_flag::2, single_segment::1, _unused::1, reserved::1, checksum::1, dict_flag::2>>,
         %{stage: :frame_header_descriptor} = scan,
         done,
         cur
       ) do
    if reserved == 1 do
      {:error, :reserved_frame_header_bit}
    else
      window_descriptor = if single_segment == 1, do: 0, else: 1

      rest_of_header =
        window_descriptor + dictionary_id_size(dict_flag) +
          content_size_size(fcs_flag, single_segment)

      scan = %{goto(scan, :frame_header_rest, rest_of_header) | checksum?: checksum == 1}
      scan_bytes(rest, scan, done, cur)
    end
  end

  defp header_complete(rest, <<header::little-24>>, %{stage: :block_header} = scan, done, cur) do
    case header >>> 1 &&& 0b11 do
      3 ->
        {:error, :reserved_block_type}

      # An RLE block holds one byte, repeated `Block_Size` times on decode.
      1 ->
        scan_bytes(rest, block_body(scan, header, 1), done, cur)

      _raw_or_compressed ->
        scan_bytes(rest, block_body(scan, header, header >>> 3), done, cur)
    end
  end

  defp header_complete(rest, <<size::little-32>>, %{stage: :skippable_size} = scan, done, cur),
    do: scan_bytes(rest, goto(scan, :skippable_data, size), done, cur)

  defp payload_complete(rest, %{stage: :frame_header_rest} = scan, done, cur),
    do: scan_bytes(rest, goto(scan, :block_header, 3), done, cur)

  defp payload_complete(rest, %{stage: :block_body, last_block?: false} = scan, done, cur),
    do: scan_bytes(rest, goto(scan, :block_header, 3), done, cur)

  defp payload_complete(rest, %{stage: :block_body, checksum?: true} = scan, done, cur),
    do: scan_bytes(rest, goto(scan, :checksum, 4), done, cur)

  defp payload_complete(rest, %{stage: stage} = scan, done, cur)
       when stage in [:block_body, :checksum, :skippable_data],
       do: scan_bytes(rest, between_frames(scan.frames + 1), close_segment(done, cur), [])

  defp block_body(scan, header, size),
    do: %{goto(scan, :block_body, size) | last_block?: (header &&& 1) == 1}

  defp goto(scan, stage, need), do: %{scan | stage: stage, need: need, buf: <<>>}

  defp between_frames(frames),
    do: %{stage: :magic, need: 4, buf: <<>>, last_block?: false, checksum?: false, frames: frames}

  defp close_segment(done, cur) do
    case IO.iodata_to_binary(cur) do
      <<>> -> done
      segment -> [segment | done]
    end
  end

  defp dictionary_id_size(0), do: 0
  defp dictionary_id_size(1), do: 1
  defp dictionary_id_size(2), do: 2
  defp dictionary_id_size(3), do: 4

  # Frame_Content_Size is one byte when the flag is 0 on a single-segment
  # frame, and absent otherwise.
  defp content_size_size(0, 1), do: 1
  defp content_size_size(0, 0), do: 0
  defp content_size_size(1, _single_segment), do: 2
  defp content_size_size(2, _single_segment), do: 4
  defp content_size_size(3, _single_segment), do: 8
end

defmodule Alternera.PictureFixtures do
  @moduledoc """
  Small valid images for the picture tests: a PNG of a given size, built
  byte by byte, so a test needs no image file.
  """

  @doc "A plain red PNG of `width` × `height` pixels."
  @spec png(pos_integer(), pos_integer()) :: binary()
  def png(width, height) do
    row = <<0>> <> :binary.copy(<<200, 50, 50>>, width)
    data = :zlib.compress(:binary.copy(row, height))
    ihdr = <<width::32, height::32, 8, 2, 0, 0, 0>>

    <<0x89, "PNG", 13, 10, 26, 10>> <>
      chunk("IHDR", ihdr) <> chunk("IDAT", data) <> chunk("IEND", "")
  end

  defp chunk(type, data),
    do: <<byte_size(data)::32>> <> type <> data <> <<:erlang.crc32(type <> data)::32>>
end

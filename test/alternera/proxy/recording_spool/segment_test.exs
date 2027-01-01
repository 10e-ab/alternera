defmodule Alternera.Proxy.RecordingSpool.SegmentTest do
  use ExUnit.Case, async: true

  import Alternera.SpoolHelpers, only: [key: 0, key: 1, spool_dir: 0]

  alias Alternera.Proxy.RecordingSpool.Segment

  @tenant <<1::128>>
  @run <<9::128>>

  setup do
    dir = spool_dir()
    File.mkdir_p!(dir)
    %{path: Path.join(dir, "a.spool")}
  end

  defp write(path, frames, master \\ key()) do
    {header, segment} = Segment.new(master, @run)

    bytes =
      for {entries, n} <- Enum.with_index(frames),
          do: IO.iodata_to_binary(Segment.encode(segment, n, @tenant, length(entries), entries))

    File.write!(path, [header | bytes])
    Enum.map(bytes, &byte_size/1)
  end

  defp read(path, offset, masters \\ [key()]) do
    {:ok, device, segment} = Segment.open(path, masters)
    answer = Segment.read(device, segment, offset)
    :file.close(device)
    answer
  end

  test "what is written is read back, frame by frame", %{path: path} do
    row = %{id: <<2::128>>, at: ~U[2027-01-01 10:00:00.000001Z], body: <<0, 255>>, n: nil}
    [first, second] = write(path, [[{:rows, "t", [row]}], [:b, :c]])
    start = Segment.header_bytes()

    assert {:ok, %{tenant: @tenant, rows: 1, entries: [{:rows, "t", [^row]}]}, next} =
             read(path, start)

    assert next == start + first
    assert {:ok, %{rows: 2, entries: [:b, :c]}, last} = read(path, next)
    assert last == next + second
    assert :eof = read(path, last)

    assert {:ok, [%{tenant: @tenant, rows: 1, bytes: ^first}, %{rows: 2, bytes: ^second}]} =
             Segment.summarize(path)
  end

  test "nothing of the content is readable in the file", %{path: path} do
    write(path, [[String.duplicate("a secret ", 100)]])
    refute File.read!(path) =~ "secret"
  end

  test "a retired key still opens its files; an unknown one does not", %{path: path} do
    write(path, [[:a]], key(1))
    assert {:ok, %{entries: [:a]}, _} = read(path, Segment.header_bytes(), [key(2), key(1)])
    assert Segment.open(path, [key(2)]) == {:error, :unknown_key}
  end

  test "another file is not a segment", %{path: path} do
    File.write!(path, String.duplicate("x", 200))
    assert Segment.open(path, [key()]) == {:error, :not_a_segment}
    File.write!(path, "ALTS")
    assert Segment.open(path, [key()]) == {:error, :not_a_segment}
  end

  test "a frame cut off anywhere is torn, and is not counted", %{path: path} do
    [first, second] = write(path, [[:a], [:b]])
    whole = File.read!(path)
    next = Segment.header_bytes() + first

    for left <- [1, 31, 32, 33, second - 1] do
      File.write!(path, binary_part(whole, 0, next + left))
      assert {:torn, ^left} = read(path, next)
      assert {:ok, [%{rows: 1}]} = Segment.summarize(path)
    end
  end

  test "zeros after the last frame are a torn end", %{path: path} do
    [first] = write(path, [[:a]])
    File.write!(path, <<0::size(4096)-unit(8)>>, [:append])
    assert {:torn, 4096} = read(path, Segment.header_bytes() + first)
  end

  test "a changed byte fails the checksum and the next frame is still read", %{path: path} do
    [first, _second] = write(path, [[:a], [:b]])
    start = Segment.header_bytes()
    whole = File.read!(path)

    # In the tenant (clear, authenticated) and in the ciphertext.
    for at <- [start + 20, start + 40] do
      <<before::binary-size(^at), byte, rest::binary>> = whole
      File.write!(path, [before, Bitwise.bxor(byte, 1), rest])
      assert {:bad_frame, 1, next} = read(path, start)
      assert next == start + first
      assert {:ok, %{entries: [:b]}, _} = read(path, next)
    end
  end

  test "a length nobody wrote is damage", %{path: path} do
    write(path, [[:a]])
    start = Segment.header_bytes()
    <<before::binary-size(^start), _length::32, rest::binary>> = File.read!(path)
    File.write!(path, [before, <<0xFFFFFFFF::32>>, rest])
    assert {:error, :damaged} = read(path, start)
  end
end

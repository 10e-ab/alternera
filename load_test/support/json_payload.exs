# The large payload of the load test (spec 047): a JSON array of exactly
# the asked size, the same bytes on the mock (`/payload/:mb`) and in the
# client's uploads. Loaded via Code.require_file from load_test.exs.

defmodule LoadTest.JsonPayload do
  @moduledoc """
  A JSON array of records `{"id":n,"name":"record n","data":"xxx…"}`,
  exactly `size` bytes, built in chunks of #{64} records so neither side
  ever holds the whole of it.

  Every record but the last takes #{1024} bytes with its separator; the last
  takes what is left (between 1024 and 2047 bytes, its `]` included). So a
  record count follows from the size alone (`record_count/1`), and the
  pipeline profiles' marks can be counted against it.

  `"id":` occurs once per record and nowhere else, and `"lt":"req"` /
  `"lt":"res"` only where a pipeline profile put them, so counting either
  as the bytes stream (`counter/1`, `count/2`) needs no JSON parser.
  """

  @unit 1024
  @records_per_chunk 64
  @pad :binary.copy("x", 2 * @unit)

  @doc "How many records a payload of `size` bytes holds."
  def record_count(size) when size > @unit, do: div(size - 1, @unit)

  @doc "How many chunks `chunk/2` cuts a payload of `size` bytes into."
  def chunk_count(size), do: div(record_count(size) + @records_per_chunk - 1, @records_per_chunk)

  @doc "Chunk `index` (0-based) of a payload of `size` bytes, as one binary."
  def chunk(size, index) do
    n = record_count(size)
    first = index * @records_per_chunk + 1
    last = min(first + @records_per_chunk - 1, n)
    records = for id <- first..last, do: unit(id, n, size)
    IO.iodata_to_binary(if index == 0, do: ["[" | records], else: records)
  end

  @doc "The chunks of a payload of `size` bytes, lazily."
  def stream(size), do: Stream.map(0..(chunk_count(size) - 1), &chunk(size, &1))

  @doc "SHA-256 of a payload of `size` bytes, computed once per size."
  def sha256(size) do
    key = {__MODULE__, :sha256, size}

    case :persistent_term.get(key, nil) do
      nil ->
        hash =
          size
          |> stream()
          |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
          |> :crypto.hash_final()

        :persistent_term.put(key, hash)
        hash

      hash ->
        hash
    end
  end

  # A record and the byte after it (`,`, or `]` for the last), `@unit`
  # bytes, or the rest of the payload for the last.
  defp unit(id, n, size) do
    length = if id == n, do: size - 1 - (n - 1) * @unit, else: @unit
    tail = if id == n, do: "]", else: ","
    head = ~s({"id":#{id},"name":"record #{id}","data":")
    pad = length - byte_size(head) - byte_size(~s("})) - byte_size(tail)
    [head, binary_part(@pad, 0, pad), ~s("}), tail]
  end

  ## Counting a pattern across the chunks of a stream

  @doc "A counter of `pattern` for `count/2`."
  def counter(pattern), do: {pattern, 0, ""}

  @doc "Feeds `data` to a counter; a match cut by a chunk boundary still counts once."
  def count({pattern, n, carry}, data) do
    buffer = carry <> data
    found = length(:binary.matches(buffer, pattern))
    keep = min(byte_size(pattern) - 1, byte_size(buffer))
    rest = binary_part(buffer, byte_size(buffer) - keep, keep)
    # The carry is shorter than the pattern, so a match never lies wholly in it.
    {pattern, n + found, rest}
  end

  @doc "The count so far."
  def total({_pattern, n, _carry}), do: n
end

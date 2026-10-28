defmodule AlterneraProxy.SystemTest.BodyGen do
  @moduledoc """
  Deterministic request and response bodies of any size for the pipeline
  system tests, produced as a stream of chunks so a 100 MB body is never one
  binary in the test VM, and hashed the same way so both ends can be compared
  by SHA-256.

  The same `{bytes, seed, kind}` always gives the same bytes:

    * `:binary` — pseudo-random printable ASCII (no CR or LF), so a regex or
      a header copy never trips over control characters.
    * `:json_array` — a JSON array of records
      `{"id":N,"name":"item-N","v":"…"}` padded to exactly `bytes`.
    * `:json_object` — `{"items":[…records…]}` padded to exactly `bytes`.
    * `:json_array_wide` — as `:json_array`, with 40 000-byte values: few,
      large records (200 MB is about 5 000 of them).

  JSON bodies are exact in size: the last record's `v` absorbs the remainder.
  Bodies below the smallest valid document are refused.
  """

  @chunk 65_536
  @record_value_bytes 64
  @wide_value_bytes 40_000

  @type kind :: :binary | :json_array | :json_object | :json_array_wide

  @doc "The body as a stream of binaries, `#{@chunk}` bytes or fewer each."
  @spec stream(non_neg_integer(), integer(), kind()) :: Enumerable.t()
  def stream(bytes, seed, :binary) when is_integer(bytes) and bytes >= 0 do
    Stream.unfold({bytes, 0}, fn
      {0, _n} ->
        nil

      {left, n} ->
        size = min(left, @chunk)
        {printable(seed, n, size), {left - size, n + 1}}
    end)
  end

  def stream(bytes, seed, kind) when kind in [:json_array, :json_object, :json_array_wide] do
    {open, close} = if kind == :json_object, do: {~s({"items":[), "]}"}, else: {"[", "]"}
    value_bytes = if kind == :json_array_wide, do: @wide_value_bytes, else: @record_value_bytes
    framing = byte_size(open) + byte_size(close)
    first = record(0, seed, "")

    if bytes < framing + byte_size(first) do
      raise ArgumentError, "a #{kind} body needs at least #{framing + byte_size(first)} bytes"
    end

    Stream.concat([[open], records(bytes - framing, seed, value_bytes), [close]])
    |> rechunk()
  end

  @doc "SHA-256 of `stream/3`, computed chunk by chunk."
  @spec sha256(non_neg_integer(), integer(), kind()) :: binary()
  def sha256(bytes, seed, kind) do
    bytes
    |> stream(seed, kind)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
  end

  @doc "SHA-256 of any enumerable of binaries, or of a binary."
  @spec sha256_of(Enumerable.t() | binary()) :: binary()
  def sha256_of(body) when is_binary(body), do: :crypto.hash(:sha256, body)

  def sha256_of(chunks) do
    chunks
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
  end

  # Records separated by commas, filling exactly `budget` bytes: whole
  # records while another one fits, then one last record whose value is
  # padded or cut to land on the byte.
  defp records(budget, seed, value_bytes) do
    Stream.unfold({budget, 0}, fn
      {0, _n} ->
        nil

      {left, n} ->
        separator = if n == 0, do: "", else: ","
        full = separator <> record(n, seed, printable(seed, n, value_bytes))
        # A full record goes out only when what is left still holds the
        # smallest next one, so the last record can always be padded to fit.
        smallest_next = byte_size("," <> record(n + 1, seed, ""))

        if left - byte_size(full) >= smallest_next do
          {full, {left - byte_size(full), n + 1}}
        else
          {last_record(separator, n, seed, left), {0, n + 1}}
        end
    end)
  end

  defp last_record(separator, n, seed, left) do
    bare = separator <> record(n, seed, "")
    pad = left - byte_size(bare)

    if pad < 0 do
      raise ArgumentError, "internal: record budget underflow (#{left} bytes)"
    end

    separator <> record(n, seed, printable(seed, n, pad))
  end

  defp record(n, _seed, value),
    do: ~s({"id":#{n},"name":"item-#{n}","v":"#{value}"})

  # Printable ASCII from the seed and a counter: an AES-CTR keystream,
  # Base64-encoded. Base64 has no `"`, `\`, CR or LF, so the text is a
  # valid JSON string and header-safe as is; both steps are NIFs, which is
  # what makes 100 MB affordable.
  defp printable(_seed, _n, 0), do: ""

  defp printable(seed, n, size) do
    key = binary_part(:crypto.hash(:sha256, <<seed::64-signed>>), 0, 16)
    raw = div(size * 3, 4) + 3

    :aes_128_ctr
    |> :crypto.crypto_one_time(key, <<n::128>>, :binary.copy(<<0>>, raw), true)
    |> Base.encode64()
    |> binary_part(0, size)
  end

  # Packs small pieces into chunks of up to @chunk bytes.
  defp rechunk(stream) do
    Stream.transform(
      stream,
      fn -> [] end,
      fn piece, acc ->
        acc = [acc, piece]

        if IO.iodata_length(acc) >= @chunk,
          do: {[IO.iodata_to_binary(acc)], []},
          else: {[], acc}
      end,
      fn
        [] -> {[], []}
        acc -> {[IO.iodata_to_binary(acc)], []}
      end,
      fn _ -> :ok end
    )
  end
end

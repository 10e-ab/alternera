defmodule Alternera.Proxy.Representable do
  @moduledoc """
  Makes a recorded term storable in a `jsonb` column.

  A header value, a query parameter or a body-derived string is whatever
  bytes the peer sent. Two kinds cannot be stored: bytes that are not UTF-8
  (the JSON encoder raises on them, client-side) and NUL (PostgreSQL refuses
  it in `jsonb` with SQLSTATE 22P05). `term/1` writes each such byte as the
  four characters `\\xHH` and leaves everything else as it is, map keys
  included, so the row can be recorded and a reader sees which byte was
  there. The bytes forwarded to the upstream or the client are not touched:
  this is for the record only.

  A term JSON has no form for (a tuple, a pid, a reference, a port, a
  function) becomes the text `inspect/1` gives, for the same reason.

  The escape is for reading, not for restoring: a value that held the
  literal characters `\\xE9` reads the same as one that held the byte.

  `RecordingRetry.insert_classified/3`, which every recorder writes through,
  calls `record/1` for rows that were refused for good, so the normal path
  pays nothing.
  """

  @doc """
  `term` with every binary in it (map keys and values, list elements, at any
  depth) made valid UTF-8 without NUL, and every tuple, pid, reference, port
  and function as its `inspect/1` text. Structs, atoms and numbers are
  returned as they are; a valid binary is returned as the same binary.
  """
  @spec term(term()) :: term()
  def term(binary) when is_binary(binary) do
    if String.valid?(binary) and :binary.match(binary, <<0>>) == :nomatch,
      do: binary,
      else: escape(binary, <<>>)
  end

  def term(%_{} = struct), do: struct

  def term(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {term(key), term(value)} end)

  def term(list) when is_list(list), do: Enum.map(list, &term/1)

  # JSON has no form for these, and the encoder raises on them. What they
  # held is kept as the text `inspect/1` gives.
  def term(other)
      when is_tuple(other) or is_pid(other) or is_reference(other) or is_port(other) or
             is_function(other),
      do: other |> inspect() |> term()

  def term(other), do: other

  # `uuid[]` columns: raw 16-byte ids, which are seldom UTF-8 and are not text.
  @uuid_lists [:applied_pipeline_ids]

  @doc """
  A schemaless `insert_all` row with its map-valued and list-valued fields
  (the `jsonb` columns) passed through `term/1`. Top-level binaries are left
  alone: a `bytea` column holds any byte, and nothing here tells it from a
  text one. A list of raw uuids is left alone for the same reason: escaped, it
  would have the repaired row refused. Returns the fields that changed, or `:unchanged`.
  """
  @spec record(map()) :: {:repaired, map(), [term()]} | :unchanged
  def record(db_record) when is_map(db_record) do
    changed =
      for {field, value} <- db_record,
          field not in @uuid_lists,
          is_list(value) or (is_map(value) and not is_struct(value)),
          repaired = term(value),
          repaired != value,
          do: {field, repaired}

    case changed do
      [] -> :unchanged
      changed -> {:repaired, Map.merge(db_record, Map.new(changed)), Keyword.keys(changed)}
    end
  end

  defp escape(<<>>, acc), do: acc
  defp escape(<<0, rest::binary>>, acc), do: escape(rest, <<acc::binary, "\\x00">>)

  defp escape(<<codepoint::utf8, rest::binary>>, acc),
    do: escape(rest, <<acc::binary, codepoint::utf8>>)

  defp escape(<<byte, rest::binary>>, acc) do
    hex = byte |> Integer.to_string(16) |> String.pad_leading(2, "0")
    escape(rest, <<acc::binary, "\\x", hex::binary>>)
  end
end

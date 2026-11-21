defmodule AlterneraProxy.Plugin.JsonPath do
  @moduledoc """
  The JSON paths and literals the body plugins share (`Plugins.Transform`,
  `Plugins.Map`, `Plugin.Location`).

  A path is dot-separated keys (`user.address.city`); a leading `$.` is
  accepted and ignored, and `""` or `$` alone name the root. A segment that
  is a non-negative integer indexes an array (`items.0.price`); on an
  object the same segment is the key `"0"`.

  A literal is a setting's text read as JSON: `"42"` is a number,
  `"\\"erp\\""` a string, `"{\\"a\\": 1}"` an object. Text that is not valid
  JSON is taken as a string.

  Values are what `decode/1` returns, the same as Jason's
  `objects: :ordered_objects`:
  objects are `Jason.OrderedObject` (ordered, duplicate keys allowed), so
  the plugins keep key order and never pay for a conversion to maps.
  """

  alias Jason.OrderedObject

  @typedoc "A path split into its segments; `[]` is the root."
  @type segments :: [String.t()]

  @doc """
  Splits a path into segments. Anything that is not a string has no
  segments.

      iex> AlterneraProxy.Plugin.JsonPath.segments("$.items.0.price")
      ["items", "0", "price"]

      iex> AlterneraProxy.Plugin.JsonPath.segments("$")
      []
  """
  @spec segments(term()) :: segments()
  def segments(path) when is_binary(path) do
    case String.trim(path) do
      "$" ->
        []

      trimmed ->
        trimmed
        |> String.replace_prefix("$.", "")
        |> String.split(".", trim: true)
    end
  end

  def segments(_path), do: []

  @doc """
  Reads a setting's text as a JSON literal; text that is not valid JSON is
  the string itself. `nil` stays `nil`, any other term is returned as it is.
  """
  @spec literal(term()) :: term()
  def literal(value) when is_binary(value) do
    case decode(value) do
      {:ok, decoded} -> decoded
      {:error, _reason} -> value
    end
  end

  def literal(value), do: value

  # OTP's decoder (through `JSON.decode/3`) building the same
  # `Jason.OrderedObject` values Jason's `objects: :ordered_objects` does:
  # members are pushed newest first and reversed when the object closes.
  # Measured against Jason's ordered decode it is about 40% faster on a
  # 10 MiB nested body, even at 1 MiB, and slower (0.60 against 0.48 ms)
  # on a 100 KB nested one.
  @ordered_decoders [
    object_push: &__MODULE__.push_member/3,
    object_finish: &__MODULE__.finish_object/2
  ]

  @doc false
  def push_member(key, value, acc), do: [{key, value} | acc]

  @doc false
  def finish_object(acc, old), do: {%OrderedObject{values: :lists.reverse(acc)}, old}

  @doc """
  Decodes JSON text keeping key order and duplicate keys. An error is a
  `JSON.DecodeError` naming the byte offset and, for an unexpected byte,
  the byte.
  """
  @spec decode(binary()) :: {:ok, term()} | {:error, Exception.t()}
  def decode(text) when is_binary(text) do
    case JSON.decode(text, :ok, @ordered_decoders) do
      {value, :ok, ""} ->
        {:ok, value}

      # Text after the value: OTP's decoder hands back the rest from the
      # whitespace that ends the value, so the byte to name is the first
      # one after it.
      {_value, :ok, rest} ->
        trailing = skip_whitespace(rest)
        offset = byte_size(text) - byte_size(trailing)
        decode_error(text, offset, unexpected_byte(:binary.at(trailing, 0)))

      # OTP's decoder also reports an unpaired high surrogate escape
      # (`"\\ud800"`) as the end of the text.
      {:error, {:unexpected_end, offset}} ->
        decode_error(
          text,
          offset,
          "incomplete JSON, or a \\u escape that is an unpaired surrogate,"
        )

      {:error, {:invalid_byte, offset, byte}} ->
        decode_error(text, offset, unexpected_byte(byte))

      {:error, {:unexpected_sequence, offset, bytes}} ->
        decode_error(text, offset, "invalid escape or number #{inspect(bytes)}")
    end
  end

  defp skip_whitespace(<<c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r],
    do: skip_whitespace(rest)

  defp skip_whitespace(rest), do: rest

  defp unexpected_byte(byte) when byte in 0x21..0x7E,
    do: "unexpected byte 0x#{hex(byte)} (#{inspect(<<byte>>)})"

  defp unexpected_byte(byte), do: "unexpected byte 0x#{hex(byte)}"

  defp hex(byte), do: byte |> Integer.to_string(16) |> String.pad_leading(2, "0")

  defp decode_error(text, offset, what) do
    message = "#{what} at position #{offset}"
    {:error, %JSON.DecodeError{message: message, offset: offset, data: text}}
  end

  @doc """
  Encodes `json` as `Jason.encode/1` does, byte for byte, appending each
  key and scalar to one binary instead of building the whole text as
  iodata first. On a body of records Jason's iodata is twelve to thirteen
  times the text it becomes (a list cell and a small binary for every
  quote, comma and value), and it is all alive until the last byte is
  written; here the binary under construction is all there is, which the
  VM grows in place. Objects (`Jason.OrderedObject`, plain maps), arrays,
  and their keys are walked here; every other value is encoded by Jason,
  so a struct with a `Jason.Encoder` of its own comes out as before.
  """
  @spec encode(term()) :: {:ok, binary()} | {:error, Exception.t()}
  def encode(json) do
    {:ok, encode!(json)}
  rescue
    error in [Jason.EncodeError, Protocol.UndefinedError] -> {:error, error}
  end

  @doc "`encode/1`, raising `Jason.EncodeError` or `Protocol.UndefinedError`."
  @spec encode!(term()) :: binary()
  def encode!(json), do: write(json, <<>>)

  defp write(%OrderedObject{values: pairs}, acc), do: write_pairs(pairs, <<acc::binary, ?{>>)

  defp write(%{} = map, acc) when not is_struct(map),
    do: write_pairs(:maps.to_list(map), <<acc::binary, ?{>>)

  defp write([], acc), do: <<acc::binary, "[]">>
  defp write([first | rest], acc), do: write_items(rest, write(first, <<acc::binary, ?[>>))

  defp write(value, acc), do: <<acc::binary, scalar_text(value)::binary>>

  defp write_items([], acc), do: <<acc::binary, ?]>>
  defp write_items([item | rest], acc), do: write_items(rest, write(item, <<acc::binary, ?,>>))

  defp write_pairs([], acc), do: <<acc::binary, ?}>>
  defp write_pairs([pair | rest], acc), do: write_more_pairs(rest, write_pair(pair, acc))

  defp write_more_pairs([], acc), do: <<acc::binary, ?}>>

  defp write_more_pairs([pair | rest], acc),
    do: write_more_pairs(rest, write_pair(pair, <<acc::binary, ?,>>))

  defp write_pair({key, value}, acc) do
    key = scalar_text(key_text(key))
    write(value, <<acc::binary, key::binary, ?:>>)
  end

  @doc """
  A JSON scalar's text as `Jason.encode!/1` writes it. A string, a
  number, a boolean and nil are written by Erlang's `:json`, whose text for
  them is Jason's byte for byte (the same escapes, the same shortest float)
  in about two thirds of the time, since Jason builds its options for
  every call; anything else (a `Decimal`, a date, a struct with an encoder of its
  own) is written by Jason. Text that is not UTF-8, a character cut short
  included, raises `Jason.EncodeError`, as Jason does.
  """
  @spec scalar_text(term()) :: binary()
  def scalar_text(nil), do: "null"
  def scalar_text(true), do: "true"
  def scalar_text(false), do: "false"

  def scalar_text(value) when is_binary(value) do
    IO.iodata_to_binary(:json.encode_binary(value))
  catch
    # Jason's own error for text that is not UTF-8, which callers rescue.
    :error, {:invalid_byte, byte} ->
      raise Jason.EncodeError,
            "invalid byte 0x#{Integer.to_string(byte, 16)} in #{inspect(value)}"

    # Text cut inside a character (a body cut at a size limit).
    :error, reason when reason == :unexpected_end or elem(reason, 0) == :unexpected_sequence ->
      raise Jason.EncodeError, "incomplete UTF-8 sequence in #{inspect(value)}"
  end

  def scalar_text(value) when is_integer(value), do: Integer.to_string(value)
  def scalar_text(value) when is_float(value), do: IO.iodata_to_binary(:json.encode(value))
  def scalar_text(value), do: IO.iodata_to_binary(Jason.encode_to_iodata!(value))

  # Jason's own key rule: a string as it is, an atom by its name, anything
  # else through `String.Chars`.
  defp key_text(key) when is_binary(key), do: key
  defp key_text(key) when is_atom(key), do: Atom.to_string(key)
  defp key_text(key), do: String.Chars.to_string(key)

  @doc """
  The value at `segments` under `json`: `{:ok, value}`, or `:error` when a
  key or an index along the path does not exist. The first occurrence of a
  key that appears twice is read.
  """
  @spec fetch(term(), segments()) :: {:ok, term()} | :error
  def fetch(json, []), do: {:ok, json}

  def fetch(%OrderedObject{values: values}, [key | rest]) do
    case List.keyfind(values, key, 0) do
      {_key, value} -> fetch(value, rest)
      nil -> :error
    end
  end

  def fetch(list, [segment | rest]) when is_list(list) do
    case index(segment, list) do
      {:ok, i} -> fetch(Enum.at(list, i), rest)
      :error -> :error
    end
  end

  # A plain map (a head's headers as a variable holds them) is walked by key.
  def fetch(%{} = map, [key | rest]) when not is_struct(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> fetch(value, rest)
      :error -> :error
    end
  end

  def fetch(_scalar, _segments), do: :error

  @doc """
  The value at `segments` inside a variable's value (`Plugin.Location`'s
  `vars` with a path, a `${var.name.path}` template): as `fetch/2`, except
  that text is read as JSON first, as a body path reads the body, so a
  variable holding JSON as text can be walked. Text that is not JSON has
  nothing inside it.
  """
  @spec dig(term(), segments()) :: {:ok, term()} | :error
  def dig(value, []), do: {:ok, value}

  def dig(text, segments) when is_binary(text) do
    case decode(text) do
      {:ok, json} -> fetch(json, segments)
      {:error, _reason} -> :error
    end
  end

  def dig(value, segments), do: fetch(value, segments)

  @doc """
  Sets the value at `segments` under `json`: `{:ok, json}`, or
  `{:error, reason}`. A missing or null key on the way gets an object to
  set into; a key holding any other value is walked into as it is, so a
  string or a number in the way is an error instead of being replaced, as
  is an array index that does not exist. A key that is there is replaced
  where it stands (the first occurrence of a duplicate), a new one is
  appended, so key order is kept. The root (`[]`) cannot be set.
  """
  @spec put(term(), segments(), term()) :: {:ok, term()} | {:error, String.t()}
  def put(_json, [], _value), do: {:error, "no field"}

  def put(%OrderedObject{} = object, [key], value), do: {:ok, put_key(object, key, value)}

  def put(%OrderedObject{} = object, [key | rest], value) do
    child =
      case fetch(object, [key]) do
        {:ok, nil} -> %OrderedObject{values: []}
        {:ok, nested} -> nested
        :error -> %OrderedObject{values: []}
      end

    with {:ok, child} <- put(child, rest, value), do: {:ok, put_key(object, key, child)}
  end

  # A plain map (a head's headers as a variable holds them) is set by key;
  # a missing or null key on the way gets a plain map to set into.
  def put(%{} = map, [key], value) when not is_struct(map), do: {:ok, Map.put(map, key, value)}

  def put(%{} = map, [key | rest], value) when not is_struct(map) do
    child =
      case Map.get(map, key) do
        nil -> %{}
        nested -> nested
      end

    with {:ok, child} <- put(child, rest, value), do: {:ok, Map.put(map, key, child)}
  end

  def put(list, [segment | rest], value) when is_list(list) do
    case index(segment, list) do
      {:ok, i} when rest == [] ->
        {:ok, List.replace_at(list, i, value)}

      {:ok, i} ->
        with {:ok, child} <- put(Enum.at(list, i), rest, value),
             do: {:ok, List.replace_at(list, i, child)}

      :error ->
        {:error, "no array element #{segment}"}
    end
  end

  def put(_scalar, [segment | _rest], _value),
    do: {:error, "#{segment} is not inside an object or array"}

  # Replaces the key where it stands, or appends it.
  defp put_key(%OrderedObject{values: values} = object, key, value) do
    if List.keymember?(values, key, 0),
      do: %{object | values: List.keyreplace(values, key, 0, {key, value})},
      else: %{object | values: values ++ [{key, value}]}
  end

  @doc """
  The list position a segment names in `list`: `{:ok, index}` for an
  integer within it, `:error` otherwise.
  """
  @spec index(String.t(), list()) :: {:ok, non_neg_integer()} | :error
  def index(segment, list) do
    case Integer.parse(segment) do
      {i, ""} when i >= 0 and i < length(list) -> {:ok, i}
      _ -> :error
    end
  end
end

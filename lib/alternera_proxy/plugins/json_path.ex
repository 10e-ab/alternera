defmodule AlterneraProxy.Plugins.JsonPath do
  @moduledoc """
  The JSON paths and literals the body plugins share (`Plugins.Transform`,
  `Plugins.Map`, `Plugins.Location`).

  A path is dot-separated keys (`user.address.city`); a leading `$.` is
  accepted and ignored, and `""` or `$` alone name the root. A segment that
  is a non-negative integer indexes an array (`items.0.price`); on an
  object the same segment is the key `"0"`.

  A literal is a setting's text read as JSON: `"42"` is a number,
  `"\\"erp\\""` a string, `"{\\"a\\": 1}"` an object. Text that is not valid
  JSON is taken as a string.

  Values are what `Jason.decode(text, objects: :ordered_objects)` returns:
  objects are `Jason.OrderedObject` (ordered, duplicate keys allowed), so
  the plugins keep key order and never pay for a conversion to maps.
  """

  alias Jason.OrderedObject

  @typedoc "A path split into its segments; `[]` is the root."
  @type segments :: [String.t()]

  @doc """
  Splits a path into segments. Anything that is not a string has no
  segments.

      iex> AlterneraProxy.Plugins.JsonPath.segments("$.items.0.price")
      ["items", "0", "price"]

      iex> AlterneraProxy.Plugins.JsonPath.segments("$")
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

  @doc "Decodes JSON text keeping key order and duplicate keys."
  @spec decode(binary()) :: {:ok, term()} | {:error, Jason.DecodeError.t()}
  def decode(text), do: Jason.decode(text, objects: :ordered_objects)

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
  The value at `segments` inside a variable's value (`Plugins.Location`'s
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

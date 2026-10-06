defmodule ReactiveProxy.Plugins.JsonPath do
  @moduledoc """
  The JSON paths and literals the body plugins share (`Plugins.Transform`,
  `Plugins.Map`).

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

      iex> ReactiveProxy.Plugins.JsonPath.segments("$.items.0.price")
      ["items", "0", "price"]

      iex> ReactiveProxy.Plugins.JsonPath.segments("$")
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

  def fetch(_scalar, _segments), do: :error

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

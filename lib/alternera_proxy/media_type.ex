defmodule AlterneraProxy.MediaType do
  @moduledoc """
  What kind of body a `Content-Type` or an `Accept` media range names, for
  the places that pick a body format: JSON (`application/json`,
  `text/json`, any `+json` type), XML (`application/xml`, `text/xml`, any
  `+xml` type) or neither.
  """

  @doc "The media type without its parameters (`Plugin.MediaType.essence/1`)."
  defdelegate essence(value), to: AlterneraProxy.Plugin.MediaType

  @doc "`:json`, `:xml` or nil for a media type (`Plugin.MediaType.kind/1`)."
  defdelegate kind(value), to: AlterneraProxy.Plugin.MediaType

  @doc "The plain media type of a kind (`Plugin.MediaType.base_type/1`)."
  defdelegate base_type(kind), to: AlterneraProxy.Plugin.MediaType

  @doc """
  Whether an `Accept` media range (an essence, `accepted/1`) takes the
  media type `essence`: the same type, `type/*` of its type, or `*/*`.
  """
  @spec matches?(String.t(), String.t() | nil) :: boolean()
  def matches?("*/*", _essence), do: true
  def matches?(_range, nil), do: false

  def matches?(range, essence) do
    case String.split(range, "/", parts: 2) do
      [type, "*"] -> String.starts_with?(essence, type <> "/")
      _exact -> range == essence
    end
  end

  @doc """
  The media ranges of an `Accept` header, most preferred first: by `q`
  (1 when absent), ties in the order written; a range with `q=0` (not
  acceptable) is left out. Each is its essence.
  """
  @spec accepted(String.t() | nil) :: [String.t()]
  def accepted(nil), do: []

  def accepted(header) when is_binary(header) do
    header
    |> String.split(",")
    |> Enum.with_index()
    |> Enum.flat_map(fn {range, index} ->
      [type | params] = String.split(range, ";")

      case {String.trim(type), quality(params)} do
        {"", _q} -> []
        {_type, q} when q <= 0 -> []
        {type, q} -> [{-q, index, String.downcase(type)}]
      end
    end)
    |> Enum.sort()
    |> Enum.map(fn {_q, _index, type} -> type end)
  end

  defp quality(params) do
    Enum.find_value(params, 1.0, fn param ->
      case param |> String.trim() |> String.downcase() do
        "q=" <> value -> parse_q(value)
        _other -> nil
      end
    end)
  end

  defp parse_q(value) do
    case Float.parse(value) do
      {q, ""} -> q
      _not_a_number -> 1.0
    end
  end
end

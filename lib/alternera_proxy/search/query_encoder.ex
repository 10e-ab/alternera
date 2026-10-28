defmodule AlterneraProxy.Search.QueryEncoder do
  @moduledoc """
  Encodes and decodes advanced search query structures for URL parameters.

  Uses abbreviated keys to reduce URL size while maintaining readability.
  """

  @doc """
  Encodes a query structure to a URL-safe Base64 string using abbreviated keys.

  ## Examples

      iex> query = %{"combinator" => "and", "conditions" => [], "groups" => [], "not" => false}
      iex> encoded = QueryEncoder.encode(query)
      iex> String.contains?(encoded, "=")
      false
  """
  def encode(query_structure) do
    query_structure
    |> to_short_keys()
    |> Jason.encode!()
    |> Base.url_encode64()
  end

  @doc """
  Decodes a Base64-encoded query string back to a query structure with full keys.

  ## Examples

      iex> query = %{"combinator" => "and", "conditions" => [], "groups" => [], "not" => false}
      iex> encoded = QueryEncoder.encode(query)
      iex> {:ok, decoded} = QueryEncoder.decode(encoded)
      iex> decoded == query
      true
  """
  def decode(encoded) do
    with {:ok, json} <- Base.url_decode64(encoded),
         {:ok, query} <- Jason.decode(json) do
      {:ok, to_long_keys(query)}
    else
      _ -> {:error, :invalid_query}
    end
  end

  # Convert full keys to abbreviated keys
  defp to_short_keys(map) when is_map(map) do
    map
    |> Enum.map(fn {k, v} -> {short_key(k), to_short_keys(v)} end)
    |> Enum.into(%{})
  end

  defp to_short_keys(list) when is_list(list) do
    Enum.map(list, &to_short_keys/1)
  end

  defp to_short_keys(value), do: value

  # Convert abbreviated keys to full keys
  defp to_long_keys(map) when is_map(map) do
    map
    |> Enum.map(fn {k, v} -> {long_key(k), to_long_keys(v)} end)
    |> Enum.into(%{})
  end

  defp to_long_keys(list) when is_list(list) do
    Enum.map(list, &to_long_keys/1)
  end

  defp to_long_keys(value), do: value

  # Key abbreviation mappings
  defp short_key("combinator"), do: "comb"
  defp short_key("conditions"), do: "cond"
  defp short_key("groups"), do: "g"
  defp short_key("not"), do: "n"
  defp short_key("field"), do: "f"
  defp short_key("operator"), do: "o"
  defp short_key("value"), do: "v"
  # Pass through unknown keys
  defp short_key(key), do: key

  # Key expansion mappings
  defp long_key("comb"), do: "combinator"
  defp long_key("cond"), do: "conditions"
  defp long_key("g"), do: "groups"
  defp long_key("n"), do: "not"
  defp long_key("f"), do: "field"
  defp long_key("o"), do: "operator"
  defp long_key("v"), do: "value"
  # Pass through unknown keys
  defp long_key(key), do: key
end

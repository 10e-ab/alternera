defmodule AlterneraProxy.Testing.AuthHeaderWriter do
  @moduledoc """
  Writes an `Authorization` header value while preserving the original
  header-name casing byte-for-byte (025 FR-017 / FR-022).

  Standing project rule: never manipulate header-name casing. When an
  `Authorization` header already exists (under any casing), only its *value* is
  replaced — the existing key is left exactly as-is. When absent, a canonical
  `"Authorization"` header is added. No other header is ever re-cased.

  Two input shapes are supported:

    * a header **map** (used by probe execution), and
    * a **tuple list** `[{key, value}]` (used by replay).

  For both variants, if multiple `Authorization` entries exist (under
  different casings in a map, or as duplicate tuples in a list), exactly one
  survives with the new value and the rest are dropped — a stale credential
  must never ride along beside the fresh token.
  """

  @default_key "Authorization"

  @doc """
  The header value for a token under a profile's prefix: `"<prefix> <token>"`,
  or the bare token when the prefix is empty.
  """
  @spec header_value(String.t() | nil, String.t()) :: String.t()
  def header_value("", token), do: token
  def header_value(nil, token), do: "Bearer " <> token
  def header_value(prefix, token), do: prefix <> " " <> token

  @spec put_authorization(map(), String.t()) :: map()
  @spec put_authorization([{String.t(), String.t()}], String.t()) ::
          [{String.t(), String.t()}]
  def put_authorization(headers, value) when is_map(headers) do
    case Enum.find(headers, fn {key, _value} -> authorization_key?(key) end) do
      {existing_key, _value} ->
        # A map can legally hold the header under several casings
        # ("Authorization" and "authorization" are distinct keys); drop them
        # all so only the fresh credential goes out.
        headers
        |> Map.reject(fn {key, _value} -> authorization_key?(key) end)
        |> Map.put(existing_key, value)

      nil ->
        Map.put(headers, @default_key, value)
    end
  end

  def put_authorization(headers, value) when is_list(headers) do
    {reversed, replaced?} =
      Enum.reduce(headers, {[], false}, fn {key, val}, {acc, replaced?} ->
        cond do
          authorization_key?(key) and not replaced? ->
            # First Authorization entry: swap the value, keep the original key.
            {[{key, value} | acc], true}

          authorization_key?(key) ->
            # Duplicate Authorization entry: drop it.
            {acc, replaced?}

          true ->
            {[{key, val} | acc], replaced?}
        end
      end)

    headers = Enum.reverse(reversed)
    if replaced?, do: headers, else: headers ++ [{@default_key, value}]
  end

  defp authorization_key?(key) when is_binary(key),
    do: String.downcase(key) == "authorization"

  defp authorization_key?(_key), do: false
end

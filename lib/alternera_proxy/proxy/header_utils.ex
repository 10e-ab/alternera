defmodule AlterneraProxy.Proxy.HeaderUtils do
  @moduledoc """
  Shared utilities for working with HTTP headers.
  Provides case-insensitive header lookups for both map and list formats.
  """

  @doc """
  Looks up a header value by name, case-insensitively.

  Supports headers stored as maps (`%{"Content-Type" => "text/html"}`)
  or keyword/tuple lists (`[{"Content-Type", "text/html"}]`).

  Returns the string value if found, or `nil` if not found or headers is `nil`.
  """
  @spec get_header_case_insensitive(map() | list() | nil, String.t()) :: String.t() | nil
  def get_header_case_insensitive(nil, _name), do: nil

  def get_header_case_insensitive(headers, name) when is_map(headers) or is_list(headers) do
    downcased = String.downcase(name)

    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == downcased, do: to_string(v)
    end)
  end

  def get_header_case_insensitive(_headers, _name), do: nil

  @doc """
  Writes `value` under `name`, reusing the casing of an existing entry.

  Headers are stored with their original casing, so a plain `Map.put/3` with a
  canonical name adds a second entry when the map already carries the header
  spelled differently. This replaces in place instead, and falls back to `name`
  when the header is absent.

  A map that already holds the header under several spellings — the state a
  plain `Map.put/3` used to create — comes back holding it once, under the first
  spelling. Leaving the others would keep a stale value that a replay then sends
  alongside the new one.
  """
  @spec put_header_case_insensitive(map() | nil, String.t(), String.t()) :: map()
  def put_header_case_insensitive(nil, name, value), do: %{name => value}

  def put_header_case_insensitive(headers, name, value) when is_map(headers) do
    downcased = String.downcase(name)

    existing =
      for {key, _value} <- headers, String.downcase(to_string(key)) == downcased, do: key

    headers
    |> Map.drop(existing)
    |> Map.put(List.first(existing) || name, value)
  end
end

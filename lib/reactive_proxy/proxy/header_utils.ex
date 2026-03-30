defmodule ReactiveProxy.Proxy.HeaderUtils do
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

  def get_header_case_insensitive(headers, name) when is_map(headers) do
    downcased = String.downcase(name)

    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == downcased, do: to_string(v)
    end)
  end

  def get_header_case_insensitive(headers, name) when is_list(headers) do
    downcased = String.downcase(name)

    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == downcased, do: to_string(v)
    end)
  end
end

defmodule ReactiveProxy.SSL.HostnameMatcher do
  @moduledoc """
  Hostname pattern matching with wildcard support.

  Supports exact hostname matching and wildcard patterns:
  - Exact: "api.example.com" matches only "api.example.com"
  - Wildcard: "*.example.com" matches "api.example.com", "www.example.com", etc.
  - Does not match subdomains: "*.example.com" does NOT match "foo.api.example.com"
  """

  @doc """
  Check if a hostname matches any pattern in the list.

  ## Examples

      iex> HostnameMatcher.matches?("api.example.com", ["api.example.com"])
      true

      iex> HostnameMatcher.matches?("api.example.com", ["*.example.com"])
      true

      iex> HostnameMatcher.matches?("foo.api.example.com", ["*.example.com"])
      false

      iex> HostnameMatcher.matches?("example.com", ["*.example.com"])
      false

      iex> HostnameMatcher.matches?("api.example.com", ["*.other.com"])
      false

  """
  @spec matches?(String.t(), [String.t()]) :: boolean()
  def matches?(hostname, patterns) when is_binary(hostname) and is_list(patterns) do
    Enum.any?(patterns, fn pattern -> matches_pattern?(hostname, pattern) end)
  end

  @doc """
  Check if a hostname matches a single pattern.

  ## Examples

      iex> HostnameMatcher.matches_pattern?("api.example.com", "api.example.com")
      true

      iex> HostnameMatcher.matches_pattern?("api.example.com", "*.example.com")
      true

      iex> HostnameMatcher.matches_pattern?("foo.api.example.com", "*.example.com")
      false

  """
  @spec matches_pattern?(String.t(), String.t()) :: boolean()
  def matches_pattern?(hostname, pattern) when is_binary(hostname) and is_binary(pattern) do
    cond do
      # Exact match
      hostname == pattern ->
        true

      # Wildcard pattern: *.example.com
      String.starts_with?(pattern, "*.") ->
        wildcard_match?(hostname, pattern)

      # No match
      true ->
        false
    end
  end

  # Match hostname against wildcard pattern
  defp wildcard_match?(hostname, "*." <> domain_suffix) do
    # Split hostname into parts
    hostname_parts = String.split(hostname, ".")
    suffix_parts = String.split(domain_suffix, ".")

    # Wildcard can only replace ONE subdomain level
    # hostname must have exactly one more part than the suffix
    cond do
      # Not enough parts (e.g., "example.com" vs "*.example.com")
      length(hostname_parts) != length(suffix_parts) + 1 ->
        false

      # Domain suffix must match
      true ->
        # Drop the first part (wildcard replacement) and compare the rest
        hostname_suffix = Enum.drop(hostname_parts, 1)
        hostname_suffix == suffix_parts
    end
  end
end

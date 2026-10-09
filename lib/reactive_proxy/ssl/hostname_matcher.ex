defmodule ReactiveProxy.SSL.HostnameMatcher do
  @moduledoc """
  Host matching for the TLS skip-verification list and upstream
  client-certificate host patterns, on `ReactiveProxy.HostPattern`.

  Two of `HostPattern`'s tiers apply here:

    * Exact: `"api.example.com"` matches only `api.example.com`.
    * Suffix: `"*.example.com"` matches every host below `example.com` at
      any depth (`api.example.com`, `foo.api.example.com`), never
      `example.com` itself.

  Both sides are compared case-insensitively and without a trailing dot.
  An entry of any other shape (`*`, a glob such as `api.*.com`, a
  `^regex`, or text that does not parse) matches nothing; it is logged
  with a warning.
  """

  require Logger

  alias ReactiveProxy.HostPattern

  @tiers [:exact, :suffix]

  @doc """
  Check if a hostname matches any pattern in the list.

  ## Examples

      iex> HostnameMatcher.matches?("api.example.com", ["api.example.com"])
      true

      iex> HostnameMatcher.matches?("api.example.com", ["*.example.com"])
      true

      iex> HostnameMatcher.matches?("foo.api.example.com", ["*.example.com"])
      true

      iex> HostnameMatcher.matches?("API.Example.COM", ["*.example.com"])
      true

      iex> HostnameMatcher.matches?("example.com", ["*.example.com"])
      false

      iex> HostnameMatcher.matches?("api.example.com", ["*.other.com"])
      false

  """
  @spec matches?(String.t(), [String.t()]) :: boolean()
  def matches?(hostname, patterns) when is_binary(hostname) and is_list(patterns) do
    case HostPattern.split_host(hostname) do
      {nil, _port} -> false
      {host, _port} -> Enum.any?(patterns, &matches_normalized?(host, &1))
    end
  end

  @doc """
  Check if a hostname matches a single pattern.

  ## Examples

      iex> HostnameMatcher.matches_pattern?("api.example.com", "api.example.com")
      true

      iex> HostnameMatcher.matches_pattern?("api.example.com", "*.example.com")
      true

      iex> HostnameMatcher.matches_pattern?("foo.api.example.com", "*.example.com")
      true

      iex> HostnameMatcher.matches_pattern?("example.com", "*.example.com")
      false

  """
  @spec matches_pattern?(String.t(), String.t()) :: boolean()
  def matches_pattern?(hostname, pattern) when is_binary(hostname) and is_binary(pattern) do
    case HostPattern.split_host(hostname) do
      {nil, _port} -> false
      {host, _port} -> matches_normalized?(host, pattern)
    end
  end

  @doc """
  The parsed form of `pattern` when it is an exact or suffix pattern,
  `:error` (logged) otherwise. `ClientIdentityStore` parses its entries
  once with this at refresh time.
  """
  @spec parse(String.t()) :: {:ok, HostPattern.parsed()} | :error
  def parse(pattern) when is_binary(pattern) do
    with {:ok, parsed} <- HostPattern.parse(pattern),
         true <- HostPattern.tier(parsed) in @tiers do
      {:ok, parsed}
    else
      {:error, reason} ->
        Logger.warning(
          "[HostnameMatcher] host pattern #{inspect(pattern)} does not parse (#{reason}); " <>
            "it matches nothing"
        )

        :error

      false ->
        Logger.warning(
          "[HostnameMatcher] host pattern #{inspect(pattern)} is neither an exact host " <>
            "nor a *.suffix; it matches nothing"
        )

        :error
    end
  end

  # The skip list and client-cert patterns carry no port, so the request
  # port is not passed: a pattern written with one never matches here.
  defp matches_normalized?(host, pattern) do
    case parse(pattern) do
      {:ok, parsed} -> HostPattern.match_normalized?(parsed, host, nil)
      :error -> false
    end
  end
end

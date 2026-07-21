defmodule ReactiveProxy.ReverseProxy.SiteCache.Matcher do
  @moduledoc """
  Pure hostname → vhost-entry matcher for the reverse proxy
  (specs/026-reverse-proxy-support/research.md R4, data-model.md §2).

  Matching semantics mirror `ReactiveProxy.Testing.AuthHostMatcher`:

    * inputs are normalized (lowercase, trailing dot stripped);
      `nil`/`""` never match;
    * an exact hostname match always beats any wildcard;
    * a wildcard `*.suffix` matches any host ending in `"." <> suffix` —
      one OR MORE leading labels — but never the apex `suffix` itself,
      and only on a label boundary (`notacme.example` does not match
      `*.acme.example`);
    * among matching wildcards the longest suffix (most specific) wins,
      independent of list order.

  Kept free of ETS/GenServer concerns so it is trivially unit-testable;
  `ReactiveProxy.ReverseProxy.SiteCache.match/1` applies the same
  algorithm against the live `:reverse_proxy_vhosts` table.
  """

  @typedoc "Vhost entry as stored in the cache (opaque to the matcher)."
  @type entry :: map()

  @doc """
  Normalizes a raw SNI/Host hostname: charlists become binaries, the
  result is lowercased and trailing dots are stripped. Returns `nil` for
  `nil`/empty/non-hostname input.
  """
  @spec normalize(String.t() | charlist() | nil) :: String.t() | nil
  def normalize(nil), do: nil

  def normalize(hostname) when is_list(hostname) do
    normalize(List.to_string(hostname))
  rescue
    ArgumentError -> nil
  end

  def normalize(hostname) when is_binary(hostname) do
    case hostname |> String.downcase() |> String.trim_trailing(".") do
      "" -> nil
      normalized -> normalized
    end
  end

  def normalize(_other), do: nil

  @doc """
  Matches `hostname` against `exact_map` (`%{normalized_hostname => entry}`)
  and `wildcards` (`[{suffix, entry}]`, suffix pre-normalized with the
  leading `"*."` already stripped). Returns `{:ok, entry}` or `:no_match`.
  """
  @spec match(String.t() | charlist() | nil, %{String.t() => entry()}, [{String.t(), entry()}]) ::
          {:ok, entry()} | :no_match
  def match(hostname, exact_map, wildcards) do
    case normalize(hostname) do
      nil ->
        :no_match

      host ->
        case Map.fetch(exact_map, host) do
          {:ok, entry} -> {:ok, entry}
          :error -> wildcard_match(host, wildcards)
        end
    end
  end

  defp wildcard_match(host, wildcards) do
    wildcards
    |> Enum.filter(fn {suffix, _entry} -> String.ends_with?(host, "." <> suffix) end)
    |> Enum.max_by(fn {suffix, _entry} -> byte_size(suffix) end, fn -> nil end)
    |> case do
      nil -> :no_match
      {_suffix, entry} -> {:ok, entry}
    end
  end
end

defmodule AlterneraProxy.Testing.TestHost do
  @moduledoc """
  The host a mock or spy answers for, as a `AlterneraProxy.HostPattern` text.

  A test's `host_pattern` column says it directly (`nil` = any host). A test
  written before the column existed, or by an API client that still sends
  a `host` or `url` condition, carries its host in its conditions instead;
  `derived_pattern/1` reads it from there by the rule the backfill
  migration (`BackfillTestHostPattern`) applied, so the matcher's host index
  bounds such a test exactly as it bounds a migrated one:

    1. the first enabled `host` condition whose operator is `equals` and
       whose value parses to an exact host, or whose operator is `wildcard`
       (`matches`) and whose value parses to an exact, `*.suffix` or pattern
       host, or whose operator is `regex` and whose value is a `^` regular
       expression: that pattern;
    2. else the first enabled `url` condition whose operator is `equals` or
       `equals_without_query`, or `starts_with` with a pattern that has a
       path after its host (`https://api.example.com/` — without the `/`,
       `https://api.example.com` is also a prefix of
       `https://api.example.com.evil/`): the host of its URL, with its port
       when that is not the scheme's default (`HostPattern.exact_for_url/1`,
       the rule a test made from an exchange is seeded by). The condition
       pins that port, so naming it is never narrower;
    3. else `nil` (any host).

  A negated condition, or one carrying a `{{VARIABLE}}`, is never read.
  Conditions are ANDed, so any one of them that names a host bounds the
  test; the derived pattern is never narrower than what the conditions
  accept (a regex is read case-insensitively, a url host downcased), which
  is what makes it safe to skip a test whose derived pattern does not match.
  """

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Matching
  alias AlterneraProxy.Matching.Conditions
  alias AlterneraProxy.Pipelines

  @url_operators ["equals", "equals_without_query", "starts_with"]
  @variable_fields ["value", "pattern"]

  @doc """
  The pattern the host index files `test` under: its `host_pattern` when
  set, else `derived_pattern/1` of its conditions.
  """
  @spec index_pattern(map()) :: String.t() | nil
  def index_pattern(test) do
    case field(test, :host_pattern) do
      pattern when is_binary(pattern) and pattern != "" -> pattern
      _ -> derived_pattern(field(test, :conditions))
    end
  end

  @doc """
  The host pattern a test's conditions pin it to, or `nil` when they admit
  any host. See the moduledoc for the rule. `conditions` is a list or an
  index-keyed map, as stored.
  """
  @spec derived_pattern(term()) :: String.t() | nil
  def derived_pattern(conditions) do
    readable =
      conditions
      |> ordered()
      |> Matching.conditions()
      |> Enum.reject(&(Pipelines.Matcher.negated?(&1) or carries_variable?(&1)))

    Enum.find_value(readable, &host_condition_pattern/1) ||
      Enum.find_value(readable, &url_condition_host/1)
  end

  # An index-keyed map ("0", "1", … or "cond_0", …) in key order, so "the
  # first" condition is the first one the editor shows.
  defp ordered(conditions) when is_map(conditions) do
    conditions
    |> Enum.sort_by(fn {key, _condition} -> sort_key(key) end)
    |> Enum.map(fn {_key, condition} -> condition end)
  end

  defp ordered(conditions), do: conditions

  defp sort_key(key) do
    text = to_string(key)

    case Regex.run(~r/(\d+)$/, text) do
      [_, digits] -> {0, String.to_integer(digits), text}
      nil -> {1, 0, text}
    end
  end

  defp carries_variable?(condition) do
    Enum.any?(@variable_fields, fn key ->
      case Map.get(condition, key) do
        value when is_binary(value) -> String.contains?(value, "{{")
        _ -> false
      end
    end)
  end

  defp operator(condition, type) do
    operator = Map.get(condition, "operator") || Map.get(condition, "comparison") || "equals"
    Conditions.canonical_operator(type, operator)
  end

  defp host_condition_pattern(%{"type" => "host"} = condition) do
    value = condition |> Conditions.host_pattern() |> String.trim()

    with {:ok, parsed} <- HostPattern.parse(value),
         true <- liftable?(operator(condition, "host"), HostPattern.tier(parsed)) do
      HostPattern.to_string(parsed)
    else
      _ -> nil
    end
  end

  defp host_condition_pattern(_condition), do: nil

  # `equals` compares normalised hosts, so only an exact host reads the
  # same. `wildcard` is `HostPattern.match?/3` for every tier but `:any`.
  # A `regex` reads as the pattern tier only when it starts with `^`: an
  # unanchored regex such as `example` parses as the exact host `example`
  # but matches `api.example.com`.
  defp liftable?("equals", :exact), do: true
  defp liftable?("wildcard", tier) when tier in [:exact, :suffix, :pattern], do: true
  defp liftable?("regex", :pattern), do: true
  defp liftable?(_operator, _tier), do: false

  defp url_condition_host(%{"type" => "url"} = condition) do
    pattern =
      case Map.get(condition, "pattern") || Map.get(condition, "value") do
        value when is_binary(value) -> String.trim(value)
        _ -> ""
      end

    operator = operator(condition, "url")

    with true <- operator in @url_operators,
         %URI{host: host} = uri when is_binary(host) and host != "" <- URI.parse(pattern),
         true <- operator != "starts_with" or has_path?(uri),
         text when is_binary(text) <- HostPattern.exact_for_url(pattern),
         {:ok, {:exact, _host, _port} = parsed} <- HostPattern.parse(text) do
      HostPattern.to_string(parsed)
    else
      _ -> nil
    end
  end

  defp url_condition_host(_condition), do: nil

  defp has_path?(%URI{path: path}), do: is_binary(path) and String.starts_with?(path, "/")

  defp field(test, key) when is_map(test) do
    case Map.fetch(test, key) do
      {:ok, value} -> value
      :error -> Map.get(test, Atom.to_string(key))
    end
  end
end

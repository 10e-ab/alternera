defmodule Alternera.HostPattern.Index do
  @moduledoc """
  A lookup structure over many host patterns, each carrying a value (a
  pipeline, a profile, a site row). A plain term: adopters keep it in their
  own cache entry.

  `lookup/3` answers most specific first: the exact host, then `*.suffix`
  entries walking the host's suffixes longest first (dropping one leading
  label at a time, never the apex — `Proxy.SiteCache`'s walk), then
  every pattern-tier entry that matches, in insertion order, then the
  any-host entries. Within one exact host or one suffix, values keep their
  insertion order.

  Exact and suffix entries are keyed maps, so their cost does not grow with
  the number of entries; only the pattern tier is a scan. `pattern_tier?/1`
  tells an adopter whether a per-host answer depended on that scan, which
  is the only case worth caching.

  Ports: every entry keeps the port its pattern named (`nil` for any). An
  entry with a port answers only that request port, never an unknown one.
  """

  require Logger

  alias Alternera.HostPattern

  @type value :: term()
  @type port_number :: pos_integer() | nil
  @type t :: %{
          exact: %{String.t() => [{port_number(), value()}]},
          suffix: %{String.t() => [{port_number(), value()}]},
          patterns: [{Regex.t(), port_number(), value()}],
          any: [value()]
        }

  @doc """
  Builds an index from `{pattern, value}` pairs, the pattern as text (or
  `nil`) or already parsed. An entry whose pattern does not parse is
  skipped with a warning naming it.
  """
  @spec build([{String.t() | nil | HostPattern.parsed(), value()}]) :: t()
  def build(entries) when is_list(entries) do
    empty = %{exact: %{}, suffix: %{}, patterns: [], any: []}

    entries
    |> Enum.reduce(empty, &add_entry/2)
    |> finish()
  end

  defp add_entry({pattern, value}, index) do
    case parsed(pattern) do
      {:ok, parsed} ->
        put(index, parsed, value)

      {:error, reason} ->
        Logger.warning(
          "HostPattern.Index skipped entry #{inspect(pattern)} " <>
            "(value #{inspect(value, limit: 5)}): #{reason}"
        )

        index
    end
  end

  defp parsed(pattern) when is_binary(pattern) or is_nil(pattern), do: HostPattern.parse(pattern)

  defp parsed(pattern) do
    case HostPattern.validate(pattern) do
      :ok -> {:ok, pattern}
      {:error, reason} -> {:error, reason}
    end
  end

  # Lists are built reversed and turned round once in `finish/1`.
  defp put(index, :any, value), do: %{index | any: [value | index.any]}

  defp put(index, {:exact, host, port}, value),
    do: %{index | exact: Map.update(index.exact, host, [{port, value}], &[{port, value} | &1])}

  defp put(index, {:suffix, suffix, port}, value),
    do: %{
      index
      | suffix: Map.update(index.suffix, suffix, [{port, value}], &[{port, value} | &1])
    }

  defp put(index, {:pattern, regex, port}, value),
    do: %{index | patterns: [{regex, port, value} | index.patterns]}

  defp finish(index) do
    %{
      exact: Map.new(index.exact, fn {key, values} -> {key, Enum.reverse(values)} end),
      suffix: Map.new(index.suffix, fn {key, values} -> {key, Enum.reverse(values)} end),
      patterns: Enum.reverse(index.patterns),
      any: Enum.reverse(index.any)
    }
  end

  @doc """
  The values whose pattern matches `host` (with request `port`, `nil` when
  unknown), most specific first. A port carried in `host` is used when
  `port` is `nil`. A `nil` or empty host gets only the any-host values.
  """
  @spec lookup(t(), String.t() | charlist() | nil, port_number()) :: [value()]
  def lookup(index, host, port \\ nil) do
    case HostPattern.split_host(host) do
      {nil, _} ->
        index.any

      {host, host_port} ->
        port = port || host_port

        port_filter(Map.get(index.exact, host, []), port) ++
          suffix_values(index.suffix, host, port) ++
          pattern_values(index.patterns, host, port) ++
          index.any
    end
  end

  @doc """
  Whether any entry could match `host`, ignoring ports: an exact or suffix
  hit, any any-host entry, or a matching pattern-tier entry.
  """
  @spec any_for?(t(), String.t() | charlist() | nil) :: boolean()
  def any_for?(%{any: [_ | _]}, _host), do: true

  def any_for?(index, host) do
    case HostPattern.normalize(host) do
      nil ->
        false

      host ->
        Map.has_key?(index.exact, host) or suffix_hit?(index.suffix, host) or
          Enum.any?(index.patterns, fn {regex, _port, _value} ->
            HostPattern.match_normalized?({:pattern, regex, nil}, host, nil)
          end)
    end
  end

  @doc """
  Whether the index has pattern-tier entries, i.e. whether `any_for?/2` and
  `lookup/3` scan regexes. An adopter caches a per-host answer only then;
  without them both are map lookups.
  """
  @spec pattern_tier?(t()) :: boolean()
  def pattern_tier?(%{patterns: patterns}), do: patterns != []

  @doc "Whether the index has no entries at all."
  @spec empty?(t()) :: boolean()
  def empty?(index),
    do: index.exact == %{} and index.suffix == %{} and index.patterns == [] and index.any == []

  defp port_filter(entries, port) do
    for {entry_port, value} <- entries, entry_port == nil or entry_port == port, do: value
  end

  defp suffix_values(suffixes, _host, _port) when suffixes == %{}, do: []

  defp suffix_values(suffixes, host, port) do
    host
    |> parent_suffixes()
    |> Enum.flat_map(fn suffix -> port_filter(Map.get(suffixes, suffix, []), port) end)
  end

  defp suffix_hit?(suffixes, _host) when suffixes == %{}, do: false

  defp suffix_hit?(suffixes, host),
    do: host |> parent_suffixes() |> Enum.any?(&Map.has_key?(suffixes, &1))

  # "a.b.ms.com" → ["b.ms.com", "ms.com", "com"]: longest first, never the
  # host itself (a suffix entry never matches its apex).
  #
  # A host longer than a DNS name can be has no suffixes: each one is hashed
  # for its lookup, which is quadratic in a client-chosen name made of dots.
  defp parent_suffixes(host) when byte_size(host) > 254, do: []

  defp parent_suffixes(host) do
    case :binary.split(host, ".") do
      [_single] -> []
      [_first, rest] -> [rest | parent_suffixes(rest)]
    end
  end

  defp pattern_values(patterns, host, port) do
    for {regex, entry_port, value} <- patterns,
        HostPattern.match_normalized?({:pattern, regex, entry_port}, host, port),
        do: value
  end
end

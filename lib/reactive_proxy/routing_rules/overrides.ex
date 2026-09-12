defmodule ReactiveProxy.RoutingRules.Overrides do
  @moduledoc """
  Per-rule configuration overrides: the three keys a routing rule may carry
  in its free-form `metadata` map that replace a tenant setting for the
  requests the rule matches.

  | key                   | values                                         | replaces                                  |
  |-----------------------|------------------------------------------------|-------------------------------------------|
  | `retry_policy`        | `disabled`, `safe`, `idempotent`, `all_methods` | the tenant's `retry_policy`               |
  | `timeout_ms`          | integer, 1000..600000                          | the tenant's `read_timeout_ms`            |
  | `protocol_preference` | `http1`, `http2`                               | the tenant's `outbound_protocol_preference` |

  This module is the single parser. The rule editor, the JSON:API and MCP
  writes (through `Changes.ValidateOverrides`), the importer, the compiled
  and the interpreted evaluators and the two forwarders all go through it,
  so a value is read the same way everywhere.

  The first reader of these keys (2025-10) used a different vocabulary:
  `safe_methods`/`none` for the retry policy and `http2_only`,
  `http2_preferred`, `http1_only` for the protocol. Rules saved then may
  still carry those strings, so `parse/1` maps them onto today's values;
  anything it cannot map is reported rather than guessed at, and `effective/1`
  never applies a value that did not parse.

  Applying overrides is gated on the `:rule_overrides` licence feature. The
  gate sits in `effective/1`, the one place the evaluators hand the merged
  set to the forwarders, so overrides saved while licensed, or written by an
  import or API call, stay inert on an installation without the feature.
  """

  require Logger

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Proxy.Streaming.RetryPolicy

  @feature :rule_overrides

  # Stored key -> parsed key. Kept as an explicit table so the atoms exist
  # at compile time and no `String.to_existing_atom/1` is needed on read.
  @key_atoms %{
    "retry_policy" => :retry_policy,
    "timeout_ms" => :timeout_ms,
    "protocol_preference" => :protocol_preference
  }
  # Editor order; also the order invalid entries are reported in.
  @keys ~w(retry_policy timeout_ms protocol_preference)

  # Today's values are `RetryPolicy`'s own list, so the policies a rule may
  # name and the policies the forwarder honours cannot drift apart.
  @retry_policies Map.merge(
                    Map.new(RetryPolicy.policies(), &{Atom.to_string(&1), &1}),
                    # 2025-10 vocabulary.
                    %{"none" => :disabled, "safe_methods" => :safe}
                  )

  @protocols %{
    "http1" => :http1,
    "http2" => :http2,
    # 2025-10 vocabulary, plus the two aliases the editor once wrote.
    "http1_only" => :http1,
    "http2_only" => :http2,
    "http2_preferred" => :http2,
    "prefer_http2" => :http2
  }

  # "Use tenant default" spellings that mean "no override" rather than a value.
  @no_override ["", "auto", "default", "tenant_default"]

  @timeout_min 1_000
  @timeout_max 600_000

  @typedoc "Parsed overrides. Absent key = use the tenant setting."
  @type t :: %{
          optional(:retry_policy) => :disabled | :safe | :idempotent | :all_methods,
          optional(:timeout_ms) => pos_integer(),
          optional(:protocol_preference) => :http1 | :http2
        }

  @typedoc "An override key whose value could not be read: `{key, raw_value}`."
  @type invalid :: {String.t(), term()}

  @doc "The licence feature that gates applying overrides."
  @spec feature() :: atom()
  def feature, do: @feature

  @doc "The metadata keys this module owns, as stored (strings)."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc "Bounds of `timeout_ms`, inclusive."
  @spec timeout_bounds() :: {pos_integer(), pos_integer()}
  def timeout_bounds, do: {@timeout_min, @timeout_max}

  @doc "Whether this installation may apply overrides."
  @spec licensed?() :: boolean()
  def licensed?, do: Licensing.feature_enabled?(@feature)

  @doc """
  Reads the override keys out of a rule's metadata map.

  Keys may be strings or atoms (JSONB rows, the editor and the compiler
  inventory use strings; an MCP or API caller may send atoms). Returns the
  parsed overrides and the list of keys whose value could not be read.
  An empty or "use tenant default" value is neither an override nor
  invalid.
  """
  @spec parse(map() | nil) :: {t(), [invalid()]}
  def parse(nil), do: {%{}, []}

  def parse(metadata) when is_map(metadata) do
    Enum.reduce(@keys, {%{}, []}, fn key, {overrides, invalid} ->
      case fetch_key(metadata, key) do
        :absent ->
          {overrides, invalid}

        {:ok, raw} ->
          case parse_value(key, raw) do
            :none -> {overrides, invalid}
            {:ok, value} -> {Map.put(overrides, Map.fetch!(@key_atoms, key), value), invalid}
            :error -> {overrides, invalid ++ [{key, raw}]}
          end
      end
    end)
  end

  def parse(_other), do: {%{}, []}

  @doc """
  Rewrites the override keys of `metadata` into their canonical stored form
  (today's vocabulary, `timeout_ms` as an integer, "no override" spellings
  removed) and leaves every other key untouched. `{:error, invalid}` when a
  value cannot be read; nothing is dropped silently.
  """
  @spec normalize_metadata(map() | nil) :: {:ok, map()} | {:error, [invalid()]}
  def normalize_metadata(nil), do: {:ok, %{}}

  def normalize_metadata(metadata) when is_map(metadata) do
    case parse(metadata) do
      {overrides, []} ->
        canonical =
          Map.new(overrides, fn
            {:timeout_ms, ms} -> {"timeout_ms", ms}
            {key, atom} -> {Atom.to_string(key), Atom.to_string(atom)}
          end)

        {:ok, Map.merge(strip(metadata), canonical)}

      {_overrides, invalid} ->
        {:error, invalid}
    end
  end

  @doc "True when `metadata` carries at least one override value (valid or not)."
  @spec present?(map() | nil) :: boolean()
  def present?(metadata) do
    case parse(metadata) do
      {overrides, invalid} -> overrides != %{} or invalid != []
    end
  end

  @doc "`metadata` without any override key, under either key spelling."
  @spec strip(map() | nil) :: map()
  def strip(metadata), do: reject_keys(metadata, @keys)

  @doc """
  `metadata` without the override keys whose value cannot be read; readable
  ones and every other key stay. What a surface that cannot ask the user
  (the importer, the gated editor's hidden inputs) keeps.
  """
  @spec strip_invalid(map() | nil) :: map()
  def strip_invalid(metadata) do
    {_overrides, invalid} = parse(metadata)
    reject_keys(metadata, Enum.map(invalid, fn {key, _raw} -> key end))
  end

  # `metadata` without the named override keys, under either key spelling;
  # `nil` (a rule without metadata) is an empty map.
  defp reject_keys(nil, _keys), do: %{}

  defp reject_keys(metadata, keys) when is_map(metadata) do
    Map.reject(metadata, fn {k, _v} -> key_name(k) in keys end)
  end

  @doc """
  The overrides one evaluated rule contributes. A rule out of the compiled
  module or the engine's rule cache carries them pre-parsed under
  `:overrides`; anything else (a `RoutingRule` struct, a test fixture, a
  module compiled before overrides existed) is parsed from its metadata.
  A compiled module from before this field returns `metadata: %{}`, so its
  rules contribute nothing until the tenant recompiles.
  """
  @spec of_rule(map()) :: t()
  def of_rule(rule) when is_map(rule) do
    case Map.get(rule, :overrides) do
      %{} = overrides -> overrides
      _ -> rule |> Map.get(:metadata) |> parse() |> elem(0)
    end
  end

  @doc """
  Merges the overrides of the rules that matched, in the order they
  matched: for each key the first rule that sets it wins. With `continue`
  off the list has one element and this is the identity.
  """
  @spec merge([t()]) :: t()
  def merge(overrides_list) when is_list(overrides_list) do
    Enum.reduce(overrides_list, %{}, fn overrides, acc ->
      Map.merge(overrides, acc)
    end)
  end

  @doc """
  The override set a request runs under: the merge of the applied rules'
  overrides when the `:rule_overrides` feature is enabled, `%{}` otherwise.
  The licence check runs only when some rule actually carries an override,
  so a request that matches none costs nothing here.
  """
  @spec effective([map()]) :: t()
  def effective(applied_rules) when is_list(applied_rules) do
    merged = applied_rules |> Enum.map(&of_rule/1) |> merge()

    cond do
      merged == %{} ->
        merged

      licensed?() ->
        merged

      true ->
        Logger.debug(
          "Routing-rule configuration overrides #{inspect(merged)} not applied: " <>
            "the #{@feature} feature is not enabled"
        )

        %{}
    end
  end

  @doc """
  Per applied rule, in match order, `{carried, contributed}`: the rule's
  own override set and the part of it the request takes. The second is
  `merge/1`'s first-match rule seen from the rule's side: a key an earlier
  rule already set is not credited to a later rule, even when the later
  rule repeats the same value. The contributions merge to what `merge/1`
  gives for the carried sets. What the rule-execution rows record; each
  rule is parsed once.
  """
  @spec contributions([map()]) :: [{t(), t()}]
  def contributions(applied_rules) when is_list(applied_rules) do
    {pairs, _claimed} =
      Enum.map_reduce(applied_rules, %{}, fn rule, claimed ->
        carried = of_rule(rule)
        contributed = Map.drop(carried, Map.keys(claimed))
        {{carried, contributed}, Map.merge(claimed, contributed)}
      end)

    pairs
  end

  @doc "Human-readable rendering of one invalid entry, for logs and badges."
  @spec describe_invalid(invalid()) :: String.t()
  def describe_invalid({key, raw}), do: "#{key}=#{inspect(raw)}"

  # -- internals ---------------------------------------------------------------

  defp fetch_key(metadata, key) do
    atom_key = Map.fetch!(@key_atoms, key)

    cond do
      Map.has_key?(metadata, key) -> {:ok, Map.get(metadata, key)}
      Map.has_key?(metadata, atom_key) -> {:ok, Map.get(metadata, atom_key)}
      true -> :absent
    end
  end

  defp key_name(key) when is_atom(key), do: Atom.to_string(key)
  defp key_name(key) when is_binary(key), do: key
  defp key_name(_), do: nil

  defp parse_value(_key, nil), do: :none

  defp parse_value(key, raw) when is_atom(raw) and key != "timeout_ms",
    do: parse_value(key, Atom.to_string(raw))

  defp parse_value("retry_policy", raw) when is_binary(raw), do: lookup(@retry_policies, raw)
  defp parse_value("protocol_preference", raw) when is_binary(raw), do: lookup(@protocols, raw)

  defp parse_value("timeout_ms", raw) when is_integer(raw) do
    if raw >= @timeout_min and raw <= @timeout_max, do: {:ok, raw}, else: :error
  end

  # The same "use the tenant default" spellings as the two lookup keys.
  defp parse_value("timeout_ms", raw) when is_binary(raw) do
    normalized = raw |> String.trim() |> String.downcase()

    if normalized in @no_override do
      :none
    else
      case Integer.parse(normalized) do
        {ms, ""} -> parse_value("timeout_ms", ms)
        _ -> :error
      end
    end
  end

  defp parse_value(_key, _raw), do: :error

  defp lookup(table, raw) do
    normalized = raw |> String.trim() |> String.downcase()

    cond do
      normalized in @no_override -> :none
      Map.has_key?(table, normalized) -> {:ok, Map.fetch!(table, normalized)}
      true -> :error
    end
  end
end

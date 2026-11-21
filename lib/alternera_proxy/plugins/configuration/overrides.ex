defmodule AlterneraProxy.Plugins.Configuration.Overrides do
  @moduledoc """
  Reads the settings of a Configuration step: the seventeen keys that
  replace or add to a tenant or reverse-site setting for the requests the
  step's pipeline matches.

  | key                   | values                                         | replaces                                  |
  |-----------------------|------------------------------------------------|-------------------------------------------|
  | `retry_policy`        | `disabled`, `safe`, `idempotent`, `all_methods` | the tenant's `retry_policy`               |
  | `timeout_ms`          | integer, 1000..600000                          | the tenant's `read_timeout_ms`            |
  | `protocol_preference` | `http1`, `http2`                               | the tenant's `outbound_protocol_preference` |
  | `spool_threshold_bytes` | integer, 65536..1073741824                   | the tenant's `spool_threshold_bytes`      |
  | `large_body_recording` | `file`, `truncate`                            | the tenant's `save_large_payload_to_file_domains` |
  | `record_exchange`     | boolean                                        | whether the exchange is recorded           |
  | `record_execution`    | boolean                                        | the compiled set's `record_execution` option |
  | `response_decompression` | boolean                                     | the tenant's `enable_response_decompression` |
  | `send_server_timing`  | boolean                                        | the reverse site's `send_server_timing`    |
  | `pipeline_calls_send_traceparent` | boolean                            | the tenant's `pipeline_calls_send_traceparent` |
  | `redact_headers`      | list of names                                  | added to the tenant's `redact_headers`     |
  | `redact_query_params` | list of names                                  | added to the tenant's `redact_query_params` |
  | `redact_request_body` | list of regexes                                | added to the tenant's `redact_body_patterns`, request body only |
  | `redact_response_body` | list of regexes                               | added to the tenant's `redact_body_patterns`, response body only |
  | `error_detail`        | `none`, `pipeline`, `full`                     | the tenant's `pipeline_error_detail`       |
  | `request_body_index`  | `always`, `off` (`auto` is no override)        | when the request body's JSON index is built |
  | `response_body_index` | `always`, `off` (`auto` is no override)        | when the response body's JSON index is built |

  A boolean reads `true`/`false` and the strings `true`, `false`, `on`,
  `off`, `yes`, `no` in any case. A list reads a list of strings or one
  string; entries are trimmed and blank ones dropped, and an empty list
  is no override. Every entry of a body-pattern list must compile as a
  regex; the first that does not makes the key unreadable, with the
  compiler's reason. The lists add to the tenant's even when the tenant's
  redaction is off (`DataRedactor.Scope`), and are unioned across
  pipelines (`Pipelines.Runner.merge_directives/1`).

  `large_body_recording` decides how the exchange records a body over the
  inline threshold: `file` keeps it in full in the body storage directory
  (as a host on the tenant's list would), `truncate` keeps only its first
  inline-threshold bytes (as any other host would). It parses to the
  overflow strategy `BodyStorage.overflow_strategy_for/3` returns.

  `request_body_index` and `response_body_index` say when the runner
  builds a body's JSON index (`Plugin.JsonDoc`), which every later body
  path read of the exchange shares: unset (`auto`), at the first read
  that needs one; `always`, before the first body step of the side,
  whether a step reads the body or not; `off`, never kept, each read on
  its own. Across pipelines the stronger value wins, `always` over `off`
  (`Pipelines.Runner.merge_directives/1`).

  `error_detail` replaces the tenant's `pipeline_error_detail` for the
  answer a failed exchange sends (`Pipelines.ErrorAnswer`): `none`,
  `pipeline` or `full`, lower or higher than the tenant's, since the
  tenant's is a default and not a cap. The runner stamps it on the error
  of a step that fails after it ran (`Pipelines.Runner`'s
  `with_error_detail/2`).

  This module is the single parser: `Plugins.Configuration.init/1` (every
  write, the interpreted cache and the compiler) and the step editor read
  values through it, so a value is read the same way everywhere.

  The first reader of these keys (2025-10) used a different vocabulary:
  `safe_methods`/`none` for the retry policy and `http2_only`,
  `http2_preferred`, `http1_only` for the protocol. Values saved then may
  still carry those strings, so `parse/1` maps them onto today's values;
  anything it cannot map is reported rather than guessed at.

  Applying the values is gated on the licence feature `feature/0`, which
  each of their schema fields names: without it `Plugins.Configuration.call/3`
  passes on only the other plugins' settings.
  """

  alias AlterneraProxy.Proxy.Streaming.RetryPolicy
  alias AlterneraProxy.Settings.Defaults

  @feature :configuration_plugin

  # Stored key -> parsed key. Kept as an explicit table so the atoms exist
  # at compile time and no `String.to_existing_atom/1` is needed on read.
  @key_atoms %{
    "retry_policy" => :retry_policy,
    "timeout_ms" => :timeout_ms,
    "protocol_preference" => :protocol_preference,
    "spool_threshold_bytes" => :spool_threshold_bytes,
    "large_body_recording" => :large_body_recording,
    "record_exchange" => :record_exchange,
    "record_execution" => :record_execution,
    "response_decompression" => :response_decompression,
    "send_server_timing" => :send_server_timing,
    "pipeline_calls_send_traceparent" => :pipeline_calls_send_traceparent,
    "redact_headers" => :redact_headers,
    "redact_query_params" => :redact_query_params,
    "redact_request_body" => :redact_request_body,
    "redact_response_body" => :redact_response_body,
    "error_detail" => :error_detail,
    "request_body_index" => :request_body_index,
    "response_body_index" => :response_body_index
  }
  # Editor order; also the order invalid entries are reported in.
  @keys ~w(retry_policy timeout_ms protocol_preference spool_threshold_bytes
    large_body_recording record_exchange record_execution response_decompression
    send_server_timing pipeline_calls_send_traceparent redact_headers
    redact_query_params redact_request_body redact_response_body error_detail
    request_body_index response_body_index)

  @boolean_keys ~w(record_exchange record_execution response_decompression send_server_timing
    pipeline_calls_send_traceparent)
  @boolean_values %{"true" => true, "false" => false}
  @boolean_aliases %{"on" => true, "yes" => true, "off" => false, "no" => false}
  @booleans Map.merge(@boolean_values, @boolean_aliases)

  # Lists of names, and lists of regexes that must compile.
  @name_list_keys ~w(redact_headers redact_query_params)
  @pattern_list_keys ~w(redact_request_body redact_response_body)
  @list_keys @name_list_keys ++ @pattern_list_keys

  # The integer keys and their inclusive bounds. The spool threshold's
  # are the tenant setting's (`Settings.Defaults`).
  @integer_bounds %{
    "timeout_ms" => {1_000, 600_000},
    "spool_threshold_bytes" =>
      {Defaults.spool_threshold_min_bytes(), Defaults.spool_threshold_max_bytes()}
  }

  # Today's values are `RetryPolicy`'s own list, so the policies a step may
  # name and the policies the forwarder honours cannot drift apart.
  @retry_values Map.new(RetryPolicy.policies(), &{Atom.to_string(&1), &1})
  # 2025-10 vocabulary.
  @retry_legacy %{"none" => :disabled, "safe_methods" => :safe}
  @retry_policies Map.merge(@retry_values, @retry_legacy)

  @protocol_values %{"http1" => :http1, "http2" => :http2}
  # 2025-10 vocabulary, plus the two aliases the editor once wrote.
  @protocol_legacy %{
    "http1_only" => :http1,
    "http2_only" => :http2,
    "http2_preferred" => :http2,
    "prefer_http2" => :http2
  }
  @protocols Map.merge(@protocol_values, @protocol_legacy)

  # The error answer's detail levels (`Pipelines.ErrorAnswer.levels/0`,
  # spelled out so the plugin needs nothing of the pipelines at compile
  # time; `overrides_test.exs` holds the two lists together).
  @error_detail_values %{"none" => :none, "pipeline" => :pipeline, "full" => :full}

  # `auto`, the default, is one of the "use the default" spellings.
  @index_values %{"always" => :always, "off" => :off}
  @index_keys ~w(request_body_index response_body_index)

  # Stored value -> `BodyStorage` overflow strategy.
  @recording_values %{"file" => :spill_to_file, "truncate" => :truncate}

  # "Use tenant default" spellings that mean "no override" rather than a value.
  @no_override ["", "auto", "default", "tenant_default"]

  @typedoc "Parsed overrides. Absent key = use the tenant setting."
  @type t :: %{
          optional(:retry_policy) => :disabled | :safe | :idempotent | :all_methods,
          optional(:timeout_ms) => pos_integer(),
          optional(:protocol_preference) => :http1 | :http2,
          optional(:spool_threshold_bytes) => pos_integer(),
          optional(:large_body_recording) => :spill_to_file | :truncate,
          optional(:record_exchange) => boolean(),
          optional(:record_execution) => boolean(),
          optional(:response_decompression) => boolean(),
          optional(:send_server_timing) => boolean(),
          optional(:pipeline_calls_send_traceparent) => boolean(),
          optional(:redact_headers) => [String.t()],
          optional(:redact_query_params) => [String.t()],
          optional(:redact_request_body) => [String.t()],
          optional(:redact_response_body) => [String.t()],
          optional(:error_detail) => :none | :pipeline | :full,
          optional(:request_body_index) => :always | :off,
          optional(:response_body_index) => :always | :off
        }

  @typedoc """
  An override key whose value could not be read: `{key, raw_value}`, or
  `{key, raw_value, reason}` when there is more to say (a regex's compile
  error).
  """
  @type invalid :: {String.t(), term()} | {String.t(), term(), String.t()}

  @doc "The licence feature that gates the Configuration step's proxy keys."
  @spec feature() :: atom()
  def feature, do: @feature

  @doc "The settings keys this module owns, as stored (strings)."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc """
  Today's values of an enumerated key (`retry_policy`,
  `protocol_preference`, `large_body_recording`, `error_detail` and the
  booleans), in the
  order `RetryPolicy` and the editor list them.
  """
  @spec values(String.t()) :: [String.t()]
  def values(key) when key in @boolean_keys, do: ["true", "false"]
  def values("retry_policy"), do: Enum.map(RetryPolicy.policies(), &Atom.to_string/1)
  def values("protocol_preference"), do: @protocol_values |> Map.keys() |> Enum.sort()
  def values("large_body_recording"), do: ["file", "truncate"]
  def values("error_detail"), do: ["none", "pipeline", "full"]
  def values(key) when key in @index_keys, do: ["always", "off"]

  @doc """
  The older spellings an enumerated key still reads, each to today's value
  it stands for.
  """
  @spec aliases(String.t()) :: %{String.t() => String.t()}
  def aliases("retry_policy"), do: Map.new(@retry_legacy, fn {k, v} -> {k, Atom.to_string(v)} end)

  def aliases("protocol_preference"),
    do: Map.new(@protocol_legacy, fn {k, v} -> {k, Atom.to_string(v)} end)

  def aliases("large_body_recording"), do: %{}
  def aliases("error_detail"), do: %{}
  def aliases(key) when key in @index_keys, do: %{}

  def aliases(key) when key in @boolean_keys,
    do: Map.new(@boolean_aliases, fn {k, v} -> {k, Atom.to_string(v)} end)

  @doc """
  A parsed value as the step stores it: the inverse of `parse/1` for
  `large_body_recording`, whose parsed value is a `BodyStorage` strategy;
  a list is itself; every other value is its own spelling.
  """
  @spec stored(atom(), term()) :: String.t() | [String.t()]
  def stored(:large_body_recording, value) do
    Enum.find_value(@recording_values, fn {stored, strategy} -> strategy == value && stored end)
  end

  def stored(_key, value) when is_list(value), do: value
  def stored(_key, value), do: to_string(value)

  @doc "The spellings that mean \"use the tenant setting\" rather than a value."
  @spec no_override() :: [String.t()]
  def no_override, do: @no_override

  @doc "Bounds of `timeout_ms`, inclusive."
  @spec timeout_bounds() :: {pos_integer(), pos_integer()}
  def timeout_bounds, do: Map.fetch!(@integer_bounds, "timeout_ms")

  @doc "Bounds of `spool_threshold_bytes`, inclusive."
  @spec spool_threshold_bounds() :: {pos_integer(), pos_integer()}
  def spool_threshold_bounds, do: Map.fetch!(@integer_bounds, "spool_threshold_bytes")

  @doc """
  Reads the keys out of a Configuration step's settings.

  Keys may be strings or atoms (JSONB rows and the editor use strings; an
  MCP or API caller may send atoms). Returns the parsed overrides and the
  list of keys whose value could not be read. An empty or "use tenant
  default" value is neither an override nor invalid.
  """
  @spec parse(map() | nil) :: {t(), [invalid()]}
  def parse(nil), do: {%{}, []}

  def parse(settings) when is_map(settings) do
    Enum.reduce(@keys, {%{}, []}, fn key, {overrides, invalid} ->
      case fetch_key(settings, key) do
        :absent ->
          {overrides, invalid}

        {:ok, raw} ->
          case parse_value(key, raw) do
            :none -> {overrides, invalid}
            {:ok, value} -> {Map.put(overrides, Map.fetch!(@key_atoms, key), value), invalid}
            :error -> {overrides, invalid ++ [{key, raw}]}
            {:error, reason} -> {overrides, invalid ++ [{key, raw, reason}]}
          end
      end
    end)
  end

  def parse(_other), do: {%{}, []}

  @doc "Human-readable rendering of one invalid entry, for logs and badges."
  @spec describe_invalid(invalid()) :: String.t()
  def describe_invalid({key, raw}), do: "#{key}=#{inspect(raw)}"
  def describe_invalid({key, _raw, reason}), do: "#{key}=#{reason}"

  # -- internals ---------------------------------------------------------------

  defp fetch_key(settings, key) do
    atom_key = Map.fetch!(@key_atoms, key)

    cond do
      Map.has_key?(settings, key) -> {:ok, Map.get(settings, key)}
      Map.has_key?(settings, atom_key) -> {:ok, Map.get(settings, atom_key)}
      true -> :absent
    end
  end

  defp parse_value(_key, nil), do: :none

  defp parse_value(key, raw) when key in @boolean_keys and is_boolean(raw), do: {:ok, raw}

  defp parse_value(key, raw) when key in @boolean_keys and is_binary(raw),
    do: lookup(@booleans, raw)

  defp parse_value(key, raw) when key in @list_keys and is_binary(raw) do
    if normalize(raw) in @no_override, do: :none, else: parse_value(key, [raw])
  end

  defp parse_value(key, raw) when key in @list_keys and is_list(raw) do
    if Enum.all?(raw, &is_binary/1) do
      case raw |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) do
        [] -> :none
        entries when key in @pattern_list_keys -> compile_all(entries)
        entries -> {:ok, entries}
      end
    else
      :error
    end
  end

  defp parse_value(key, raw)
       when is_atom(raw) and not is_map_key(@integer_bounds, key) and key not in @list_keys,
       do: parse_value(key, Atom.to_string(raw))

  defp parse_value("retry_policy", raw) when is_binary(raw), do: lookup(@retry_policies, raw)
  defp parse_value("protocol_preference", raw) when is_binary(raw), do: lookup(@protocols, raw)

  defp parse_value("large_body_recording", raw) when is_binary(raw),
    do: lookup(@recording_values, raw)

  defp parse_value("error_detail", raw) when is_binary(raw), do: lookup(@error_detail_values, raw)

  defp parse_value(key, raw) when key in @index_keys and is_binary(raw),
    do: lookup(@index_values, raw)

  defp parse_value(key, raw) when is_map_key(@integer_bounds, key) and is_integer(raw) do
    {min, max} = Map.fetch!(@integer_bounds, key)
    if raw >= min and raw <= max, do: {:ok, raw}, else: :error
  end

  # The same "use the tenant default" spellings as the two lookup keys.
  defp parse_value(key, raw) when is_map_key(@integer_bounds, key) and is_binary(raw) do
    normalized = raw |> String.trim() |> String.downcase()

    if normalized in @no_override do
      :none
    else
      case Integer.parse(normalized) do
        {number, ""} -> parse_value(key, number)
        _ -> :error
      end
    end
  end

  defp parse_value(_key, _raw), do: :error

  # Every pattern must compile; the first that does not is named with the
  # compiler's reason. The patterns stay strings: the compiled pipeline
  # embeds the directives as literals, which a compiled regex cannot be.
  defp compile_all(patterns) do
    Enum.reduce_while(patterns, {:ok, patterns}, fn pattern, ok ->
      case Regex.compile(pattern) do
        {:ok, _regex} ->
          {:cont, ok}

        {:error, {message, position}} ->
          {:halt, {:error, "#{inspect(pattern)} (#{message} at position #{position})"}}
      end
    end)
  end

  defp normalize(raw), do: raw |> String.trim() |> String.downcase()

  defp lookup(table, raw) do
    normalized = normalize(raw)

    cond do
      normalized in @no_override -> :none
      Map.has_key?(table, normalized) -> {:ok, Map.fetch!(table, normalized)}
      true -> :error
    end
  end
end

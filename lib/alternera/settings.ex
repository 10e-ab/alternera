defmodule Alternera.Settings do
  @moduledoc """
  Public API for accessing proxy settings.

  This module provides a clean interface for retrieving settings values
  with IDE autocomplete support and compile-time typo detection.

  Settings are cached in memory by the internal SettingsCache GenServer.

  ## Examples

      # Get full settings map
      settings = Settings.get_settings(tenant_id)

      # Get specific fields (preferred - type-safe with IDE support)
      mask_headers = Settings.get_mask_headers(tenant_id)
      timezone = Settings.get_recording_mode(tenant_id)

      # Access default constants
      mask_value = Settings.default_mask_value()

  """

  alias Alternera.Accounts.Tenant
  alias Alternera.HostPattern
  alias Alternera.Settings.Defaults
  alias Alternera.SettingsCache

  # Delegate cache operations to internal SettingsCache GenServer
  defdelegate get_settings(tenant_id \\ nil), to: Alternera.SettingsCache
  defdelegate get_ignored_hosts(tenant_id \\ nil), to: Alternera.SettingsCache
  defdelegate get_recording_mode(tenant_id \\ nil), to: Alternera.SettingsCache
  defdelegate get_recorded_hosts(tenant_id \\ nil), to: Alternera.SettingsCache
  defdelegate get_active_certificate_id(tenant_id), to: Alternera.SettingsCache
  defdelegate refresh(), to: Alternera.SettingsCache
  defdelegate refresh_sync(), to: Alternera.SettingsCache
  defdelegate update_tenant_settings(tenant_id, tenant), to: Alternera.SettingsCache

  # Constants - Default values
  @default_boolean false
  @default_empty_list []

  # Public API - Default value accessors

  @doc "The value used to mask sensitive data in the UI"
  def default_mask_value, do: Defaults.mask_value()

  # Public API - Type-safe field accessors
  # These provide IDE autocomplete and compile-time error detection

  @doc """
  Get mask_headers list for a tenant.
  Returns list of header names to mask in the UI.
  """
  def get_mask_headers(tenant_id \\ nil) do
    settings = get_settings(tenant_id)
    Map.get(settings, :mask_headers, @default_empty_list)
  end

  @doc """
  Response header names never copied into a mock created from an exchange.

  Applied at creation, so the stored mock is what it serves.

  Falls back to the configured default (`set-cookie`) rather than an empty
  list when the tenant is not in the cache — a miss (boot window, cache
  restart, unknown tenant) must not silently disable the strip and let a mock
  keep a captured session cookie. A tenant that configured an empty list is
  cached as `[]` and stays unstripped.
  """
  def get_strip_mock_response_headers(tenant_id \\ nil) do
    settings = get_settings(tenant_id)
    Map.get(settings, :strip_mock_response_headers, Defaults.strip_mock_response_headers())
  end

  @doc """
  Downcased union of the tenant's `mask_headers` and `mask_query_params`, as a
  `MapSet`.

  Derived once when the cache entry is built — `DataMasker.sensitive_key?/2`
  checks membership per rendered key and must not pay a per-call list rebuild.
  A cache entry built before the derived key existed falls back to building
  the set from the two lists.
  """
  def get_configured_mask_keys(tenant_id \\ nil) do
    settings = get_settings(tenant_id)

    case Map.get(settings, :configured_mask_keys) do
      %MapSet{} = keys ->
        keys

      nil ->
        MapSet.new(
          Map.get(settings, :mask_headers, []) ++ Map.get(settings, :mask_query_params, []),
          &String.downcase/1
        )
    end
  end

  @doc """
  Get mask_query_params list for a tenant.
  Returns list of query parameter names to mask in the UI.
  """
  def get_mask_query_params(tenant_id \\ nil) do
    settings = get_settings(tenant_id)
    Map.get(settings, :mask_query_params, @default_empty_list)
  end

  @doc """
  Get mask_body_patterns list for a tenant.
  Returns list of regex patterns for masking data in bodies.
  """
  def get_mask_body_patterns(tenant_id \\ nil) do
    settings = get_settings(tenant_id)
    Map.get(settings, :mask_body_patterns, @default_empty_list)
  end

  @doc """
  Get allow_filter_on_masked_data setting for a tenant.
  Returns boolean indicating if searching on masked data is allowed.

  This is the STORED value; a search must use
  `get_effective_allow_filter_on_masked_data/1` instead, which is what the
  licensed `:masking_access` feature actually gates.
  """
  def get_allow_filter_on_masked_data(tenant_id \\ nil) do
    settings = get_settings(tenant_id)
    Map.get(settings, :allow_filter_on_masked_data, @default_boolean)
  end

  @doc """
  What the in-app assistant may read of `tenant_id`'s recorded traffic:
  `:config_only` (the default; no traffic tools), `:masked` or `:unmasked`.
  Read from the same cache as the other masking settings.
  """
  @spec get_assistant_data_access(String.t() | nil) :: :config_only | :masked | :unmasked
  def get_assistant_data_access(tenant_id \\ nil) do
    settings = get_settings(tenant_id)
    Map.get(settings, :assistant_data_access, :config_only)
  end

  @doc """
  Whether a search may match masked values for `tenant_id`, right now.

  `allow_filter_on_masked_data` is the licensed `:masking_access` feature
  (`Alternera.Accounts.Tenant.licensed_settings_gates/0`): without it the
  restriction cannot even be turned on (the Ash policy and the MCP settings
  tool both strip a `true` write), but a tenant that configured it while
  licensed and then lapsed would otherwise keep the STORED value forever.
  This is the single place that answers "does a search actually skip masked
  values", by reporting `true` (unrestricted — the free-tier behaviour, and
  also the traditional default of every OTHER setting group here) whenever
  the feature is off, whatever is stored. `Alternera.MaskedSearch`,
  `Alternera.DataMasker.get_body_for_search/2` and the search LiveView's
  result-cache fingerprint all read through this instead of the raw
  accessor above.
  """
  @spec get_effective_allow_filter_on_masked_data(String.t() | nil) :: boolean()
  def get_effective_allow_filter_on_masked_data(tenant_id \\ nil) do
    not Alternera.Licensing.feature_enabled?(:masking_access) or
      get_allow_filter_on_masked_data(tenant_id)
  end

  @doc """
  Get redaction_enabled setting for a tenant.
  Returns boolean indicating if permanent redaction is enabled.
  """
  def get_redaction_enabled(tenant_id \\ nil) do
    settings = get_settings(tenant_id)
    Map.get(settings, :redaction_enabled, @default_boolean)
  end

  @doc """
  Get redact_headers list for a tenant.
  Returns list of header names to permanently redact before storage.
  """
  def get_redact_headers(tenant_id \\ nil) do
    settings = get_settings(tenant_id)
    Map.get(settings, :redact_headers, @default_empty_list)
  end

  @doc """
  Get redact_query_params list for a tenant.
  Returns list of query parameter names to permanently redact before storage.
  """
  def get_redact_query_params(tenant_id \\ nil) do
    settings = get_settings(tenant_id)
    Map.get(settings, :redact_query_params, @default_empty_list)
  end

  @doc """
  Get redact_body_patterns list for a tenant.
  Returns list of regex patterns for permanent redaction from bodies.
  """
  def get_redact_body_patterns(tenant_id \\ nil) do
    settings = get_settings(tenant_id)
    Map.get(settings, :redact_body_patterns, @default_empty_list)
  end

  @doc """
  Get ssl_skip_verification_hostnames list for a tenant.
  Returns list of hostnames to skip SSL verification for.
  """
  def get_ssl_skip_verification_hostnames(tenant_id \\ nil) do
    settings = get_settings(tenant_id)
    Map.get(settings, :ssl_skip_verification_hostnames, @default_empty_list)
  end

  @doc """
  Get save_large_payload_to_file_domains list for a tenant.
  Returns list of domains that are allowed to use file storage for large payloads (>64KB).
  """
  def get_save_large_payload_to_file_domains(tenant_id \\ nil) do
    SettingsCache.get_setting(tenant_id, :save_large_payload_to_file_domains, @default_empty_list)
  end

  # Protocol Control Settings

  @default_inbound_protocols [:http1, :https1, :h2c, :h2, :ws, :wss]
  @default_outbound_protocols [:http1, :https1, :h2c, :h2]

  @doc """
  Get allowed outbound protocols list for a tenant.
  Returns list of protocol atoms (e.g. [:http1, :https1, :h2c, :h2]).
  """
  def get_allowed_outbound_protocols(tenant_id) do
    SettingsCache.get_setting(tenant_id, :allowed_outbound_protocols, @default_outbound_protocols)
  end

  @doc """
  Whether a WebSocket session of `tenant_id` is closed when its recording
  stops (a malformed frame, or compressed data that inflates past the
  recorder's ceiling), instead of relaying the rest unrecorded.

  Operator setting `websocket_close_on_recording_stop`, off by default.
  Returns `false` for a `nil` tenant or a settings-cache miss.
  """
  @spec get_websocket_close_on_recording_stop(binary() | nil) :: boolean()
  def get_websocket_close_on_recording_stop(nil), do: false

  def get_websocket_close_on_recording_stop(tenant_id) do
    settings = get_settings(tenant_id)
    Map.get(settings, :websocket_close_on_recording_stop, false) == true
  end

  @doc """
  Whether a call a pipeline's Request step makes carries a W3C `traceparent`
  naming the exchange's trace. A Request step's `trace_context` setting
  overrides it. It leaves the client's forwarded request alone; a reverse site's
  own `send_traceparent` covers that.

  Operator setting `pipeline_calls_send_traceparent`, off by default.
  Returns `false` for a `nil` tenant or a settings-cache miss.
  """
  @spec get_pipeline_calls_send_traceparent(binary() | nil) :: boolean()
  def get_pipeline_calls_send_traceparent(nil), do: false

  def get_pipeline_calls_send_traceparent(tenant_id) do
    settings = get_settings(tenant_id)
    Map.get(settings, :pipeline_calls_send_traceparent, false) == true
  end

  @doc """
  The tenant's correlation header, in lower case, or nil when it names none:
  the request header whose value ties an inbound request to the backend calls
  made for it (`Proxy.CorrelationHeader`).
  """
  @spec get_correlation_header(binary() | nil) :: String.t() | nil
  def get_correlation_header(nil), do: nil

  def get_correlation_header(tenant_id),
    do: tenant_id |> get_settings() |> Map.get(:correlation_header)

  @doc """
  Get the `body_inspect_max_bytes` cap for a tenant.

  Per-tenant limit on how many decoded body bytes the streaming path will
  buffer for inspection (matchers/predicates/inline assertions). Above
  the cap, body inspection is skipped but forwarding proceeds.

  Defaults to 1 MiB when the setting isn't present (e.g. before the
  feature 023 migration is applied). A stored value above
  `Defaults.body_inspect_max_bytes_ceiling/0` (2 MiB; set before the
  maximum existed) is clamped to it.

  See `docs/design/STREAMING_TENANT_SETTINGS.md` for tuning guidance.
  """
  def get_body_inspect_max_bytes(tenant_id) do
    case SettingsCache.get_setting(tenant_id, :body_inspect_max_bytes, 1_048_576) do
      n when is_integer(n) -> min(n, Defaults.body_inspect_max_bytes_ceiling())
      _ -> 1_048_576
    end
  end

  @doc """
  The `spool_threshold_bytes` of a tenant: above it, a body a pipeline holds
  is spooled to the body storage directory (`Proxy.BodySpool`). The default
  (`Defaults.spool_threshold_bytes/0`, 1 MiB) when the setting is absent;
  kept between `Defaults.spool_threshold_min_bytes/0` and
  `Defaults.spool_threshold_max_bytes/0`.
  """
  @spec get_spool_threshold_bytes(String.t() | nil) :: pos_integer()
  def get_spool_threshold_bytes(tenant_id) do
    case SettingsCache.get_setting(tenant_id, :spool_threshold_bytes, nil) do
      n when is_integer(n) ->
        n
        |> max(Defaults.spool_threshold_min_bytes())
        |> min(Defaults.spool_threshold_max_bytes())

      _ ->
        Defaults.spool_threshold_bytes()
    end
  end

  @doc """
  The `script_cache_max_entries` of a tenant: how many prepared Script
  states `Plugins.Script.Cache` keeps for it. The default
  (`Defaults.script_cache_max_entries/0`, 256) when the setting is absent;
  at most `Defaults.script_cache_max_entries_ceiling/0`.
  """
  @spec get_script_cache_max_entries(String.t() | nil) :: pos_integer()
  def get_script_cache_max_entries(tenant_id) do
    case SettingsCache.get_setting(tenant_id, :script_cache_max_entries, nil) do
      n when is_integer(n) and n > 0 -> min(n, Defaults.script_cache_max_entries_ceiling())
      _ -> Defaults.script_cache_max_entries()
    end
  end

  @doc """
  What a tenant's traffic does when the recording database is away and
  a recording buffer is above its high mark (`Proxy.RecordingOutage`):
  `:hold` (the default) holds it as under any load, `:pass` passes it
  unrecorded, `:refuse` refuses it with a 503 and `:spool` writes the
  recordings to disk. `:hold` for a `nil` tenant, a settings-cache miss or
  a value the cache does not know. This is the stored choice; what applies
  now, with the offline mode off or the disk full, is
  `Proxy.RecordingSpool.outage_policy/1`.
  """
  @spec get_database_outage_policy(String.t() | nil) :: :hold | :pass | :refuse | :spool
  def get_database_outage_policy(nil), do: :hold

  def get_database_outage_policy(tenant_id) do
    case SettingsCache.get_setting(tenant_id, :database_outage_policy, :hold) do
      policy when policy in [:hold, :pass, :refuse, :spool] -> policy
      _unknown -> :hold
    end
  end

  @doc """
  What the traffic of a tenant that spools does when the spool has no more
  room for it: `:hold` (the default), `:pass` or `:refuse`.
  """
  @spec get_spool_full_policy(String.t() | nil) :: :hold | :pass | :refuse
  def get_spool_full_policy(nil), do: :hold

  def get_spool_full_policy(tenant_id) do
    case SettingsCache.get_setting(tenant_id, :spool_full_policy, :hold) do
      policy when policy in [:hold, :pass, :refuse] -> policy
      _unknown -> :hold
    end
  end

  @doc """
  The `pipeline_error_detail` of a tenant: what the answer to a pipeline
  failure no try and no On error answered tells the client
  (`Pipelines.ErrorAnswer`). `:none` for a `nil` tenant, a cache miss or
  a value it does not know.
  """
  @spec get_pipeline_error_detail(String.t() | nil) :: :none | :pipeline | :full
  def get_pipeline_error_detail(tenant_id) do
    case SettingsCache.get_setting(tenant_id, :pipeline_error_detail, :none) do
      level when level in [:none, :pipeline, :full] -> level
      _other -> :none
    end
  end

  @doc """
  Whether `tenant_id` has explicitly enabled request-body matching.

  Operator setting (`body_matching_enabled`): when true, a test (mock or
  spy) may match on the request body — the proxy buffers a request body, up
  to `get_body_match_max_bytes/1`, before matching. When false (the
  default), no request body is buffered for matching and body conditions
  never match. Returns `false` for a `nil` tenant or a settings-cache miss.
  """
  @spec body_matching_enabled?(binary() | nil) :: boolean()
  def body_matching_enabled?(nil), do: false

  def body_matching_enabled?(tenant_id),
    do: Alternera.SettingsCache.body_matching_enabled?(tenant_id)

  @doc """
  Whether `tenant_id` has enabled pipeline body transformations.

  Operator setting (`body_transformations_enabled`): when true, a rule that
  rewrites a request or response body is applied — the body is buffered up
  to `body_inspect_max_bytes`, decoded, transformed and re-encoded. When
  false (the default) such transformations are skipped and bodies stream
  untouched. Returns `false` for a `nil` tenant or a settings-cache miss.
  """
  @spec body_transformations_enabled?(binary() | nil) :: boolean()
  def body_transformations_enabled?(nil), do: false

  def body_transformations_enabled?(tenant_id) do
    SettingsCache.get_setting(tenant_id, :body_transformations_enabled, false) == true
  end

  @doc """
  Get the `body_match_max_bytes` cap for a tenant.

  Largest request body, in bytes, the proxy buffers before matching a test
  with a body condition. A larger body is forwarded without being matched
  on its content. Defaults to 64 KiB for a `nil` tenant, a settings-cache
  miss, or a non-positive stored value. A stored value above
  `Defaults.body_match_max_bytes_ceiling/0` (1 MiB) is clamped to it.
  """
  @spec get_body_match_max_bytes(binary() | nil) :: pos_integer()
  def get_body_match_max_bytes(nil), do: 65_536

  def get_body_match_max_bytes(tenant_id) do
    settings = get_settings(tenant_id)

    case Map.get(settings, :body_match_max_bytes) do
      n when is_integer(n) and n > 0 -> min(n, Defaults.body_match_max_bytes_ceiling())
      _ -> 65_536
    end
  end

  @doc """
  Get protocol bridging policy for a tenant.
  Returns atom: :any, :same_only, :upgrade_only, or :explicit.
  """
  def get_protocol_bridging(tenant_id) do
    SettingsCache.get_setting(tenant_id, :protocol_bridging, :any)
  end

  @doc """
  Resolve a streaming bridge tri-state setting for a tenant.

  `direction` is `:h1_to_h2` or `:h2_to_h1`. Returns `:auto | :force_on |
  :disabled`:

  - `:auto` — bridge auto-engages only when ALPN/policy says so.
  - `:force_on` — always bridge on protocol mismatch.
  - `:disabled` — refuse bridge-needed traffic (bridge_refusal_action path).

  Owns the full resolution cascade in one place (previously duplicated in
  `H1PoolForwarder` and `H2HolderCodec`): tenant setting → legacy boolean
  mapping (`true → :force_on`, `false → :auto`, pre-T109 DB values) →
  app-env fallback (uncached tenants only; `SettingsCache` coalesces nil to
  `:auto` for cached ones) → `:auto`.
  """
  @spec get_bridge_setting(binary() | nil, :h1_to_h2 | :h2_to_h1) ::
          :auto | :force_on | :disabled
  def get_bridge_setting(tenant_id, direction) when direction in [:h1_to_h2, :h2_to_h1] do
    key =
      case direction do
        :h1_to_h2 -> :streaming_bridge_h1_to_h2
        :h2_to_h1 -> :streaming_bridge_h2_to_h1
      end

    case bridge_tenant_setting(tenant_id, key) do
      v when v in [:auto, :force_on, :disabled] -> v
      true -> :force_on
      false -> :auto
      _ -> bridge_app_env_default(key)
    end
  end

  # App-env fallback for uncached tenants only. Same legacy-boolean mapping as
  # the tenant setting (`true → :force_on`, `false → :auto`), defaulting to
  # `:auto` for anything unrecognized.
  defp bridge_app_env_default(key) do
    # `ScopedEnv`, so a test can scope the fallback to its own process tree
    # instead of setting it for every test running at the same time: the
    # forwarder, pool and holder that read this carry the test's `$callers`.
    case Alternera.ScopedEnv.get(key, :auto) do
      true -> :force_on
      false -> :auto
      v when v in [:auto, :force_on, :disabled] -> v
      _ -> :auto
    end
  end

  defp bridge_tenant_setting(nil, _key), do: nil

  defp bridge_tenant_setting(tenant_id, key) when is_binary(tenant_id) do
    SettingsCache.get_setting(tenant_id, key, nil)
  rescue
    e ->
      # Fail CLOSED on a cache crash: returning `nil` would let the cascade
      # promote the setting to `:auto`, silently re-enabling a bridge an
      # operator explicitly set to `:disabled`. Return `:disabled` so a lookup
      # failure can never weaken the kill-switch. (The no-tenant clause above
      # still returns `nil` → app default, which is the correct behavior there.)
      require Logger

      Logger.error(
        "[Settings] bridge setting lookup failed for tenant=#{tenant_id} " <>
          "key=#{inspect(key)} (failing closed to :disabled): #{Exception.message(e)}"
      )

      :disabled
  end

  @doc """
  Get allowed protocol bridges list for a tenant.
  Only relevant when protocol_bridging is :explicit.
  Returns list of bridge atoms (e.g. [:http1_http1, :http1_h2c]).
  """
  def get_allowed_protocol_bridges(tenant_id) do
    SettingsCache.get_setting(tenant_id, :allowed_protocol_bridges, @default_empty_list)
  end

  @doc """
  Get pre-computed MapSet of allowed inbound protocols for O(1) membership checks.
  """
  def get_allowed_inbound_protocols_set(tenant_id) do
    case SettingsCache.get_setting(tenant_id, :allowed_inbound_protocols_set, nil) do
      nil ->
        MapSet.new(
          SettingsCache.get_setting(
            tenant_id,
            :allowed_inbound_protocols,
            @default_inbound_protocols
          )
        )

      set ->
        set
    end
  end

  @doc """
  Get pre-computed MapSet of allowed outbound protocols for O(1) membership checks.
  """
  def get_allowed_outbound_protocols_set(tenant_id) do
    case SettingsCache.get_setting(tenant_id, :allowed_outbound_protocols_set, nil) do
      nil -> MapSet.new(get_allowed_outbound_protocols(tenant_id))
      set -> set
    end
  end

  @doc """
  Check if response decompression is enabled for a tenant.
  When enabled, gzip/deflate/brotli responses are decompressed for storage and inspection.
  Returns boolean (default: true).
  """
  def get_enable_response_decompression(tenant_id \\ nil) do
    settings = get_settings(tenant_id)
    Map.get(settings, :enable_response_decompression, true)
  end

  # Rate Limiting Settings

  @doc """
  Check if rate limiting is enabled for a tenant.
  Returns boolean.
  """
  def get_rate_limit_enabled(tenant_id) do
    SettingsCache.get_setting(tenant_id, :rate_limit_enabled, false)
  end

  # Monitor Settings

  @doc """
  Get monitor_max_scan_rows for a tenant.
  Maximum rows the monitor will scan when column filters are active.
  Returns integer (default: 1,000,000).
  """
  def get_monitor_max_scan_rows(tenant_id) do
    settings = get_settings(tenant_id)

    case Map.get(settings, :monitor_max_scan_rows) do
      nil -> Defaults.monitor_max_scan_rows()
      value -> value
    end
  end

  # Pipeline Store and cache settings

  @store_setting_keys [
    {:default_ttl_seconds, :store_default_ttl_seconds},
    {:max_entries, :store_max_entries},
    {:max_value_bytes, :store_max_value_bytes},
    {:tenant_max_bytes, :store_tenant_max_bytes},
    {:tenant_max_entries, :store_tenant_max_entries},
    {:cache_max_body_bytes, :cache_max_body_bytes},
    {:cache_spill_threshold_bytes, :cache_spill_threshold_bytes},
    {:cache_wait_ms, :cache_wait_ms}
  ]

  @doc """
  The pipeline Store and cache limits in force for a tenant, defaults filled
  in. A nil `tenant_id` yields the defaults.
  """
  @spec store_settings(binary() | nil) :: %{
          default_ttl_seconds: non_neg_integer(),
          max_entries: pos_integer(),
          max_value_bytes: pos_integer(),
          tenant_max_bytes: pos_integer(),
          tenant_max_entries: pos_integer(),
          cache_max_body_bytes: non_neg_integer(),
          cache_spill_threshold_bytes: non_neg_integer(),
          cache_wait_ms: non_neg_integer()
        }
  def store_settings(tenant_id) do
    settings = if tenant_id, do: get_settings(tenant_id), else: %{}

    Map.new(@store_setting_keys, fn {key, field} ->
      {key, Map.get(settings, field) || apply(Defaults, field, [])}
    end)
  end

  @doc """
  The most runs `tenant_id`'s Async steps may have in flight at once on
  this node (`Pipelines.AsyncRuns`): the tenant's `max_async_runs`, else
  the default. A nil `tenant_id` yields the default.
  """
  @spec max_async_runs(binary() | nil) :: non_neg_integer()
  def max_async_runs(nil), do: Defaults.max_async_runs()

  def max_async_runs(tenant_id),
    do: Map.get(get_settings(tenant_id), :max_async_runs) || Defaults.max_async_runs()

  @doc """
  Get search_sort_row_threshold for a tenant: the largest result set the
  Search page sorts by a column other than Timestamp. Falls back to the
  global `sort_row_threshold` (default 100,000).
  """
  def get_search_sort_row_threshold(nil), do: Defaults.search_sort_row_threshold()

  def get_search_sort_row_threshold(tenant_id) do
    case Map.get(get_settings(tenant_id), :search_sort_row_threshold) do
      nil -> Defaults.search_sort_row_threshold()
      value -> value
    end
  end

  @doc "Check if auto-mock CREATE is enabled for the tenant."
  def get_auto_mock_create_enabled(tenant_id) do
    settings = get_settings(tenant_id)
    Map.get(settings, :auto_mock_create_enabled) != false
  end

  @doc "Check if auto-mock UPDATE is enabled for the tenant."
  def get_auto_mock_update_enabled(tenant_id) do
    settings = get_settings(tenant_id)
    Map.get(settings, :auto_mock_update_enabled) != false
  end

  @doc "Check if auto-mock DELETE is enabled for the tenant."
  def get_auto_mock_delete_enabled(tenant_id) do
    settings = get_settings(tenant_id)
    Map.get(settings, :auto_mock_delete_enabled) != false
  end

  @doc """
  Whether the tenant checks this kind of test for staleness: `:mocks` or
  `:pipeline_tests` (`mock_staleness_enabled`,
  `pipeline_test_staleness_enabled`). On unless switched off; a nil tenant
  has nothing switched off.
  """
  @spec staleness_enabled?(String.t() | nil, :mocks | :pipeline_tests) :: boolean()
  def staleness_enabled?(nil, _kind), do: true

  def staleness_enabled?(tenant_id, :mocks),
    do: Map.get(get_settings(tenant_id), :mock_staleness_enabled) != false

  def staleness_enabled?(tenant_id, :pipeline_tests),
    do: Map.get(get_settings(tenant_id), :pipeline_test_staleness_enabled) != false

  @doc "Get the default test organize-by label keys for the tenant."
  def get_default_test_organize_by(tenant_id) do
    settings = get_settings(tenant_id)
    Map.get(settings, :default_test_organize_by) || []
  end

  @doc """
  Get the default pipeline-tree organize-by label keys for the tenant. Empty
  means the built-in default (host).
  """
  def get_default_pipeline_organize_by(tenant_id) do
    settings = get_settings(tenant_id)
    Map.get(settings, :default_pipeline_organize_by) || []
  end

  @doc """
  Get the default Search-tree organize-by keys for the tenant. Empty means
  each search type's own default.
  """
  def get_default_search_organize_by(tenant_id) do
    settings = get_settings(tenant_id)
    Map.get(settings, :default_search_organize_by) || []
  end

  @doc """
  Get a specific tenant setting field value.
  Returns {:ok, value} or {:error, :not_found}.
  """
  def get_tenant_setting(tenant_id, field) when is_atom(field) do
    settings = get_settings(tenant_id)

    case Map.get(settings, field) do
      nil -> {:error, :not_found}
      value -> {:ok, value}
    end
  end

  # ============================================================================
  # Pool Tuning Settings
  # ============================================================================

  # Every pool setting the proxy reads per tenant; each has a global default
  # in `Defaults.pool_defaults/0`.
  @pool_setting_keys [
    :streaming_h1_pool_size,
    :http1_pool_timeout_ms,
    :http1_idle_timeout_ms,
    :http2_max_connections_per_host,
    :http2_busy_threshold,
    :http2_fallback_to_http1,
    :http2_idle_timeout_ms,
    :read_timeout_ms,
    :inbound_body_min_rate_bytes_per_sec,
    :inbound_http2_max_concurrent_streams,
    :upstream_connect_timeout_ms
  ]

  @doc """
  Get all pool tuning settings for a tenant with global default fallback.

  Returns a map with every key of `pool_setting_keys/0`. For each setting,
  returns the tenant-specific value if set, otherwise falls back to the
  global default.

  ## Examples

      iex> Settings.get_pool_config("tenant-123")
      %{
        streaming_h1_pool_size: 8,    # tenant-specific
        http1_pool_timeout_ms: 5000,  # global default
        ...
      }
  """
  def get_pool_config(tenant_id) do
    tenant_settings = get_settings(tenant_id)
    defaults = Defaults.pool_defaults()

    Map.new(@pool_setting_keys, fn key ->
      case Map.get(tenant_settings, key) do
        nil -> {key, Map.get(defaults, key)}
        value -> {key, value}
      end
    end)
  end

  @doc """
  Get a specific pool setting for a tenant with global default fallback.

  ## Examples

      iex> Settings.get_pool_setting("tenant-123", :streaming_h1_pool_size)
      16
  """
  def get_pool_setting(tenant_id, key) when key in @pool_setting_keys do
    case SettingsCache.get_setting(tenant_id, key, nil) do
      nil -> Map.get(Defaults.pool_defaults(), key)
      value -> value
    end
  end

  @doc """
  Get the list of pool setting keys.
  """
  def pool_setting_keys, do: @pool_setting_keys

  # ============================================================================
  # Storage & Buffer Settings (per-tenant with global fallback)
  # ============================================================================

  @storage_setting_keys [
    :body_max_size_bytes,
    :websocket_max_body_size_bytes
  ]

  @doc """
  Get a specific storage/buffer setting for a tenant with global default fallback.
  """
  def get_storage_setting(tenant_id, key) when key in @storage_setting_keys do
    case SettingsCache.get_setting(tenant_id, key, nil) do
      nil -> storage_default(key)
      value -> value
    end
  end

  defp storage_default(:body_max_size_bytes), do: Defaults.body_max_size_bytes()

  defp storage_default(:websocket_max_body_size_bytes),
    do: Defaults.websocket_max_body_size_bytes()

  # ============================================================================
  # Ignore List Management
  # ============================================================================

  require Logger

  @doc """
  Extract the top-level domain from a host.

  Handles special cases like co.uk, com.au, etc.

  ## Examples

      iex> Settings.extract_top_domain("api.example.com")
      "example.com"

      iex> Settings.extract_top_domain("www.example.co.uk")
      "example.co.uk"

      iex> Settings.extract_top_domain("localhost")
      "localhost"
  """
  def extract_top_domain(host) when is_binary(host) do
    parts = String.split(host, ".")

    case length(parts) do
      # Single part (e.g., "localhost")
      1 ->
        host

      # Two parts (e.g., "example.com")
      2 ->
        host

      # Three or more parts - take last two for most cases
      _ ->
        # Handle special cases like co.uk, com.au, etc.
        if Enum.at(parts, -2) in ["co", "com", "net", "org", "edu", "gov"] and
             Enum.at(parts, -1) in ["uk", "au", "jp", "nz", "za", "in", "br"] do
          # Special second-level domain (e.g., "example.co.uk")
          Enum.slice(parts, -3, 3) |> Enum.join(".")
        else
          # Standard domain (e.g., "subdomain.example.com" -> "example.com")
          Enum.slice(parts, -2, 2) |> Enum.join(".")
        end
    end
  end

  def extract_top_domain(_), do: nil

  @doc """
  Add a host to a tenant's ignore list.

  Extracts the host from a URL if a full URL is provided.

  ## Returns

    - `{:ok, tenant}` - Host was added successfully
    - `{:error, :already_ignored}` - Host is already in the ignore list
    - `{:error, :invalid_host}` - Could not extract host from input
    - `{:error, :tenant_not_found}` - Tenant could not be loaded
    - `{:error, reason}` - Update failed

  ## Examples

      Settings.add_host_to_ignore_list(tenant_id, "https://api.example.com/path", actor)
      Settings.add_host_to_ignore_list(tenant_id, "api.example.com", actor)
  """
  def add_host_to_ignore_list(tenant_id, url_or_host, actor) do
    host = extract_host_from_input(url_or_host)

    if host do
      add_to_ignore_list(tenant_id, [host], actor)
    else
      {:error, :invalid_host}
    end
  end

  @doc """
  Add a domain (top-level) to a tenant's ignore list.

  Extracts the top-level domain from a URL or host. For example,
  "api.example.com" becomes "example.com", and the list gains both
  `example.com` and `*.example.com` (`domain_entries/1`): a bare entry
  matches only that host, so the domain and every host below it take two.

  ## Returns

    - `{:ok, tenant}` - Domain was added successfully
    - `{:error, :already_ignored}` - Domain is already in the ignore list
    - `{:error, :invalid_domain}` - Could not extract domain from input
    - `{:error, :tenant_not_found}` - Tenant could not be loaded
    - `{:error, reason}` - Update failed

  ## Examples

      Settings.add_domain_to_ignore_list(tenant_id, "https://api.example.com/path", actor)
      # Adds "example.com" and "*.example.com" to ignore list
  """
  def add_domain_to_ignore_list(tenant_id, url_or_host, actor) do
    case extract_domain_from_input(url_or_host) do
      nil -> {:error, :invalid_domain}
      domain -> add_to_ignore_list(tenant_id, domain_entries(domain), actor)
    end
  end

  @doc """
  The domain (see `extract_top_domain/1`) of a URL or host, normalised as
  the host lists store it; `nil` when there is none. An IP address is its
  own domain: it has no registrable part to strip.
  """
  @spec extract_domain_from_input(term()) :: String.t() | nil
  def extract_domain_from_input(url_or_host) do
    case extract_host_from_input(url_or_host) do
      nil -> nil
      host -> domain_of_host(host)
    end
  end

  @doc """
  The domain of a host (`extract_top_domain/1`), normalised as the host
  lists store it (`HostPattern.normalize/1`, which also drops a port). An
  IP address is its own domain. `nil` for an empty host.
  """
  @spec domain_of_host(String.t() | nil) :: String.t() | nil
  def domain_of_host(host) do
    case HostPattern.normalize(host) do
      nil -> nil
      host -> if ip_address?(host), do: host, else: extract_top_domain(host)
    end
  end

  @doc """
  The host-list entries that cover a domain and every host below it:
  `[domain, "*." <> domain]`. A bare entry matches only that host
  (`HostPattern.host_in_list?/2`), so both are needed. A single label
  (`localhost`) is twinned too. An IP address, an entry with a port (a
  twin would widen it), or any name whose `*.` form is not a valid
  wildcard gets the one entry.

      iex> Alternera.Settings.domain_entries("example.com")
      ["example.com", "*.example.com"]

      iex> Alternera.Settings.domain_entries("10.0.0.1")
      ["10.0.0.1"]
  """
  @spec domain_entries(String.t()) :: [String.t()]
  def domain_entries(domain) when is_binary(domain) do
    wildcard = "*." <> domain

    if not String.contains?(domain, ":") and
         HostPattern.validate(wildcard, tiers: [:suffix]) == :ok,
       do: [domain, wildcard],
       else: [domain]
  end

  @doc """
  The entries of a host list that match `host` (`HostPattern.match?/3`):
  removing all of them is what stops the list from covering that host.
  """
  @spec entries_matching_host([String.t()], String.t()) :: [String.t()]
  def entries_matching_host(entries, host) when is_list(entries) do
    Enum.filter(entries, &(is_binary(&1) and HostPattern.match?(&1, host)))
  end

  @doc """
  The entries of a host list that concern `domain`: every entry matching
  the domain itself or a host below it (the bare domain, its `*.` twin, a
  wider `*.` above it) and every exact or `*.` entry for a host below it.
  Removing all of them stops the list from covering any host of the domain.
  """
  @spec entries_for_domain([String.t()], String.t()) :: [String.t()]
  def entries_for_domain(entries, domain) when is_list(entries) and is_binary(domain) do
    domain = HostPattern.normalize(domain)

    Enum.filter(entries, fn entry ->
      is_binary(entry) and
        (HostPattern.match?(entry, domain) or entry_within_domain?(entry, domain))
    end)
  end

  defp entry_within_domain?(entry, domain) do
    case HostPattern.parse(entry) do
      {:ok, {tier, name, _port}} when tier in [:exact, :suffix] ->
        name == domain or String.ends_with?(name, "." <> domain)

      _ ->
        false
    end
  end

  defp ip_address?(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, _address} -> true
      {:error, _} -> false
    end
  end

  @doc """
  The host of a URL, or a bare host, normalised as the host lists store it:
  lowercased, without a trailing dot or a port (`HostPattern.normalize/1`,
  the form their matcher compares). `nil` when there is none.
  """
  @spec extract_host_from_input(term()) :: String.t() | nil
  def extract_host_from_input(input) when is_binary(input) do
    case URI.parse(input) do
      %URI{host: nil} ->
        # Not a URL, treat as hostname directly
        if String.contains?(input, ".") or input == "localhost" do
          HostPattern.normalize(input)
        else
          nil
        end

      %URI{host: host} ->
        HostPattern.normalize(host)
    end
  end

  def extract_host_from_input(_), do: nil

  # Private helpers for ignore list management

  defp add_to_ignore_list(tenant_id, entries, actor) do
    case Tenant.get_by_id(%{id: tenant_id}, actor: actor) do
      {:ok, tenant} ->
        current_hosts = tenant.ignored_hosts || []

        case entries -- current_hosts do
          [] ->
            {:error, :already_ignored}

          missing ->
            case Tenant.update(tenant, %{ignored_hosts: missing ++ current_hosts}, actor: actor) do
              {:ok, updated_tenant} ->
                # Update the cache with the new tenant settings
                update_tenant_settings(tenant_id, updated_tenant)
                {:ok, updated_tenant}

              {:error, error} ->
                Logger.error("Failed to update ignore list: #{inspect(error)}")
                {:error, error}
            end
        end

      {:error, error} ->
        Logger.error("Failed to load tenant #{tenant_id}: #{inspect(error)}")
        {:error, :tenant_not_found}
    end
  end

  @doc """
  Remove a specific host from a tenant's recorded hosts list.

  Every entry that matches the host goes (`entries_matching_host/2`): its
  exact entry and any `*.` entry above it, so the host stops being
  recorded.

  ## Returns

    - `{:ok, tenant, removed}` - Entries were removed; `removed` names them
    - `{:error, :not_recorded}` - Host is not in the recorded list
    - `{:error, :tenant_not_found}` - Tenant could not be loaded
    - `{:error, reason}` - Update failed
  """
  def remove_host_from_recorded_list(tenant_id, url_or_host, actor) do
    case extract_host_from_input(url_or_host) do
      nil ->
        {:error, :invalid_host}

      host ->
        remove_from_recorded_list(tenant_id, &entries_matching_host(&1, host), actor)
    end
  end

  @doc """
  Remove a domain (top-level) from a tenant's recorded hosts list.

  Extracts the top-level domain from a URL or host. For example,
  "api.example.com" becomes "example.com". Every entry for that domain
  goes (`entries_for_domain/2`): `example.com`, `*.example.com` and any
  host below it, so no host of the domain stays recorded.

  ## Returns

    - `{:ok, tenant, removed}` - Entries were removed; `removed` names them
    - `{:error, :not_recorded}` - Domain is not in the recorded list
    - `{:error, :invalid_domain}` - Could not extract domain from input
    - `{:error, :tenant_not_found}` - Tenant could not be loaded
    - `{:error, reason}` - Update failed
  """
  def remove_domain_from_recorded_list(tenant_id, url_or_host, actor) do
    case extract_domain_from_input(url_or_host) do
      nil ->
        {:error, :invalid_domain}

      domain ->
        remove_from_recorded_list(tenant_id, &entries_for_domain(&1, domain), actor)
    end
  end

  defp remove_from_recorded_list(tenant_id, select_entries, actor) do
    case Tenant.get_by_id(%{id: tenant_id}, actor: actor) do
      {:ok, tenant} ->
        current_hosts = tenant.recorded_hosts || []

        case select_entries.(current_hosts) do
          [] ->
            {:error, :not_recorded}

          matching ->
            updated_hosts = Enum.reject(current_hosts, &(&1 in matching))

            case Tenant.update(tenant, %{recorded_hosts: updated_hosts}, actor: actor) do
              {:ok, updated_tenant} ->
                update_tenant_settings(tenant_id, updated_tenant)
                {:ok, updated_tenant, Enum.join(matching, ", ")}

              {:error, error} ->
                Logger.error("Failed to update recorded list: #{inspect(error)}")
                {:error, error}
            end
        end

      {:error, error} ->
        Logger.error("Failed to load tenant #{tenant_id}: #{inspect(error)}")
        {:error, :tenant_not_found}
    end
  end

  @doc """
  Add a host to a tenant's file storage domains list.

  Extracts the hostname from a URL or uses it directly.
  Hosts in this list will have large payloads (>64KB) saved to files instead of being truncated.

  ## Returns

    - `{:ok, tenant, added_entry}` - Host was added successfully
    - `{:error, :already_in_list}` - Host is already in the file storage domains list
    - `{:error, :invalid_host}` - Could not extract host from input
    - `{:error, :tenant_not_found}` - Tenant could not be loaded
    - `{:error, reason}` - Update failed

  ## Examples

      Settings.add_host_to_file_storage_domains(tenant_id, "https://api.example.com/path", actor)
      Settings.add_host_to_file_storage_domains(tenant_id, "api.example.com", actor)
  """
  def add_host_to_file_storage_domains(tenant_id, url_or_host, actor) do
    host = extract_host_from_input(url_or_host)

    if host do
      add_to_file_storage_domains(tenant_id, host, [host], actor)
    else
      {:error, :invalid_host}
    end
  end

  @doc """
  Add a domain (top-level) to a tenant's file storage domains list.

  Extracts the top-level domain from a URL or host. For example,
  "api.example.com" becomes "example.com", written as `example.com` and
  `*.example.com` (`domain_entries/1`).
  Domains in this list will have large payloads (>64KB) saved to files instead of being truncated.

  ## Returns

    - `{:ok, tenant, added_entry}` - Domain was added successfully
    - `{:error, :already_in_list}` - Domain is already in the file storage domains list
    - `{:error, :invalid_domain}` - Could not extract domain from input
    - `{:error, :tenant_not_found}` - Tenant could not be loaded
    - `{:error, reason}` - Update failed

  ## Examples

      Settings.add_domain_to_file_storage_domains(tenant_id, "https://api.example.com/path", actor)
      # Adds "example.com" and "*.example.com" to file storage domains list
  """
  def add_domain_to_file_storage_domains(tenant_id, url_or_host, actor) do
    case extract_domain_from_input(url_or_host) do
      nil -> {:error, :invalid_domain}
      domain -> add_to_file_storage_domains(tenant_id, domain, domain_entries(domain), actor)
    end
  end

  defp add_to_file_storage_domains(tenant_id, label, entries, actor) do
    case Tenant.get_by_id(%{id: tenant_id}, actor: actor) do
      {:ok, tenant} ->
        current_domains = tenant.save_large_payload_to_file_domains || []

        case entries -- current_domains do
          [] ->
            {:error, :already_in_list}

          missing ->
            case Tenant.update(
                   tenant,
                   %{save_large_payload_to_file_domains: missing ++ current_domains},
                   actor: actor
                 ) do
              {:ok, updated_tenant} ->
                update_tenant_settings(tenant_id, updated_tenant)
                {:ok, updated_tenant, label}

              {:error, error} ->
                Logger.error("Failed to update file storage domains: #{inspect(error)}")
                {:error, error}
            end
        end

      {:error, error} ->
        Logger.error("Failed to load tenant #{tenant_id}: #{inspect(error)}")
        {:error, :tenant_not_found}
    end
  end
end

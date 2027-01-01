defmodule Alternera.Settings.Defaults do
  @moduledoc """
  Central accessor for all runtime-configurable default values.

  Each setting is read from application config at boot (set in `config.exs`,
  overridable via environment variables in `runtime.exs`).  Modules should call
  the accessor functions here rather than reading `Application.get_env` directly
  so that the config key layout stays in one place.

  ## Config keys consumed

  | Key                                  | What it controls                                    |
  |--------------------------------------|-----------------------------------------------------|
  | `:default_settings`                  | Per-tenant defaults (masking, redaction, recording)  |
  | `:proxy_defaults`                    | Pool tuning, body storage, HTTP/2 handler params     |
  | `:proxy`                             | Server listener, DoS protection, auth rate limits    |
  | `:inbound`                           | Inbound timeout & HTTP/2 stream limits               |
  | `:outbound`                          | Outbound pool sizes, timeouts, retry settings        |
  | `:cache_ttls`                        | Auth, API key, settings, protocol cache TTLs         |
  | `:exchange_buffer`                   | Exchange buffer flush interval & batch size          |
  | `:websocket_message_buffer`          | WebSocket message buffer settings                    |
  | `:websocket_session_buffer`          | WebSocket session buffer settings                    |
  | `:monitoring`                        | Socket thresholds, idle timeouts, stats flush        |
  | `:pool_internals`                    | Pool drain timing, memory-pressure polling           |
  | `:retention`                         | Partition-based data retention (days/weeks/months)               |
  | `:liveview_hibernate_delay_ms`       | LiveView tab-switch hibernation delay                |

  ## Usage

      # Type-safe accessor (preferred)
      Defaults.http1_idle_timeout_ms()

      # Section-based bulk load
      Defaults.section(:pool_tuning)

      # Generic key lookup for buffer configs
      Defaults.exchange_buffer(:flush_interval_ms, 1_000)
  """

  @doc """
  Largest value a tenant may set for `body_inspect_max_bytes`: 2 MiB.

  The cap bounds what one exchange makes the proxy hold in memory, a request
  body and a response body each, on every exchange that buffers for a spy,
  a body assertion, a bridged recording or a pipeline's body steps. A
  pipeline that needs a larger body sets its own `body_max_bytes`, which
  spools past the spool threshold, under the held-bytes budget. The
  HTTP/2 receive windows are no bound on it: every buffer credits what it
  takes in (`H2HolderCodec` and `H1ToH2Translator` ack on accumulation, a
  held request body is credited on receipt). Enforced
  as a constraint on the attribute and clamped again when the setting is
  read, so a row stored before the maximum existed is bounded too.
  """
  @spec body_inspect_max_bytes_ceiling() :: pos_integer()
  def body_inspect_max_bytes_ceiling, do: 2_097_152

  @doc """
  The most of a body held in memory where it cannot spool: 16 MiB.

  A pipeline's `body_max_bytes` goes up to the instance's ceiling
  (`Proxy.HeldDiskBudget.body_max_bytes/0`, which 0 means): a held body
  past the spool threshold is written to disk (`Proxy.BodySpool`) and sent
  to an HTTP/2 peer paced by its window. Three things still hold bytes in
  memory, and this bounds them:

    * a hold that cannot spool (a mock's answer, the preview's recorded
      body, a bridge started without a spool): a hold at the ceiling there
      is this large (`BodyRewrite.rewrite/7`, `Pipelines.Preview`);
    * a body over a limit that bypasses: what was read of it goes on from
      memory, so a limit of 0 or above this must refuse (`Pipeline`'s
      `over_limit` validation);
    * one input chunk of a compressed body decoded into a spool may not
      inflate past this (a decompression bomb).
  """
  @spec in_memory_hold_max_bytes() :: pos_integer()
  def in_memory_hold_max_bytes, do: 16_777_216

  @doc """
  The token a masked value is replaced with: `"**********"`
  (`DataMasker.mask_value/0`). It lives here, in a module with no
  dependencies, because callers match on it in patterns and so read it at
  compile time.
  """
  @spec mask_value() :: String.t()
  def mask_value, do: "**********"

  @doc """
  Workers per streaming HTTP/1.1 pool key when the tenant sets no
  `streaming_h1_pool_size`: 16 (`Proxy.Streaming.H1ConnectionPool`).
  """
  @spec streaming_h1_pool_size() :: pos_integer()
  def streaming_h1_pool_size, do: 16

  @doc """
  HTTP/1.1 connections a reverse site keeps to its own upstream when the site
  sets no `upstream_pool_size`: 64. The site's pool is its own
  (`Proxy.Streaming.H1ConnectionPool`), and one origin carries all of the
  site's traffic, so it is larger than a forward host's 16. Connections are
  dialed when a request needs one, so a pool holds 64 only once the load
  has needed them; an idle one then stays open until the upstream closes
  it, a checkout finds it idle past the tenant's `http1_idle_timeout_ms`,
  or `H1PoolSweeper` closes the pool after a minute without a request.
  """
  @spec reverse_site_upstream_pool_size() :: pos_integer()
  def reverse_site_upstream_pool_size, do: 64

  @doc """
  The largest `upstream_http2_connections` a reverse site may set: 50, the
  tenant's own `http2_max_connections_per_host` limit. A site that sets none
  takes the tenant's value.
  """
  @spec reverse_site_upstream_http2_connections_max() :: pos_integer()
  def reverse_site_upstream_http2_connections_max, do: 50

  @doc "The largest `upstream_pool_size` a reverse site may set."
  @spec reverse_site_upstream_pool_size_max() :: pos_integer()
  def reverse_site_upstream_pool_size_max, do: 1_024

  @doc """
  Default `spool_threshold_bytes`: 1 MiB. Above it, a body a pipeline holds
  for its body steps is written to the body storage directory while they
  run (`Proxy.BodySpool`); at or below it the body stays in memory.
  """
  @spec spool_threshold_bytes() :: pos_integer()
  def spool_threshold_bytes, do: 1_048_576

  @doc """
  Smallest value a tenant may set for `spool_threshold_bytes`: 64 KiB, the
  inline threshold (`BodyStorage.inline_threshold/0`) below which a body
  step runs in the exchange's own process.
  """
  @spec spool_threshold_min_bytes() :: pos_integer()
  def spool_threshold_min_bytes, do: 65_536

  @doc """
  Largest value a tenant or a Configuration step may set for
  `spool_threshold_bytes`: 1 GiB. A sanity bound, not a memory budget: it
  keeps a typo from turning spooling off.
  """
  @spec spool_threshold_max_bytes() :: pos_integer()
  def spool_threshold_max_bytes, do: 1_073_741_824

  @doc """
  Largest value a tenant may set for `body_match_max_bytes`: 1 MiB.

  The request body is held in memory, up to this size, before the request
  is forwarded. Enforced as a constraint on the attribute and clamped when
  the setting is read.
  """
  @spec body_match_max_bytes_ceiling() :: pos_integer()
  def body_match_max_bytes_ceiling, do: 1_048_576

  @doc """
  How many prepared Script states (`Plugins.Script.Cache`) a tenant keeps
  by default: 256. Also the limit for calls without a tenant.
  """
  @spec script_cache_max_entries() :: pos_integer()
  def script_cache_max_entries, do: 256

  @doc """
  Largest value a tenant may set for `script_cache_max_entries`: 2,048.
  A prepared state is about 25 KB for a short script and is held for the
  life of the entry, so this bounds what one tenant keeps in memory.
  """
  @spec script_cache_max_entries_ceiling() :: pos_integer()
  def script_cache_max_entries_ceiling, do: 2_048

  @doc """
  Get all default settings as a map.
  Returns an empty map if no defaults are configured.
  """
  def all do
    Application.get_env(:alternera, :default_settings, %{})
  end

  @doc """
  Get default value for a specific setting field.
  Returns nil if the field is not configured.
  """
  def get(field) when is_atom(field) do
    all() |> Map.get(field)
  end

  # Masking defaults

  @doc "Get default mask headers list"
  def mask_headers, do: get(:mask_headers) || []

  @doc """
  Get default list of response headers stripped when a mock is created.

  Applied at creation, not at serve time — see
  `Alternera.Testing.TestFromExchange.response_headers/3`.
  """
  def strip_mock_response_headers, do: get(:strip_mock_response_headers) || []

  @doc "Get default mask query params list"
  def mask_query_params, do: get(:mask_query_params) || []

  @doc "Get default mask body patterns list"
  def mask_body_patterns, do: get(:mask_body_patterns) || []

  @doc "Get default assistant data access level (`:config_only`, `:masked` or `:unmasked`)"
  def assistant_data_access, do: get(:assistant_data_access) || :config_only

  # Redaction defaults

  @doc "Get default redact headers list"
  def redact_headers, do: get(:redact_headers) || []

  @doc "Get default redact query params list"
  def redact_query_params, do: get(:redact_query_params) || []

  @doc "Get default redact body patterns list"
  def redact_body_patterns, do: get(:redact_body_patterns) || []

  # Other settings defaults

  @doc "Get default ignored hosts list"
  def ignored_hosts, do: get(:ignored_hosts) || []

  @doc "Get default SSL skip verification hostnames list"
  def ssl_skip_verification_hostnames, do: get(:ssl_skip_verification_hostnames) || []

  @doc "Get default cleanup interval in hours"
  def cleanup_interval_hours, do: get(:cleanup_interval_hours) || 1

  @doc """
  Default number of compiled pipeline/mock/spy versions kept per tenant and kind
  by `Alternera.CompiledVersionPruner` (0 = keep every version).
  """
  def compiled_versions_to_keep, do: get(:compiled_versions_to_keep) || 200

  # Partition-based retention (hours/days/weeks/months)
  # Configured via environment variables in config/runtime.exs:
  #   RETENTION_MIN_WEEKS, RETENTION_MAX_WEEKS, RETENTION_DEFAULT_WEEKS

  @doc """
  Get minimum retention allowed for any tenant.
  Configured via RETENTION_MIN_WEEKS environment variable.
  Default: 0 (0 = keep forever / automatic retention disabled).
  """
  @spec retention_min() :: non_neg_integer()
  def retention_min do
    get_retention_config(:min_weeks, 0)
  end

  @doc """
  Get maximum weekly retention allowed for any tenant.
  Configured via RETENTION_MAX_WEEKS environment variable.
  Default: 12
  """
  @spec retention_max() :: pos_integer()
  def retention_max do
    get_retention_config(:max_weeks, 12)
  end

  @doc """
  Get default weekly retention for new tenants.
  Configured via RETENTION_DEFAULT_WEEKS environment variable.
  Default: 4
  """
  @spec retention_default() :: pos_integer()
  def retention_default do
    get_retention_config(:default_weeks, 4)
  end

  @doc """
  Get default weekly retention for WebSocket sessions.
  Configured via WEBSOCKET_RETENTION_DEFAULT_WEEKS environment variable.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  """
  @spec websocket_retention_default() :: pos_integer()
  def websocket_retention_default do
    get_retention_config(:websocket_default_weeks, retention_default())
  end

  @doc """
  Get default weekly retention for pipeline executions.
  Configured via PIPELINE_EXECUTIONS_RETENTION_DEFAULT_WEEKS environment variable.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  """
  @spec pipeline_executions_retention_default() :: pos_integer()
  def pipeline_executions_retention_default do
    get_retention_config(:pipeline_executions_default_weeks, retention_default())
  end

  @doc """
  Get default weekly retention for test executions.
  Configured via TEST_EXECUTIONS_RETENTION_DEFAULT_WEEKS environment variable.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  """
  @spec test_executions_retention_default() :: pos_integer()
  def test_executions_retention_default do
    get_retention_config(:test_executions_default_weeks, retention_default())
  end

  @doc """
  Get default weekly retention for passthrough stats.
  Configured via PASSTHROUGH_STATS_RETENTION_DEFAULT_WEEKS environment variable.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  """
  @spec passthrough_stats_retention_default() :: pos_integer()
  def passthrough_stats_retention_default do
    get_retention_config(:passthrough_stats_default_weeks, retention_default())
  end

  @doc """
  Get default weekly retention for certificate errors.
  Configured via CERTIFICATE_ERRORS_RETENTION_DEFAULT_WEEKS environment variable.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  """
  @spec certificate_errors_retention_default() :: pos_integer()
  def certificate_errors_retention_default do
    get_retention_config(:certificate_errors_default_weeks, retention_default())
  end

  @doc """
  Get default weekly retention for performance metrics.
  Configured via PERFORMANCE_METRICS_RETENTION_DEFAULT_WEEKS environment variable.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  """
  @spec performance_metrics_retention_default() :: pos_integer()
  def performance_metrics_retention_default do
    get_retention_config(:performance_metrics_default_weeks, retention_default())
  end

  @doc """
  Get default weekly retention for inbound connections.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  """
  @spec inbound_connections_retention_default() :: pos_integer()
  def inbound_connections_retention_default do
    get_retention_config(:inbound_connections_default_weeks, retention_default())
  end

  @doc """
  Get default weekly retention for outbound connections.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  """
  @spec outbound_connections_retention_default() :: pos_integer()
  def outbound_connections_retention_default do
    get_retention_config(:outbound_connections_default_weeks, retention_default())
  end

  # ---- Hourly retention ----

  @doc "Get minimum retention hours allowed. Default: 0"
  @spec retention_min_hours() :: non_neg_integer()
  def retention_min_hours, do: get_retention_config(:min_hours, 0)

  @doc """
  Get maximum retention hours allowed. Default: 336 (14 days)

  Each hour is a partition of its own in six tables, and a query that cannot
  prune takes a lock on every one of them and on each of its indexes: 14 days of
  `http_exchanges` are about 3,500 locks, of the 6,400 a PostgreSQL server
  with default settings has for all its connections together.
  """
  @spec retention_max_hours() :: pos_integer()
  def retention_max_hours, do: get_retention_config(:max_hours, 336)

  @doc "Get default retention hours for new hourly tenants. Default: 168 (7 days)"
  @spec retention_default_hours() :: pos_integer()
  def retention_default_hours, do: get_retention_config(:default_hours, 168)

  # ---- Daily retention ----

  @doc "Get minimum retention days allowed. Default: 0"
  @spec retention_min_days() :: non_neg_integer()
  def retention_min_days, do: get_retention_config(:min_days, 0)

  @doc "Get maximum retention days allowed. Default: 365"
  @spec retention_max_days() :: pos_integer()
  def retention_max_days, do: get_retention_config(:max_days, 365)

  @doc "Get default retention days for new daily tenants. Default: 30"
  @spec retention_default_days() :: pos_integer()
  def retention_default_days, do: get_retention_config(:default_days, 30)

  # ---- Monthly retention ----

  @doc "Get minimum retention months allowed. Default: 0"
  @spec retention_min_months() :: non_neg_integer()
  def retention_min_months, do: get_retention_config(:min_months, 0)

  @doc "Get maximum retention months allowed. Default: 24"
  @spec retention_max_months() :: pos_integer()
  def retention_max_months, do: get_retention_config(:max_months, 24)

  @doc "Get default retention months for new monthly tenants. Default: 1"
  @spec retention_default_months() :: pos_integer()
  def retention_default_months, do: get_retention_config(:default_months, 1)

  # ---- Interval-aware accessors ----

  @doc "Get min/max/default retention for a given interval."
  @spec retention_bounds(atom()) :: {non_neg_integer(), pos_integer()}
  def retention_bounds(:hour), do: {retention_min_hours(), retention_max_hours()}
  def retention_bounds(:day), do: {retention_min_days(), retention_max_days()}
  def retention_bounds(:month), do: {retention_min_months(), retention_max_months()}
  def retention_bounds(_week), do: {retention_min(), retention_max()}

  @spec retention_default_for(atom()) :: pos_integer()
  def retention_default_for(:hour), do: retention_default_hours()
  def retention_default_for(:day), do: retention_default_days()
  def retention_default_for(:month), do: retention_default_months()
  def retention_default_for(_week), do: retention_default()

  defp get_retention_config(key, default) do
    case Application.get_env(:alternera, :retention) do
      nil -> default
      config -> Keyword.get(config, key, default)
    end
  end

  @doc """
  Get all defaults for a specific section.
  Useful for bulk loading defaults for a settings section.

  ## Sections

  - `:masking` - mask_headers, mask_query_params, mask_body_patterns, assistant_data_access
  - `:redaction` - redact_headers, redact_query_params, redact_body_patterns
  - `:retention` - all *_retention fields
  - `:network` - ignored_hosts, ssl_skip_verification_hostnames
  """
  def section(:masking) do
    %{
      mask_headers: mask_headers(),
      mask_query_params: mask_query_params(),
      mask_body_patterns: mask_body_patterns(),
      assistant_data_access: assistant_data_access()
    }
  end

  def section(:redaction) do
    %{
      redact_headers: redact_headers(),
      redact_query_params: redact_query_params(),
      redact_body_patterns: redact_body_patterns()
    }
  end

  def section(:retention) do
    %{
      http_exchanges_retention: retention_default(),
      websocket_sessions_retention: websocket_retention_default(),
      pipeline_executions_retention: pipeline_executions_retention_default(),
      test_executions_retention: test_executions_retention_default(),
      passthrough_stats_retention: passthrough_stats_retention_default(),
      certificate_errors_retention: certificate_errors_retention_default(),
      performance_metrics_retention: performance_metrics_retention_default(),
      inbound_connections_retention: inbound_connections_retention_default(),
      outbound_connections_retention: outbound_connections_retention_default(),
      cleanup_interval_hours: cleanup_interval_hours()
    }
  end

  def section(:network) do
    %{
      ignored_hosts: ignored_hosts(),
      ssl_skip_verification_hostnames: ssl_skip_verification_hostnames()
    }
  end

  def section(:pool_tuning) do
    pool_defaults()
  end

  def section(:storage_tuning) do
    %{
      body_max_size_bytes: body_max_size_bytes(),
      websocket_max_body_size_bytes: websocket_max_body_size_bytes()
    }
  end

  def section(_), do: %{}

  # Pool tuning defaults
  # Precedence: :outbound config (env var overrides) -> :proxy_defaults (config.exs)
  # Tenant-specific overrides are applied separately by the Settings module.

  @doc """
  Get all pool tuning defaults as a map.
  Used by Settings module to merge with tenant-specific overrides.

  Reads from :outbound config first (which may contain env var overrides),
  then falls back to :proxy_defaults (the single source of truth in config.exs).
  """
  def pool_defaults do
    # Runtime overrides from env vars (may be empty if no env vars set).
    # `ScopedEnv`, like `:inbound` below, so a test can pin a timeout or the
    # body floor for its own process tree; outside the test build it is
    # `Application.get_env/3`.
    outbound_config = Alternera.ScopedEnv.get(:outbound, [])
    inbound_config = Alternera.ScopedEnv.get(:inbound, [])
    # Base defaults from config.exs
    proxy_defaults = Application.get_env(:alternera, :proxy_defaults, [])

    %{
      # The streaming H1 pool's worker count per key; no env var, the
      # constant above is the single default.
      streaming_h1_pool_size: streaming_h1_pool_size(),
      http1_pool_timeout_ms:
        Keyword.get(
          outbound_config,
          :http1_pool_timeout_ms,
          Keyword.get(proxy_defaults, :outbound_http1_pool_timeout_ms, 5_000)
        ),
      http1_idle_timeout_ms:
        Keyword.get(
          outbound_config,
          :http1_idle_timeout_ms,
          Keyword.get(proxy_defaults, :outbound_http1_idle_timeout_ms, 10_000)
        ),
      http2_max_connections_per_host:
        Keyword.get(
          outbound_config,
          :http2_max_connections_per_host,
          Keyword.get(proxy_defaults, :outbound_http2_max_connections_per_host, 20)
        ),
      http2_busy_threshold:
        Keyword.get(
          outbound_config,
          :http2_busy_threshold,
          Keyword.get(proxy_defaults, :outbound_http2_busy_threshold, 0.8)
        ),
      http2_fallback_to_http1:
        Keyword.get(
          outbound_config,
          :http2_fallback_to_http1,
          Keyword.get(proxy_defaults, :outbound_http2_fallback_to_http1, true)
        ),
      http2_idle_timeout_ms:
        Keyword.get(
          outbound_config,
          :http2_idle_timeout_ms,
          Keyword.get(proxy_defaults, :outbound_http2_idle_timeout_ms, 30_000)
        ),
      read_timeout_ms:
        Keyword.get(
          outbound_config,
          :read_timeout_ms,
          Keyword.get(proxy_defaults, :outbound_read_timeout_ms, 30_000)
        ),
      # Inbound setting — read from :inbound config (env var override), not :outbound.
      # Bytes per second the client must sustain while the proxy waits on it
      # (Apache mod_reqtimeout MinRate). 0 disables the floor.
      inbound_body_min_rate_bytes_per_sec:
        Keyword.get(
          inbound_config,
          :body_min_rate_bytes_per_sec,
          Keyword.get(proxy_defaults, :inbound_body_min_rate_bytes_per_sec, 500)
        ),
      upstream_connect_timeout_ms:
        Keyword.get(
          outbound_config,
          :upstream_connect_timeout_ms,
          Keyword.get(proxy_defaults, :outbound_connect_timeout_ms, 10_000)
        ),
      # Inbound setting — read from :inbound config (env var overrides), not :outbound
      inbound_http2_max_concurrent_streams:
        Keyword.get(
          inbound_config,
          :http2_max_concurrent_streams,
          Keyword.get(proxy_defaults, :inbound_http2_max_concurrent_streams, 128)
        )
    }
  end

  @doc "Get default HTTP/1.1 connection idle timeout in ms"
  def http1_idle_timeout_ms, do: pool_defaults().http1_idle_timeout_ms

  @doc "Get default inbound request-body rate floor in bytes per second (0 = disabled)"
  def inbound_body_min_rate_bytes_per_sec,
    do: pool_defaults().inbound_body_min_rate_bytes_per_sec

  @doc "Get default inbound HTTP/2 max concurrent streams"
  def inbound_http2_max_concurrent_streams,
    do: pool_defaults().inbound_http2_max_concurrent_streams

  # Monitor defaults

  @doc "Default maximum rows the monitor will scan when column filters are active"
  def monitor_max_scan_rows, do: 1_000_000

  @doc """
  Default largest result set the Search page sorts by a column other than
  Timestamp.
  Read from `:proxy_defaults` `sort_row_threshold` at call time, through
  `ScopedEnv` so a test can lower it for its own process tree.
  """
  def search_sort_row_threshold do
    Alternera.ScopedEnv.get(:proxy_defaults, [])
    |> Keyword.get(:sort_row_threshold, 100_000)
  end

  # Pipeline Store and cache defaults (spec 062)

  @doc "Default time to live of a Store or cache entry in seconds (0 = never)"
  def store_default_ttl_seconds, do: 300

  @doc "Default most entries one named store holds"
  def store_max_entries, do: 10_000

  @doc "Default largest single Store value in bytes"
  def store_max_value_bytes, do: 1_048_576

  @doc "Default most bytes all stores of a tenant hold together on one instance"
  def store_tenant_max_bytes, do: 67_108_864

  @doc "Default most entries all stores of a tenant hold together"
  def store_tenant_max_entries, do: 100_000

  @doc "Default largest response body a cache keeps, in bytes"
  def cache_max_body_bytes, do: 52_428_800

  @doc "Default size above which a cached response body goes to a file, in bytes"
  def cache_spill_threshold_bytes, do: 262_144

  @doc "Default time a request waits for another filling the same cache entry, in ms"
  def cache_wait_ms, do: 5_000

  @doc "Default most runs a tenant's Async steps have in flight at once on one node"
  def max_async_runs, do: 50

  # Body storage defaults

  @doc "Body size threshold for inline DB storage vs file storage (bytes)"
  def body_inline_threshold_bytes do
    proxy_defaults = Application.get_env(:alternera, :proxy_defaults, [])
    Keyword.get(proxy_defaults, :body_inline_threshold_bytes, 65_536)
  end

  @doc "Maximum body size to store (bytes)"
  def body_max_size_bytes do
    proxy_defaults = Application.get_env(:alternera, :proxy_defaults, [])
    Keyword.get(proxy_defaults, :body_max_size_bytes, 104_857_600)
  end

  @doc """
  Output ceiling for storage-side body decompression AND the size past which
  a staged (spilled-to-disk) body is not read back into memory for the
  decompress/redact pipeline: it is stored verbatim, or redacted in its file
  under body patterns (`DataRedactor.StagedFile`). Bounds the gzip-bomb /
  whole-body-in-RAM exposure on the recording path
  (docs/design/WS_RECORDER_DROP_RETHINK.md audit). Default 32 MiB.
  """
  def max_decompressed_body_bytes do
    proxy_defaults = Application.get_env(:alternera, :proxy_defaults, [])
    Keyword.get(proxy_defaults, :max_decompressed_body_bytes, 33_554_432)
  end

  @doc "Maximum WebSocket message body size to store (bytes)"
  def websocket_max_body_size_bytes do
    proxy_defaults = Application.get_env(:alternera, :proxy_defaults, [])
    Keyword.get(proxy_defaults, :websocket_max_body_size_bytes, 104_857_600)
  end

  @doc "Maximum WebSocket sessions tracked in memory"
  def websocket_max_in_memory_sessions do
    proxy_defaults = Application.get_env(:alternera, :proxy_defaults, [])
    Keyword.get(proxy_defaults, :websocket_max_in_memory_sessions, 10_000)
  end

  # Cache TTL defaults

  @doc "Get a cache TTL value by key"
  def cache_ttl(key, default \\ nil) do
    config = Application.get_env(:alternera, :cache_ttls, [])
    Keyword.get(config, key, default)
  end

  def auth_cache_ttl_ms, do: cache_ttl(:auth_cache_ttl_ms, 300_000)
  def api_key_cache_ttl_ms, do: cache_ttl(:api_key_cache_ttl_ms, 60_000)
  def client_api_key_cache_ttl_ms, do: cache_ttl(:client_api_key_cache_ttl_ms, 30_000)
  def client_jwks_cache_ttl_ms, do: cache_ttl(:client_jwks_cache_ttl_ms, 600_000)
  def client_jwks_max_stale_ms, do: cache_ttl(:client_jwks_max_stale_ms, 3_600_000)
  def settings_refresh_ms, do: cache_ttl(:settings_refresh_ms, 300_000)
  def tenant_membership_cache_ttl_ms, do: cache_ttl(:tenant_membership_cache_ttl_ms, 300_000)
  # Short-lived memoization of DB records while rendering monitor rows
  # (client / tenant / rule lookups). Kept small so renamed records refresh
  # quickly in the monitor UI.
  def monitor_record_cache_ttl_ms, do: cache_ttl(:monitor_record_cache_ttl_ms, 30_000)

  # Exchange buffer defaults

  @doc "Get exchange buffer config value"
  def exchange_buffer(key, default \\ nil) do
    config = Application.get_env(:alternera, :exchange_buffer, [])
    Keyword.get(config, key, default)
  end

  @doc "Get connection buffer config value"
  def connection_buffer(key, default \\ nil) do
    :alternera
    |> Application.get_env(:connection_buffer, [])
    |> Keyword.get(key, default)
  end

  # WebSocket message buffer defaults

  @doc "Get websocket message buffer config value"
  def websocket_message_buffer(key, default \\ nil) do
    config = Application.get_env(:alternera, :websocket_message_buffer, [])
    Keyword.get(config, key, default)
  end

  # WebSocket session buffer defaults

  @doc "Get websocket session buffer config value"
  def websocket_session_buffer(key, default \\ nil) do
    config = Application.get_env(:alternera, :websocket_session_buffer, [])
    Keyword.get(config, key, default)
  end

  # Monitoring defaults

  @doc "Get monitoring config value"
  def monitoring(key, default \\ nil) do
    config = Application.get_env(:alternera, :monitoring, [])
    Keyword.get(config, key, default)
  end

  # Pool internals defaults

  @doc "Get pool internals config value"
  def pool_internal(key, default \\ nil) do
    config = Application.get_env(:alternera, :pool_internals, [])
    Keyword.get(config, key, default)
  end

  # Server listener defaults
  # These are config-file-only (not runtime-overridable via env vars) — changing requires a redeploy.

  @doc "Proxy listen port"
  def server_port, do: proxy_setting(:port, 8888)

  @doc "Number of Ranch acceptor workers"
  def server_accept_workers, do: proxy_setting(:accept_workers, 10)

  @doc "TCP listen backlog — queued connections before the app accepts them"
  def server_backlog, do: proxy_default(:backlog, 1024)

  @doc "Hard cap on simultaneous proxy connections"
  def server_max_connections, do: proxy_default(:max_connections, 5000)

  @doc """
  How long the proxy will wait for in-flight connections to drain during
  graceful shutdown before force-killing them. Applied to all protocols
  (HTTP/1.1, HTTPS, HTTP/2, HTTP/2-TLS, WebSocket).
  """
  def shutdown_drain_seconds, do: proxy_setting(:shutdown_drain_seconds, 10)

  @doc """
  How long `Alternera.Application.prep_stop/1` holds on SIGTERM *before*
  the supervision tree comes down, with the node marked draining.

  Distinct from `shutdown_drain_seconds/0`, and they run back to back:

    * this hold happens while Phoenix is still serving, so `GET /up` can
      actually answer 503 and the load balancer can stop sending new
      connections — size it to a few LB check intervals (HAProxy default
      `inter 2s` with `fall 3` needs ~6s to mark a server down);
    * `shutdown_drain_seconds/0` then bounds how long the closing listener
      waits for connections already in flight.

  Defaults to 0 — no hold. A hold is only useful behind a load balancer that
  polls `/up`, and paying it on every local `mix phx.server` restart and at
  the end of every test run would be a tax for nothing. Set
  `ALTERNERA_SHUTDOWN_DRAIN_HOLD_SECONDS` in the deployments that have
  one, and keep the orchestrator's stop grace period above
  hold + drain + 5s.
  """
  def shutdown_drain_hold_seconds, do: proxy_setting(:shutdown_drain_hold_seconds, 0)

  # Reads from :proxy config (env var overrides) with :proxy_defaults fallback.
  defp proxy_setting(key, default) do
    proxy_config = Application.get_env(:alternera, :proxy, [])
    proxy_defaults = Application.get_env(:alternera, :proxy_defaults, [])
    Keyword.get(proxy_config, key, Keyword.get(proxy_defaults, key, default))
  end

  # Reads only from :proxy_defaults (config.exs). Used for config-file-only keys
  # that have no env var overrides — avoids accidentally picking up stray keys from :proxy.
  defp proxy_default(key, default) do
    proxy_defaults = Application.get_env(:alternera, :proxy_defaults, [])
    Keyword.get(proxy_defaults, key, default)
  end

  # Connection admission defaults (DoS protection)

  @doc """
  Max connections holding a handshake token — the transient phase right after
  accept, bounding how many unclassified connections can pile up at once.

  On the forward port the token is released once the first bytes are
  classified, before any TLS handshake on the TLS leg; the reverse TLS
  listener holds it through its handshake. 1000 rather than the original 500
  because 500 refused connections in a measured burst of 1000 on the secure
  forward-proxy ingress; see the note in `config/config.exs` and
  docs/SECURE_INGRESS.md.
  """
  def max_pending_handshakes, do: proxy_setting(:max_pending_handshakes, 1_000)

  @doc "System-wide connection cap across all tenants"
  def max_total_connections, do: proxy_setting(:max_total_connections, 5_000)

  @doc "Per-IP connection limit — prevents a single client from consuming all capacity"
  # Fallback must match config.exs's `max_connections_per_ip` and stay well below
  # `max_total_connections` — an equal value makes the per-IP limiter unreachable
  # because the node cap refuses first. See the comment in config/config.exs.
  def max_connections_per_ip, do: proxy_setting(:max_connections_per_ip, 1_000)

  # Auth rate limiting defaults

  @doc "Failed auth attempts before blocking an IP"
  def failed_auth_max_attempts, do: proxy_setting(:failed_auth_max_attempts, 10)

  @doc "How long a blocked IP stays blocked after too many failed auth attempts (ms)"
  def failed_auth_block_duration_ms, do: proxy_setting(:failed_auth_block_duration_ms, 60_000)

  @doc "How often the auth rate limiter cleans up expired block entries (ms)"
  def failed_auth_cleanup_interval_ms, do: proxy_setting(:failed_auth_cleanup_interval_ms, 60_000)

  @doc "Number of bytes included in body preview for real-time monitoring. Full body is loaded on demand."
  def body_preview_size do
    proxy_defaults = Application.get_env(:alternera, :proxy_defaults, [])
    Keyword.get(proxy_defaults, :body_preview_size, 1024)
  end

  # LiveView configuration

  @doc """
  Get the delay before allowing LiveView hibernation when tab becomes hidden.

  This prevents rapid hibernate/wake cycles when users quickly switch tabs.
  Returns 0 for immediate hibernation.

  Configured via `:liveview_hibernate_delay_ms` in application config.
  Default: 5000ms (5 seconds)
  """
  @spec liveview_hibernate_delay_ms() :: non_neg_integer()
  def liveview_hibernate_delay_ms do
    Application.get_env(:alternera, :liveview_hibernate_delay_ms, 5_000)
  end
end

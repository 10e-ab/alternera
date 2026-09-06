defmodule ReactiveProxy.Settings.Defaults do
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
  | `:pool_internals`                    | Pool sweep, lock backoff, HTTP/2 queue polling       |
  | `:retention`                         | Partition-based data retention (days/weeks/months)               |
  | `:liveview_hibernate_delay_ms`       | LiveView tab-switch hibernation delay                |

  ## Usage

      # Type-safe accessor (preferred)
      Defaults.http1_pool_size()

      # Section-based bulk load
      Defaults.section(:pool_tuning)

      # Generic key lookup for buffer configs
      Defaults.exchange_buffer(:flush_interval_ms, 1_000)
  """

  @doc """
  Get all default settings as a map.
  Returns an empty map if no defaults are configured.
  """
  def all do
    Application.get_env(:reactive_proxy, :default_settings, %{})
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
  `ReactiveProxy.Testing.TestFromExchange.response_headers/3`.
  """
  def strip_mock_response_headers, do: get(:strip_mock_response_headers) || []

  @doc "Get default mask query params list"
  def mask_query_params, do: get(:mask_query_params) || []

  @doc "Get default mask body patterns list"
  def mask_body_patterns, do: get(:mask_body_patterns) || []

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

  @doc "Get default recording mode"
  def recording_mode, do: get(:recording_mode) || :record_all

  @doc "Get default outbound protocol preference for HTTP connections to backend servers"
  def outbound_protocol_preference, do: get(:outbound_protocol_preference) || :http1

  @doc "Get default cleanup interval in hours"
  def cleanup_interval_hours, do: get(:cleanup_interval_hours) || 1

  @doc """
  Default number of compiled rule/mock/spy versions kept per tenant and kind
  by `ReactiveProxy.CompiledVersionPruner` (0 = keep every version).
  """
  def compiled_versions_to_keep, do: get(:compiled_versions_to_keep) || 200

  # Partition-based retention (days/weeks/months)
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
  Get default weekly retention for rule executions.
  Configured via RULE_EXECUTIONS_RETENTION_DEFAULT_WEEKS environment variable.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  """
  @spec rule_executions_retention_default() :: pos_integer()
  def rule_executions_retention_default do
    get_retention_config(:rule_executions_default_weeks, retention_default())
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
  def retention_bounds(:day), do: {retention_min_days(), retention_max_days()}
  def retention_bounds(:month), do: {retention_min_months(), retention_max_months()}
  def retention_bounds(_week), do: {retention_min(), retention_max()}

  @spec retention_default_for(atom()) :: pos_integer()
  def retention_default_for(:day), do: retention_default_days()
  def retention_default_for(:month), do: retention_default_months()
  def retention_default_for(_week), do: retention_default()

  defp get_retention_config(key, default) do
    case Application.get_env(:reactive_proxy, :retention) do
      nil -> default
      config -> Keyword.get(config, key, default)
    end
  end

  @doc """
  Get all defaults for a specific section.
  Useful for bulk loading defaults for a settings section.

  ## Sections

  - `:masking` - mask_headers, mask_query_params, mask_body_patterns
  - `:redaction` - redact_headers, redact_query_params, redact_body_patterns
  - `:retention` - all *_retention fields
  - `:network` - ignored_hosts, ssl_skip_verification_hostnames
  """
  def section(:masking) do
    %{
      mask_headers: mask_headers(),
      mask_query_params: mask_query_params(),
      mask_body_patterns: mask_body_patterns()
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
      rule_executions_retention: rule_executions_retention_default(),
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
    # Runtime overrides from env vars (may be empty if no env vars set)
    outbound_config = Application.get_env(:reactive_proxy, :outbound, [])
    # Base defaults from config.exs
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])

    %{
      http1_pool_size:
        Keyword.get(
          outbound_config,
          :http1_pool_size,
          Keyword.get(proxy_defaults, :outbound_http1_pool_size, 20)
        ),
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
      http2_call_timeout_ms:
        Keyword.get(
          outbound_config,
          :http2_call_timeout_ms,
          Keyword.get(proxy_defaults, :outbound_http2_call_timeout_ms, 30_000)
        ),
      http2_queue_timeout_ms:
        Keyword.get(
          outbound_config,
          :http2_queue_timeout_ms,
          Keyword.get(proxy_defaults, :outbound_http2_queue_timeout_ms, 2_000)
        ),
      http2_retry_max_attempts:
        Keyword.get(
          outbound_config,
          :http2_retry_max_attempts,
          Keyword.get(proxy_defaults, :outbound_http2_retry_max_attempts, 3)
        ),
      http2_retry_wait_increment_ms:
        Keyword.get(
          outbound_config,
          :http2_retry_wait_increment_ms,
          Keyword.get(proxy_defaults, :outbound_http2_retry_wait_increment_ms, 1_000)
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
          Keyword.get(proxy_defaults, :outbound_http2_idle_timeout_ms, 120_000)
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
          Application.get_env(:reactive_proxy, :inbound, []),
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
          Application.get_env(:reactive_proxy, :inbound, []),
          :http2_max_concurrent_streams,
          Keyword.get(proxy_defaults, :inbound_http2_max_concurrent_streams, 128)
        )
    }
  end

  # Convenience wrappers for individual pool settings.
  #
  # ⚠ PERFORMANCE NOTE: Each wrapper calls pool_defaults/0, which rebuilds the
  # full 13-key map (~2 Application.get_env reads + map construction) on every call.
  #
  # - For ONE setting at init/startup time: these wrappers are fine.
  # - For MULTIPLE settings: call pool_defaults/0 once and destructure.
  # - For hot paths (per-request/per-frame): cache in GenServer state or persistent_term.
  #
  # Currently all callers are in pool init/startup code (not hot paths).

  @doc "Get default HTTP/1.1 pool size per host"
  def http1_pool_size, do: pool_defaults().http1_pool_size

  @doc "Get default HTTP/1.1 pool checkout timeout in ms"
  def http1_pool_timeout_ms, do: pool_defaults().http1_pool_timeout_ms

  @doc "Get default HTTP/1.1 connection idle timeout in ms"
  def http1_idle_timeout_ms, do: pool_defaults().http1_idle_timeout_ms

  @doc "Get default max HTTP/2 connections per host"
  def http2_max_connections_per_host, do: pool_defaults().http2_max_connections_per_host

  @doc "Get default HTTP/2 busy threshold (0.0-1.0)"
  def http2_busy_threshold, do: pool_defaults().http2_busy_threshold

  @doc "Get default HTTP/2 pool call timeout in ms"
  def http2_call_timeout_ms, do: pool_defaults().http2_call_timeout_ms

  @doc "Get default HTTP/2 queue timeout in ms"
  def http2_queue_timeout_ms, do: pool_defaults().http2_queue_timeout_ms

  @doc "Get default HTTP/2 retry max attempts"
  def http2_retry_max_attempts, do: pool_defaults().http2_retry_max_attempts

  @doc "Get default HTTP/2 retry wait increment in ms"
  def http2_retry_wait_increment_ms, do: pool_defaults().http2_retry_wait_increment_ms

  @doc "Get default HTTP/2 fallback to HTTP/1.1 setting"
  def http2_fallback_to_http1, do: pool_defaults().http2_fallback_to_http1

  @doc "Get default read timeout in ms"
  def read_timeout_ms, do: pool_defaults().read_timeout_ms

  @doc "Get default inbound request-body rate floor in bytes per second (0 = disabled)"
  def inbound_body_min_rate_bytes_per_sec,
    do: pool_defaults().inbound_body_min_rate_bytes_per_sec

  @doc "Get default HTTP/2 idle timeout in ms"
  def http2_idle_timeout_ms, do: pool_defaults().http2_idle_timeout_ms

  @doc "Get default inbound HTTP/2 max concurrent streams"
  def inbound_http2_max_concurrent_streams,
    do: pool_defaults().inbound_http2_max_concurrent_streams

  @doc "Get default upstream connect (TCP/TLS/H2 handshake) timeout in ms"
  def upstream_connect_timeout_ms, do: pool_defaults().upstream_connect_timeout_ms

  # Monitor defaults

  @doc "Default maximum rows the monitor will scan when column filters are active"
  def monitor_max_scan_rows, do: 1_000_000

  # Body storage defaults

  @doc "Body size threshold for inline DB storage vs file storage (bytes)"
  def body_inline_threshold_bytes do
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])
    Keyword.get(proxy_defaults, :body_inline_threshold_bytes, 65_536)
  end

  @doc "Maximum body size to store (bytes)"
  def body_max_size_bytes do
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])
    Keyword.get(proxy_defaults, :body_max_size_bytes, 104_857_600)
  end

  @doc """
  Output ceiling for storage-side body decompression AND the size past which
  a staged (spilled-to-disk) body is stored verbatim instead of being read
  back into memory for the decompress/redact pipeline. Bounds the gzip-bomb /
  whole-body-in-RAM exposure on the recording path
  (docs/WS_RECORDER_DROP_RETHINK.md audit). Default 32 MiB.
  """
  def max_decompressed_body_bytes do
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])
    Keyword.get(proxy_defaults, :max_decompressed_body_bytes, 33_554_432)
  end

  @doc "Maximum WebSocket message body size to store (bytes)"
  def websocket_max_body_size_bytes do
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])
    Keyword.get(proxy_defaults, :websocket_max_body_size_bytes, 104_857_600)
  end

  @doc "Maximum WebSocket sessions tracked in memory"
  def websocket_max_in_memory_sessions do
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])
    Keyword.get(proxy_defaults, :websocket_max_in_memory_sessions, 10_000)
  end

  # Cache TTL defaults

  @doc "Get a cache TTL value by key"
  def cache_ttl(key, default \\ nil) do
    config = Application.get_env(:reactive_proxy, :cache_ttls, [])
    Keyword.get(config, key, default)
  end

  def auth_cache_ttl_ms, do: cache_ttl(:auth_cache_ttl_ms, 300_000)
  def api_key_cache_ttl_ms, do: cache_ttl(:api_key_cache_ttl_ms, 60_000)
  def settings_refresh_ms, do: cache_ttl(:settings_refresh_ms, 300_000)
  def tenant_membership_cache_ttl_ms, do: cache_ttl(:tenant_membership_cache_ttl_ms, 300_000)
  # Short-lived memoization of DB records while rendering monitor rows
  # (proxy user / tenant / rule lookups). Kept small so renamed records refresh
  # quickly in the monitor UI.
  def monitor_record_cache_ttl_ms, do: cache_ttl(:monitor_record_cache_ttl_ms, 30_000)

  # Exchange buffer defaults

  @doc "Get exchange buffer config value"
  def exchange_buffer(key, default \\ nil) do
    config = Application.get_env(:reactive_proxy, :exchange_buffer, [])
    Keyword.get(config, key, default)
  end

  # WebSocket message buffer defaults

  @doc "Get websocket message buffer config value"
  def websocket_message_buffer(key, default \\ nil) do
    config = Application.get_env(:reactive_proxy, :websocket_message_buffer, [])
    Keyword.get(config, key, default)
  end

  # WebSocket session buffer defaults

  @doc "Get websocket session buffer config value"
  def websocket_session_buffer(key, default \\ nil) do
    config = Application.get_env(:reactive_proxy, :websocket_session_buffer, [])
    Keyword.get(config, key, default)
  end

  # Monitoring defaults

  @doc "Get monitoring config value"
  def monitoring(key, default \\ nil) do
    config = Application.get_env(:reactive_proxy, :monitoring, [])
    Keyword.get(config, key, default)
  end

  # Pool internals defaults

  @doc "Get pool internals config value"
  def pool_internal(key, default \\ nil) do
    config = Application.get_env(:reactive_proxy, :pool_internals, [])
    Keyword.get(config, key, default)
  end

  # HTTP/2 handler defaults
  # These are config-file-only (no env var overrides), so we read only from
  # :proxy_defaults — intentionally bypassing proxy_setting/2's :proxy check.

  defp http2_handler_setting(key, default) do
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])
    Keyword.get(proxy_defaults, key, default)
  end

  @doc "HTTP/2 handler active message count before yielding"
  def http2_handler_active_message_count,
    do: http2_handler_setting(:http2_handler_active_message_count, 100)

  @doc "HTTP/2 handler max frames processed per yield"
  def http2_handler_max_frames_per_yield,
    do: http2_handler_setting(:http2_handler_max_frames_per_yield, 8)

  @doc "HTTP/2 handler max pending streams"
  def http2_handler_max_pending_streams,
    do: http2_handler_setting(:http2_handler_max_pending_streams, 100)

  @doc "HTTP/2 handler pending stream timeout in ms"
  def http2_handler_pending_stream_timeout_ms,
    do: http2_handler_setting(:http2_handler_pending_stream_timeout_ms, 5_000)

  @doc "HTTP/2 handler max drain completions per pass"
  def http2_handler_max_drain_per_pass,
    do: http2_handler_setting(:http2_handler_max_drain_per_pass, 64)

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
  How long `ReactiveProxy.Application.prep_stop/1` holds on SIGTERM *before*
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
  `REACTIVE_PROXY_SHUTDOWN_DRAIN_HOLD_SECONDS` in the deployments that have
  one, and keep the orchestrator's stop grace period above
  hold + drain + 5s.
  """
  def shutdown_drain_hold_seconds, do: proxy_setting(:shutdown_drain_hold_seconds, 0)

  # Reads from :proxy config (env var overrides) with :proxy_defaults fallback.
  defp proxy_setting(key, default) do
    proxy_config = Application.get_env(:reactive_proxy, :proxy, [])
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])
    Keyword.get(proxy_config, key, Keyword.get(proxy_defaults, key, default))
  end

  # Reads only from :proxy_defaults (config.exs). Used for config-file-only keys
  # that have no env var overrides — avoids accidentally picking up stray keys from :proxy.
  defp proxy_default(key, default) do
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])
    Keyword.get(proxy_defaults, key, default)
  end

  # Connection admission defaults (DoS protection)

  @doc """
  Max connections in TLS/HTTP handshake phase — prevents slowloris-style attacks.

  1000 rather than the original 500 because the TLS proxy leg holds a token for
  a whole TLS handshake; see the note in `config/config.exs` and
  docs/SECURE_INGRESS.md.
  """
  def max_pending_handshakes, do: proxy_setting(:max_pending_handshakes, 1_000)

  @doc "System-wide connection cap across all tenants"
  def max_total_connections, do: proxy_setting(:max_total_connections, 10_000)

  @doc "Per-IP connection limit — prevents a single client from consuming all capacity"
  def max_connections_per_ip, do: proxy_setting(:max_connections_per_ip, 5_000)

  # Auth rate limiting defaults

  @doc "Failed auth attempts before blocking an IP"
  def failed_auth_max_attempts, do: proxy_setting(:failed_auth_max_attempts, 10)

  @doc "How long a blocked IP stays blocked after too many failed auth attempts (ms)"
  def failed_auth_block_duration_ms, do: proxy_setting(:failed_auth_block_duration_ms, 60_000)

  @doc "How often the auth rate limiter cleans up expired block entries (ms)"
  def failed_auth_cleanup_interval_ms, do: proxy_setting(:failed_auth_cleanup_interval_ms, 60_000)

  # Pool maintenance defaults

  @doc "How often the pool sweeper runs to close dead/idle connections (ms)"
  def pool_sweep_interval_ms do
    pool_internal(:idle_sweep_interval_ms, 120_000)
  end

  @doc "HTTP/1.1 connections idle longer than this get swept (ms)"
  def pool_http1_idle_threshold_ms do
    pool_internal(:http1_idle_threshold_ms, 300_000)
  end

  @doc "Pool lock contention — max retries before giving up"
  def pool_lock_max_retries do
    pool_internal(:lock_max_retries, 15)
  end

  @doc "Pool lock contention — base backoff between retries (ms, exponential)"
  def pool_lock_base_backoff_ms do
    pool_internal(:lock_base_backoff_ms, 10)
  end

  @doc "Pool lock TTL — locks older than this are considered stale and cleaned up (ms)"
  def pool_lock_ttl_ms do
    pool_internal(:lock_ttl_ms, 5_000)
  end

  @doc "HTTP/2 queue polling interval when waiting for stream capacity (ms)"
  def http2_queue_poll_interval_ms do
    pool_internal(:http2_queue_poll_interval_ms, 20)
  end

  # Request/response handling defaults

  @doc "Timeout for streaming body chunks through the HTTP/2 pool (ms). Needs to be high for large payloads."
  def body_chunk_call_timeout_ms do
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])
    Keyword.get(proxy_defaults, :body_chunk_call_timeout_ms, 300_000)
  end

  @doc "Number of bytes included in body preview for real-time monitoring. Full body is loaded on demand."
  def body_preview_size do
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])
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
    Application.get_env(:reactive_proxy, :liveview_hibernate_delay_ms, 5_000)
  end
end

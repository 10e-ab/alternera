defmodule ReactiveProxy.Settings.Defaults do
  @moduledoc """
  Provides configurable default values for tenant settings.

  Defaults are read from application configuration at `:reactive_proxy, :default_settings`.
  This allows operators to customize default values per environment without code changes.

  ## Configuration

  In `config/config.exs`:

      config :reactive_proxy, :default_settings,
        mask_headers: ["authorization", "cookie", "x-api-key"],
        mask_query_params: ["token", "api_key", "password"],
        mask_body_patterns: ["password"],
        ...

  ## Usage

      # Get all defaults as a map
      Settings.Defaults.all()

      # Get a specific default value
      Settings.Defaults.get(:mask_headers)

      # Get with type-safe accessor
      Settings.Defaults.mask_headers()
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

  # Partition-based retention (weeks)
  # Configured via environment variables in config/runtime.exs:
  #   RETENTION_MIN_WEEKS, RETENTION_MAX_WEEKS, RETENTION_DEFAULT_WEEKS

  @doc """
  Get minimum retention weeks allowed for any tenant.
  Configured via RETENTION_MIN_WEEKS environment variable.
  Default: 1 week
  """
  @spec retention_min_weeks() :: pos_integer()
  def retention_min_weeks do
    get_retention_config(:min_weeks, 1)
  end

  @doc """
  Get maximum retention weeks allowed for any tenant.
  Configured via RETENTION_MAX_WEEKS environment variable.
  Default: 12 weeks
  """
  @spec retention_max_weeks() :: pos_integer()
  def retention_max_weeks do
    get_retention_config(:max_weeks, 12)
  end

  @doc """
  Get default retention weeks for HTTP exchanges for new tenants.
  Configured via RETENTION_DEFAULT_WEEKS environment variable.
  Default: 4 weeks
  """
  @spec retention_default_weeks() :: pos_integer()
  def retention_default_weeks do
    get_retention_config(:default_weeks, 4)
  end

  @doc """
  Get default retention weeks for WebSocket sessions for new tenants.
  Configured via WEBSOCKET_RETENTION_DEFAULT_WEEKS environment variable.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  Default: 4 weeks
  """
  @spec websocket_retention_default_weeks() :: pos_integer()
  def websocket_retention_default_weeks do
    get_retention_config(:websocket_default_weeks, retention_default_weeks())
  end

  @doc """
  Get default retention weeks for rule executions for new tenants.
  Configured via RULE_EXECUTIONS_RETENTION_DEFAULT_WEEKS environment variable.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  Default: 4 weeks
  """
  @spec rule_executions_retention_default_weeks() :: pos_integer()
  def rule_executions_retention_default_weeks do
    get_retention_config(:rule_executions_default_weeks, retention_default_weeks())
  end

  @doc """
  Get default retention weeks for test executions for new tenants.
  Configured via TEST_EXECUTIONS_RETENTION_DEFAULT_WEEKS environment variable.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  Default: 4 weeks
  """
  @spec test_executions_retention_default_weeks() :: pos_integer()
  def test_executions_retention_default_weeks do
    get_retention_config(:test_executions_default_weeks, retention_default_weeks())
  end

  @doc """
  Get default retention weeks for passthrough stats for new tenants.
  Configured via PASSTHROUGH_STATS_RETENTION_DEFAULT_WEEKS environment variable.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  Default: 4 weeks
  """
  @spec passthrough_stats_retention_default_weeks() :: pos_integer()
  def passthrough_stats_retention_default_weeks do
    get_retention_config(:passthrough_stats_default_weeks, retention_default_weeks())
  end

  @doc """
  Get default retention weeks for certificate errors for new tenants.
  Configured via CERTIFICATE_ERRORS_RETENTION_DEFAULT_WEEKS environment variable.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  Default: 4 weeks
  """
  @spec certificate_errors_retention_default_weeks() :: pos_integer()
  def certificate_errors_retention_default_weeks do
    get_retention_config(:certificate_errors_default_weeks, retention_default_weeks())
  end

  @doc """
  Get default retention weeks for performance metrics for new tenants.
  Configured via PERFORMANCE_METRICS_RETENTION_DEFAULT_WEEKS environment variable.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  Default: 4 weeks
  """
  @spec performance_metrics_retention_default_weeks() :: pos_integer()
  def performance_metrics_retention_default_weeks do
    get_retention_config(:performance_metrics_default_weeks, retention_default_weeks())
  end

  @doc """
  Get default retention weeks for inbound connections for new tenants.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  Default: 4 weeks
  """
  @spec inbound_connections_retention_default_weeks() :: pos_integer()
  def inbound_connections_retention_default_weeks do
    get_retention_config(:inbound_connections_default_weeks, retention_default_weeks())
  end

  @doc """
  Get default retention weeks for outbound connections for new tenants.
  Falls back to RETENTION_DEFAULT_WEEKS if not set.
  Default: 4 weeks
  """
  @spec outbound_connections_retention_default_weeks() :: pos_integer()
  def outbound_connections_retention_default_weeks do
    get_retention_config(:outbound_connections_default_weeks, retention_default_weeks())
  end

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
  - `:retention` - all *_retention_weeks fields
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
      http_exchanges_retention_weeks: retention_default_weeks(),
      websocket_sessions_retention_weeks: websocket_retention_default_weeks(),
      rule_executions_retention_weeks: rule_executions_retention_default_weeks(),
      test_executions_retention_weeks: test_executions_retention_default_weeks(),
      passthrough_stats_retention_weeks: passthrough_stats_retention_default_weeks(),
      certificate_errors_retention_weeks: certificate_errors_retention_default_weeks(),
      performance_metrics_retention_weeks: performance_metrics_retention_default_weeks(),
      inbound_connections_retention_weeks: inbound_connections_retention_default_weeks(),
      outbound_connections_retention_weeks: outbound_connections_retention_default_weeks(),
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
        )
    }
  end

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

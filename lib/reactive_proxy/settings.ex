defmodule ReactiveProxy.Settings do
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

  # Delegate cache operations to internal SettingsCache GenServer
  defdelegate get_settings(tenant_id \\ nil), to: ReactiveProxy.SettingsCache
  defdelegate get_ignored_hosts(tenant_id \\ nil), to: ReactiveProxy.SettingsCache
  defdelegate get_recording_mode(tenant_id \\ nil), to: ReactiveProxy.SettingsCache
  defdelegate get_recorded_hosts(tenant_id \\ nil), to: ReactiveProxy.SettingsCache
  defdelegate get_active_certificate_id(tenant_id), to: ReactiveProxy.SettingsCache
  defdelegate refresh(), to: ReactiveProxy.SettingsCache
  defdelegate update_tenant_settings(tenant_id, tenant), to: ReactiveProxy.SettingsCache

  # Constants - Default values
  @default_mask_value "**********"
  @default_timezone "UTC"
  @default_recording_mode :record_all
  @default_boolean false
  @default_empty_list []

  # Public API - Default value accessors

  @doc "The value used to mask sensitive data in the UI"
  def default_mask_value, do: @default_mask_value

  @doc "Default timezone for timestamp display"
  def default_timezone, do: @default_timezone

  @doc "Default recording mode (record all traffic)"
  def default_recording_mode, do: @default_recording_mode

  @doc "Default boolean value for settings"
  def default_boolean, do: @default_boolean

  @doc "Default empty list for array settings"
  def default_empty_list, do: @default_empty_list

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
  """
  def get_allow_filter_on_masked_data(tenant_id \\ nil) do
    settings = get_settings(tenant_id)
    Map.get(settings, :allow_filter_on_masked_data, @default_boolean)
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
    settings = get_settings(tenant_id)
    Map.get(settings, :save_large_payload_to_file_domains, @default_empty_list)
  end

  # Rate Limiting Settings

  @doc """
  Check if rate limiting is enabled for a tenant.
  Returns boolean.
  """
  def get_rate_limit_enabled(tenant_id) do
    settings = get_settings(tenant_id)
    Map.get(settings, :rate_limit_enabled, false)
  end

  @doc """
  Get all HTTP rate limit thresholds for a tenant.
  Returns map with window keys (:second, :minute, :hour, :day, :week, :month).
  """
  def get_rate_limit_http_limits(tenant_id) do
    settings = get_settings(tenant_id)

    %{
      second: Map.get(settings, :rate_limit_http_per_second),
      minute: Map.get(settings, :rate_limit_http_per_minute),
      hour: Map.get(settings, :rate_limit_http_per_hour),
      day: Map.get(settings, :rate_limit_http_per_day),
      week: Map.get(settings, :rate_limit_http_per_week),
      month: Map.get(settings, :rate_limit_http_per_month)
    }
  end

  @doc """
  Get all WebSocket rate limit thresholds for a tenant.
  Returns map with window keys (:second, :minute, :hour, :day, :week, :month).
  """
  def get_rate_limit_websocket_limits(tenant_id) do
    settings = get_settings(tenant_id)

    %{
      second: Map.get(settings, :rate_limit_websocket_per_second),
      minute: Map.get(settings, :rate_limit_websocket_per_minute),
      hour: Map.get(settings, :rate_limit_websocket_per_hour),
      day: Map.get(settings, :rate_limit_websocket_per_day),
      week: Map.get(settings, :rate_limit_websocket_per_week),
      month: Map.get(settings, :rate_limit_websocket_per_month)
    }
  end

  @doc """
  Get persistence configuration for rate limit counters.
  Returns map with window keys indicating which counters persist across restarts.
  """
  def get_rate_limit_persistence_config(tenant_id) do
    settings = get_settings(tenant_id)

    %{
      second: Map.get(settings, :rate_limit_persist_second, false),
      minute: Map.get(settings, :rate_limit_persist_minute, false),
      hour: Map.get(settings, :rate_limit_persist_hour, true),
      day: Map.get(settings, :rate_limit_persist_day, true),
      week: Map.get(settings, :rate_limit_persist_week, true),
      month: Map.get(settings, :rate_limit_persist_month, true)
    }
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
end

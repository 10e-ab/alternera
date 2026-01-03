defmodule ReactiveProxy.SettingsCache do
  @moduledoc """
  GenServer that caches proxy settings in memory to avoid database queries on every request.
  Now supports multi-tenancy by caching settings for all tenants.
  """
  use GenServer
  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.SSL.TenantCertificate

  # Refresh cache every 5 minutes as a safety measure
  @refresh_interval :timer.minutes(5)

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Get cached settings for a specific tenant. Returns a map with settings or empty defaults if not loaded.
  Handles both binary and string UUID formats.
  Requires a valid tenant_id.
  """
  def get_settings(tenant_id) when not is_nil(tenant_id) do
    # Normalize tenant_id to string format if it's a binary UUID
    normalized_id = normalize_tenant_id(tenant_id)
    GenServer.call(__MODULE__, {:get_settings, normalized_id})
  end

  @doc """
  Get only the ignored hosts list from cached settings for a specific tenant.
  Handles both binary and string UUID formats.
  Requires a valid tenant_id.
  """
  def get_ignored_hosts(tenant_id) when not is_nil(tenant_id) do
    # Normalize tenant_id to string format if it's a binary UUID
    normalized_id = normalize_tenant_id(tenant_id)
    GenServer.call(__MODULE__, {:get_ignored_hosts, normalized_id})
  end

  @doc """
  Get the recording mode for a specific tenant from cached settings.
  Returns :record_all (default) or :record_selected.
  Handles both binary and string UUID formats.
  Requires a valid tenant_id.
  """
  def get_recording_mode(tenant_id) when not is_nil(tenant_id) do
    # Normalize tenant_id to string format if it's a binary UUID
    normalized_id = normalize_tenant_id(tenant_id)
    GenServer.call(__MODULE__, {:get_recording_mode, normalized_id})
  end

  @doc """
  Get the recorded hosts list from cached settings for a specific tenant.
  Only relevant when recording_mode is :record_selected.
  Handles both binary and string UUID formats.
  Requires a valid tenant_id.
  """
  def get_recorded_hosts(tenant_id) when not is_nil(tenant_id) do
    # Normalize tenant_id to string format if it's a binary UUID
    normalized_id = normalize_tenant_id(tenant_id)
    GenServer.call(__MODULE__, {:get_recorded_hosts, normalized_id})
  end

  @doc """
  Get the active certificate ID for a specific tenant from cached settings.
  Returns nil if no active certificate, or :no_active_cert as a sentinel value
  to avoid repeated database queries.
  Handles both binary and string UUID formats.
  """
  def get_active_certificate_id(tenant_id) do
    # Normalize tenant_id to string format if it's a binary UUID
    normalized_id = normalize_tenant_id(tenant_id)
    GenServer.call(__MODULE__, {:get_active_certificate_id, normalized_id})
  end

  # Helper function to normalize tenant_id to string format
  defp normalize_tenant_id(tenant_id) when is_binary(tenant_id) do
    case byte_size(tenant_id) do
      16 ->
        # It's a binary UUID, convert to string
        Ecto.UUID.cast!(tenant_id)

      _ ->
        # It's already a string UUID
        tenant_id
    end
  end

  defp normalize_tenant_id(tenant_id), do: tenant_id

  @doc """
  Refresh the cache from database. Called when settings are updated.
  """
  def refresh do
    GenServer.cast(__MODULE__, :refresh)
  end

  @doc """
  Update settings for a specific tenant. Called when tenant settings are updated.
  """
  def update_tenant_settings(tenant_id, tenant) do
    GenServer.cast(__MODULE__, {:update_tenant, tenant_id, tenant})
  end

  # Server Callbacks

  @impl true
  def init(_opts) do
    # Load settings immediately on startup
    tenant_settings = load_tenant_settings()

    # Schedule periodic refresh as a safety measure
    schedule_refresh()

    Logger.info(
      "Settings cache initialized with settings for #{map_size(tenant_settings)} tenants"
    )

    {:ok, %{tenant_settings: tenant_settings}}
  end

  @impl true
  def handle_call({:get_settings, tenant_id}, _from, state) do
    settings = Map.get(state.tenant_settings, tenant_id, %{})
    {:reply, settings, state}
  end

  @impl true
  def handle_call({:get_ignored_hosts, tenant_id}, _from, state) do
    settings = Map.get(state.tenant_settings, tenant_id, %{})
    ignored_hosts = settings[:ignored_hosts] || []
    {:reply, ignored_hosts, state}
  end

  @impl true
  def handle_call({:get_recording_mode, tenant_id}, _from, state) do
    settings = Map.get(state.tenant_settings, tenant_id, %{})
    recording_mode = settings[:recording_mode] || :record_all
    {:reply, recording_mode, state}
  end

  @impl true
  def handle_call({:get_recorded_hosts, tenant_id}, _from, state) do
    settings = Map.get(state.tenant_settings, tenant_id, %{})
    recorded_hosts = settings[:recorded_hosts] || []
    {:reply, recorded_hosts, state}
  end

  @impl true
  def handle_call({:get_active_certificate_id, tenant_id}, _from, state) do
    settings = Map.get(state.tenant_settings, tenant_id, %{})
    active_cert_id = Map.get(settings, :active_certificate_id)
    {:reply, active_cert_id, state}
  end

  @impl true
  def handle_cast(:refresh, state) do
    tenant_settings = load_tenant_settings()

    Logger.info("Settings cache refreshed with settings for #{map_size(tenant_settings)} tenants")

    {:noreply, %{state | tenant_settings: tenant_settings}}
  end

  @impl true
  def handle_cast({:update_tenant, tenant_id, tenant}, state) do
    # Update the specific tenant's settings in the cache
    updated_settings = tenant_to_settings_map(tenant)
    updated_tenant_settings = Map.put(state.tenant_settings, tenant_id, updated_settings)

    Logger.debug(
      "Updated cache for tenant #{tenant_id} with settings: #{inspect(updated_settings)}"
    )

    {:noreply, %{state | tenant_settings: updated_tenant_settings}}
  end

  @impl true
  def handle_info(:scheduled_refresh, state) do
    tenant_settings = load_tenant_settings()
    schedule_refresh()
    {:noreply, %{state | tenant_settings: tenant_settings}}
  end

  # Private Functions

  defp load_tenant_settings do
    query = Tenant

    case Ash.read(query, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, tenants} ->
        result =
          Map.new(tenants, fn tenant ->
            settings = tenant_to_settings_map(tenant)
            Logger.debug("Loading settings for tenant #{tenant.id}: #{inspect(settings)}")
            {tenant.id, settings}
          end)

        Logger.info("Loaded settings for #{length(tenants)} tenants")
        result

      error ->
        Logger.error("Failed to load tenant settings: #{inspect(error)}")
        %{}
    end
  end

  defp tenant_to_settings_map(tenant) do
    active_certificate_id = get_active_certificate_id_for_tenant(tenant.id)

    base_settings(tenant)
    |> Map.merge(masking_settings(tenant))
    |> Map.merge(redaction_settings(tenant))
    |> Map.merge(protocol_settings(tenant, active_certificate_id))
    |> Map.merge(rate_limit_settings(tenant))
    |> Map.merge(rate_limit_persist_settings(tenant))
    |> Map.put(:auto_pause_on_expand, false)
    |> Map.put(:timezone, "UTC")
  end

  defp base_settings(tenant) do
    %{
      ignored_hosts: tenant.ignored_hosts || [],
      recording_mode: tenant.recording_mode || :record_all,
      recorded_hosts: tenant.recorded_hosts || [],
      save_large_payload_to_file_domains: tenant.save_large_payload_to_file_domains || [],
      enable_response_decompression: tenant.enable_response_decompression != false
    }
  end

  defp masking_settings(tenant) do
    %{
      mask_headers: tenant.mask_headers || [],
      mask_query_params: tenant.mask_query_params || [],
      mask_body_patterns: tenant.mask_body_patterns || [],
      allow_filter_on_masked_data: tenant.allow_filter_on_masked_data || false
    }
  end

  defp redaction_settings(tenant) do
    %{
      redaction_enabled: tenant.redaction_enabled || false,
      redact_headers: tenant.redact_headers || [],
      redact_query_params: tenant.redact_query_params || [],
      redact_body_patterns: tenant.redact_body_patterns || []
    }
  end

  defp protocol_settings(tenant, active_certificate_id) do
    %{
      protocol_preference: tenant.protocol_preference || :auto,
      client_protocol_preference: tenant.client_protocol_preference || :http1_only,
      websocket_enabled: tenant.websocket_enabled || false,
      retry_policy: tenant.retry_policy || :safe,
      active_certificate_id: active_certificate_id,
      ssl_verification_mode: tenant.ssl_verification_mode || :verify_peer,
      ssl_skip_verification_hostnames: tenant.ssl_skip_verification_hostnames || []
    }
  end

  defp rate_limit_settings(tenant) do
    %{
      rate_limit_enabled: tenant.rate_limit_enabled || false,
      rate_limit_http_per_second: tenant.rate_limit_http_per_second,
      rate_limit_http_per_minute: tenant.rate_limit_http_per_minute,
      rate_limit_http_per_hour: tenant.rate_limit_http_per_hour,
      rate_limit_http_per_day: tenant.rate_limit_http_per_day,
      rate_limit_http_per_week: tenant.rate_limit_http_per_week,
      rate_limit_http_per_month: tenant.rate_limit_http_per_month,
      rate_limit_websocket_per_second: tenant.rate_limit_websocket_per_second,
      rate_limit_websocket_per_minute: tenant.rate_limit_websocket_per_minute,
      rate_limit_websocket_per_hour: tenant.rate_limit_websocket_per_hour,
      rate_limit_websocket_per_day: tenant.rate_limit_websocket_per_day,
      rate_limit_websocket_per_week: tenant.rate_limit_websocket_per_week,
      rate_limit_websocket_per_month: tenant.rate_limit_websocket_per_month
    }
  end

  defp rate_limit_persist_settings(tenant) do
    %{
      rate_limit_persist_second: tenant.rate_limit_persist_second || false,
      rate_limit_persist_minute: tenant.rate_limit_persist_minute || false,
      rate_limit_persist_hour: tenant.rate_limit_persist_hour || true,
      rate_limit_persist_day: tenant.rate_limit_persist_day || true,
      rate_limit_persist_week: tenant.rate_limit_persist_week || true,
      rate_limit_persist_month: tenant.rate_limit_persist_month || true
    }
  end

  defp schedule_refresh do
    Process.send_after(self(), :scheduled_refresh, @refresh_interval)
  end

  # Helper function to get active certificate ID from database for a specific tenant
  defp get_active_certificate_id_for_tenant(tenant_id) do
    case TenantCertificate.get_active_for_tenant(%{tenant_id: tenant_id},
           actor: ReactiveProxy.SystemActor.new()
         ) do
      {:ok, tenant_cert} when not is_nil(tenant_cert) ->
        tenant_cert.id

      _ ->
        # Use :no_active_cert as sentinel value to avoid repeated DB queries
        :no_active_cert
    end
  end
end

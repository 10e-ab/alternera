defmodule AliveProxy.SettingsCache do
  @moduledoc """
  GenServer that caches proxy settings in memory to avoid database queries on every request.
  """
  use GenServer
  require Logger

  # Refresh cache every 5 minutes as a safety measure
  @refresh_interval :timer.minutes(5)

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Get cached settings. Returns a map with settings or empty defaults if not loaded.
  """
  def get_settings do
    GenServer.call(__MODULE__, :get_settings)
  end

  @doc """
  Get only the ignored hosts list from cached settings.
  """
  def get_ignored_hosts do
    GenServer.call(__MODULE__, :get_ignored_hosts)
  end

  @doc """
  Refresh the cache from database. Called when settings are updated.
  """
  def refresh do
    GenServer.cast(__MODULE__, :refresh)
  end

  # Server Callbacks

  @impl true
  def init(_opts) do
    # Load settings immediately on startup
    settings = load_settings_from_db()

    # Schedule periodic refresh as a safety measure
    schedule_refresh()

    Logger.info(
      "Settings cache initialized with #{length(settings.ignored_hosts || [])} ignored hosts"
    )

    {:ok, %{settings: settings}}
  end

  @impl true
  def handle_call(:get_settings, _from, %{settings: settings} = state) do
    {:reply, settings, state}
  end

  @impl true
  def handle_call(:get_ignored_hosts, _from, %{settings: settings} = state) do
    ignored_hosts = Map.get(settings, :ignored_hosts, []) || []
    {:reply, ignored_hosts, state}
  end

  @impl true
  def handle_cast(:refresh, state) do
    Logger.debug("Refreshing settings cache from database")
    settings = load_settings_from_db()

    Logger.info(
      "Settings cache refreshed with #{length(settings.ignored_hosts || [])} ignored hosts"
    )

    {:noreply, %{state | settings: settings}}
  end

  @impl true
  def handle_info(:scheduled_refresh, state) do
    Logger.debug("Performing scheduled settings cache refresh")
    settings = load_settings_from_db()
    schedule_refresh()
    {:noreply, %{state | settings: settings}}
  end

  # Private Functions

  defp load_settings_from_db do
    case AliveProxy.Proxy.Settings.read() do
      {:ok, [settings | _]} ->
        # Convert to a plain map to avoid struct access issues
        %{
          ignored_hosts: settings.ignored_hosts || [],
          mask_headers: settings.mask_headers || [],
          mask_query_params: settings.mask_query_params || [],
          mask_body_patterns: settings.mask_body_patterns || [],
          allow_filter_on_masked_data: settings.allow_filter_on_masked_data || false,
          auto_pause_on_expand: settings.auto_pause_on_expand || false,
          timezone: settings.timezone || "UTC",
          redaction_enabled: settings.redaction_enabled || false,
          redact_headers: settings.redact_headers || [],
          redact_query_params: settings.redact_query_params || [],
          redact_body_patterns: settings.redact_body_patterns || []
        }

      _ ->
        # Return default settings if none exist
        %{
          ignored_hosts: [],
          mask_headers: [],
          mask_query_params: [],
          mask_body_patterns: [],
          allow_filter_on_masked_data: false,
          auto_pause_on_expand: false,
          timezone: "UTC",
          redaction_enabled: false,
          redact_headers: [],
          redact_query_params: [],
          redact_body_patterns: []
        }
    end
  end

  defp schedule_refresh do
    Process.send_after(self(), :scheduled_refresh, @refresh_interval)
  end
end

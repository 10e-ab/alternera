defmodule Alternera.DatabaseOfflineMode.Loader do
  @moduledoc """
  Supervisor child that fills this node's snapshot of the installation's
  Database offline mode (`Alternera.DatabaseOfflineMode`) from the database:
  at boot, every `reload_interval_ms/0`, and at once when another node
  announces a save. A read that fails leaves the snapshot as it is, which is
  what an outage needs; at boot the mode is then off until one succeeds.
  """

  use GenServer

  require Logger

  alias Alternera.DatabaseOfflineMode
  alias Alternera.SystemSettings

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "How often the setting is re-read, in milliseconds (`:database_offline_mode_reload_interval_ms`, default one minute)."
  @spec reload_interval_ms() :: pos_integer()
  def reload_interval_ms,
    do: Application.get_env(:alternera, :database_offline_mode_reload_interval_ms, 60_000)

  @impl true
  def init(_opts) do
    :ok = Phoenix.PubSub.subscribe(Alternera.PubSub, DatabaseOfflineMode.pubsub_topic())

    case reload() do
      :ok ->
        log_boot()

      :error ->
        Logger.error(
          "[DatabaseOfflineMode] the setting could not be read at boot; the mode is off " <>
            "until a re-read succeeds"
        )
    end

    schedule_reload()
    {:ok, %{}}
  end

  defp log_boot do
    if DatabaseOfflineMode.settings().enabled and DatabaseOfflineMode.public_key?() do
      Logger.error(
        "[DatabaseOfflineMode] is switched on but stays off: CLOAK_KEY is missing, or is the " <>
          "development key from the public repository, and nothing is written to disk under it"
      )
    end
  end

  @impl true
  def handle_info(:reload, state) do
    _ = reload()
    schedule_reload()
    {:noreply, state}
  end

  def handle_info({:database_offline_mode_changed, origin}, state) when origin == node(),
    do: {:noreply, state}

  def handle_info({:database_offline_mode_changed, origin}, state) do
    Logger.info("[DatabaseOfflineMode] changed on #{origin}; reloading")
    _ = reload()
    {:noreply, state}
  end

  # A message this code does not know, from a node on newer code during a
  # rolling deploy.
  def handle_info(message, state) do
    Logger.warning(
      "DatabaseOfflineMode.Loader ignored an unknown message: " <>
        inspect(message, limit: 5, printable_limit: 200)
    )

    {:noreply, state}
  end

  # `read_database_offline_mode/0` logs its own failure.
  defp reload do
    case SystemSettings.read_database_offline_mode() do
      {:ok, settings} -> DatabaseOfflineMode.put(settings)
      :error -> :error
    end
  end

  defp schedule_reload, do: Process.send_after(self(), :reload, reload_interval_ms())
end

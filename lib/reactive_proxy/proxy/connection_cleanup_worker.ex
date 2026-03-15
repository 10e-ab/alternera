defmodule ReactiveProxy.Proxy.ConnectionCleanupWorker do
  @moduledoc """
  Marks orphaned inbound/outbound connections as closed on startup
  and periodically thereafter.

  After a proxy restart, connections that were open (disconnected_at IS NULL)
  are stale since the TCP sockets no longer exist. This worker closes them
  with close_reason "server_restart" on boot, and periodically cleans up
  any that slip through.
  """
  use GenServer
  require Logger

  import Ecto.Query

  alias ReactiveProxy.Repo
  alias ReactiveProxy.Settings.Defaults

  defp default_interval,
    do: Defaults.monitoring(:connection_cleanup_interval_ms, 3_600_000)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, default_interval())

    # Run cleanup immediately on startup
    cleanup_orphaned_connections()

    schedule_cleanup(interval)

    {:ok, %{interval: interval}}
  end

  @impl true
  def handle_info(:cleanup, state) do
    cleanup_orphaned_connections()
    schedule_cleanup(state.interval)
    {:noreply, state}
  end

  defp schedule_cleanup(interval) do
    Process.send_after(self(), :cleanup, interval)
  end

  @doc """
  Closes all connections that have disconnected_at IS NULL.
  Called on startup and periodically.
  """
  def cleanup_orphaned_connections do
    now = DateTime.utc_now()

    {inbound_count, _} =
      from(c in "inbound_connections", where: is_nil(c.disconnected_at))
      |> Repo.update_all(
        set: [
          disconnected_at: now,
          close_reason: "server_restart",
          updated_at: now
        ]
      )

    {outbound_count, _} =
      from(c in "outbound_connections", where: is_nil(c.disconnected_at))
      |> Repo.update_all(
        set: [
          disconnected_at: now,
          close_reason: "server_restart",
          updated_at: now
        ]
      )

    if inbound_count > 0 or outbound_count > 0 do
      Logger.info(
        "Connection cleanup: closed #{inbound_count} inbound and #{outbound_count} outbound orphaned connections"
      )
    end
  rescue
    error ->
      Logger.error("Connection cleanup failed: #{inspect(error)}")
  end
end

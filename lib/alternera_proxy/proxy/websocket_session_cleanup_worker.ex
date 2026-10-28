defmodule AlterneraProxy.Proxy.WebSocketSessionCleanupWorker do
  @moduledoc """
  Periodic worker that cleans up stale WebSocket sessions.

  Runs cleanup at configured intervals to remove sessions that are marked
  as connected/connecting but haven't had any activity (updated_at) within
  the stale threshold.
  """
  use GenServer
  require Logger

  alias AlterneraProxy.Proxy.WebSocketSessionCleanup
  alias AlterneraProxy.Settings.Defaults

  defp default_interval,
    do: Defaults.monitoring(:websocket_cleanup_interval_ms, 3_600_000)

  defp default_stale_minutes,
    do: Defaults.monitoring(:websocket_stale_minutes, 5)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, default_interval())
    stale_minutes = Keyword.get(opts, :stale_after_minutes, default_stale_minutes())

    Logger.info(
      "WebSocket session cleanup worker started (interval: #{div(interval, 60_000)}min, stale_threshold: #{stale_minutes}min)"
    )

    # Schedule first cleanup
    schedule_cleanup(interval)

    {:ok, %{interval: interval, stale_minutes: stale_minutes}}
  end

  @impl true
  def handle_info(:cleanup, state) do
    Logger.debug("Running periodic WebSocket session cleanup")

    # Scope to this instance's own sessions: the per-node periodic sweep must
    # never close another instance's live sessions. Sessions owned by dead
    # instances are handled by the cluster-wide OrphanSweepWorker.
    case WebSocketSessionCleanup.cleanup_stale_sessions(
           stale_after_minutes: state.stale_minutes,
           instance_id: AlterneraProxy.InstanceIdentity.id()
         ) do
      {:ok, count} when count > 0 ->
        Logger.info("Periodic cleanup removed #{count} stale WebSocket sessions")

      {:ok, 0} ->
        Logger.debug("Periodic cleanup: no stale sessions found")

      {:error, reason} ->
        Logger.error("Periodic cleanup failed: #{inspect(reason)}")
    end

    # Schedule next cleanup
    schedule_cleanup(state.interval)

    {:noreply, state}
  end

  defp schedule_cleanup(interval) do
    Process.send_after(self(), :cleanup, interval)
  end
end

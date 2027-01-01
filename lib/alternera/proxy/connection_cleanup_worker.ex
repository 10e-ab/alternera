defmodule Alternera.Proxy.ConnectionCleanupWorker do
  @moduledoc """
  Marks orphaned inbound/outbound connections as closed after a restart.

  After a proxy restart, connections that were open (disconnected_at IS NULL)
  are stale since the TCP sockets no longer exist. This worker closes rows
  inserted BEFORE the current application boot (recorded by
  `record_boot_time/0` from `Alternera.Application.start/2`) with
  close_reason "server_restart".

  The sweep is anchored to the boot time on purpose: this worker lives in a
  one_for_one supervisor (RecordingAndCleanupSupervisor) and can restart
  alone while the listener and live connections keep running. An
  unconditional "close everything open" sweep on such a restart would
  falsely close every live connection's row. Anchoring to boot time makes a
  re-run a no-op: pre-boot rows are already closed, post-boot rows are live.

  In a multi-instance deployment the sweep is ALSO scoped to this instance's
  `instance_id` (`Alternera.InstanceIdentity.id/0`), so one instance
  booting never closes another instance's live connection rows. Rows written
  before multi-instance support (`instance_id IS NULL`) are left for the
  cluster-wide `OrphanSweepWorker`, which also closes rows owned by instances
  that died and never came back.

  The sweep runs in init and retries on the periodic tick until it succeeds
  once per boot (covers a DB that is unavailable at boot time); after that
  the ticks are no-ops.
  """
  use GenServer
  require Logger

  import Ecto.Query

  alias Alternera.Repo
  alias Alternera.Settings.Defaults

  @boot_time_key {__MODULE__, :boot_time}
  @swept_key {__MODULE__, :swept_boot}

  defp default_interval,
    do: Defaults.monitoring(:connection_cleanup_interval_ms, 3_600_000)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Records the current application boot time as the sweep cutoff.
  Called once from `Alternera.Application.start/2`, before the
  supervision tree (and therefore the listener) starts.
  """
  def record_boot_time do
    :persistent_term.put(@boot_time_key, DateTime.utc_now())
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, default_interval())

    # Run cleanup immediately on startup (no-op if this boot already swept)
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
  Sweeps once more: an earlier run's connections have come into the table after
  this boot's sweep, from disk (`RecordingSpool.Replayer`).
  """
  @spec sweep_again() :: :ok
  def sweep_again do
    :persistent_term.erase(@swept_key)
    GenServer.cast(__MODULE__, :sweep)
  end

  @impl true
  def handle_cast(:sweep, state) do
    cleanup_orphaned_connections()
    {:noreply, state}
  end

  @doc """
  Closes all connections inserted before the current boot that still have
  disconnected_at IS NULL. Runs at most once successfully per boot; retried
  by the periodic tick until it succeeds.
  """
  def cleanup_orphaned_connections do
    boot_time = :persistent_term.get(@boot_time_key, nil)

    cond do
      is_nil(boot_time) ->
        # No boot time recorded (hot-loaded onto an older node): sweeping
        # without a cutoff would close live connections' rows — skip.
        Logger.warning(
          "Connection cleanup skipped: no boot time recorded (record_boot_time/0 not called)"
        )

      :persistent_term.get(@swept_key, nil) == boot_time ->
        :ok

      true ->
        run_sweep(boot_time)
    end
  end

  defp run_sweep(boot_time) do
    now = DateTime.utc_now()
    instance_id = Alternera.InstanceIdentity.id()

    # Scope to THIS instance's own rows. Two independent guards, both required:
    #   - instance_id == me: multi-instance safety — never touch another
    #     instance's rows (they may be live on another node).
    #   - inserted_at < boot_time: single-node island-restart safety — this
    #     worker can restart alone while the listener keeps accepting, so rows
    #     this same instance created AFTER this boot are live and must be left
    #     alone.
    # Rows with instance_id IS NULL (written before multi-instance support) are
    # intentionally NOT closed here; the cluster-wide OrphanSweepWorker reaps
    # them after a grace period.
    {inbound_count, _} =
      from(c in "inbound_connections",
        where:
          c.instance_id == ^instance_id and is_nil(c.disconnected_at) and
            c.inserted_at < ^boot_time
      )
      |> Repo.update_all(
        set: [
          disconnected_at: now,
          close_reason: "server_restart",
          updated_at: now
        ]
      )

    {outbound_count, _} =
      from(c in "outbound_connections",
        where:
          c.instance_id == ^instance_id and is_nil(c.disconnected_at) and
            c.inserted_at < ^boot_time
      )
      |> Repo.update_all(
        set: [
          disconnected_at: now,
          close_reason: "server_restart",
          updated_at: now
        ]
      )

    :persistent_term.put(@swept_key, boot_time)

    if inbound_count > 0 or outbound_count > 0 do
      Logger.info(
        "Connection cleanup: closed #{inbound_count} inbound and #{outbound_count} outbound orphaned connections"
      )
    end
  rescue
    error ->
      Logger.error("Connection cleanup failed (will retry on next tick): #{inspect(error)}")
  catch
    :exit, reason ->
      # Repo pool checkout can exit (rather than raise) while the DB is
      # down; degrade and retry on the next tick instead of crashing.
      Logger.error("Connection cleanup exited (will retry on next tick): #{inspect(reason)}")
  end
end

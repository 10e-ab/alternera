defmodule Alternera.Workers.OrphanSweepWorker do
  @moduledoc """
  Cluster-wide reaper for connection/session rows left open by DEAD instances.

  In a multi-instance deployment every open `inbound_connections`,
  `outbound_connections`, and `websocket_sessions` row is stamped with the
  `instance_id` of the instance that owns it (`Alternera.InstanceIdentity`).
  Each instance closes ONLY its own orphans on boot/periodically (see
  `ConnectionCleanupWorker` and `WebSocketSessionCleanupWorker`). That leaves a
  gap: an instance that dies and never comes back (crash, terminated VM, an
  `INSTANCE_ID` that changed) never gets to close its own rows, so they linger
  as forever-"open" in the monitor.

  This worker, run once per minute cluster-wide via Oban (single execution,
  coordinated through the shared DB), fills that gap. Each run:

    1. Reads the `instance_registry` heartbeat table for DEAD instances —
       those whose `last_heartbeat_at` is older than
       `InstanceHeartbeat.dead_after_ms/0`. **This instance's own id is always
       excluded**, defensively: we are demonstrably alive (we are running this
       job), so our rows must never be swept here even if our heartbeat briefly
       stalled.
    2. Closes those dead instances' still-open connection/session rows
       (`close_reason: "server_restart"` for connections, close code 1006 for
       sessions) and fails their observatory test runs left `:running`.
    3. Closes legacy `instance_id IS NULL` rows (written before multi-instance
       support) once they are older than a grace window — a self-healing
       one-time backfill. The grace window is generous so a row that is still
       live on an old-code instance during a rolling upgrade is never touched
       (that instance is SIGTERM-drained during the rollout; its rows are
       genuinely dead well within the window).
    4. Reaps `instance_registry` rows for instances that have been dead far
       longer than the sweep window, so the table does not grow without bound.
       A reaped instance that returns simply re-inserts its row via heartbeat.

  Bulk closes use raw Ecto `update_all` (cross-tenant, on the partitioned
  parent tables) and therefore skip the per-row live-UI broadcast — acceptable,
  because the affected sessions live on a dead node and DB-backed history stays
  correct (a monitor refresh shows them closed).
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    # Dedup overlapping runs within a minute (cron fires every minute).
    unique: [period: 55]

  require Logger
  import Ecto.Query

  alias Alternera.InstanceIdentity
  alias Alternera.Monitoring.InstanceHeartbeat
  alias Alternera.Repo
  alias Alternera.Settings.Defaults
  alias Alternera.Testing.Simulator

  @connection_close_reason "server_restart"
  @session_close_code 1006
  @session_close_reason "Orphaned session cleanup (instance dead)"

  # How long a legacy NULL-instance row must have been open before it is
  # treated as an orphan. Generous by design (see moduledoc §3).
  defp null_orphan_grace_ms,
    do: Defaults.monitoring(:orphan_null_grace_ms, :timer.hours(1))

  # How long an instance must have been dead before its registry row is reaped.
  defp registry_reap_after_ms,
    do: Defaults.monitoring(:instance_registry_reap_after_ms, :timer.hours(1))

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    # Simulation runs go by how old their row is, not by the instance.
    Simulator.sweep_interrupted()

    now = DateTime.utc_now()
    self_id = InstanceIdentity.id()

    dead_before = DateTime.add(now, -InstanceHeartbeat.dead_after_ms(), :millisecond)
    null_before = DateTime.add(now, -null_orphan_grace_ms(), :millisecond)
    reap_before = DateTime.add(now, -registry_reap_after_ms(), :millisecond)

    dead_ids = dead_instance_ids(dead_before, self_id)

    {in_dead, out_dead, ws_dead} = sweep_dead_instances(dead_ids, now)
    {in_null, out_null, ws_null} = sweep_null_instances(null_before, now)
    runs_failed = fail_dead_instance_runs(dead_ids, now)
    reaped = reap_registry(reap_before, self_id)

    total = in_dead + out_dead + ws_dead + in_null + out_null + ws_null + runs_failed

    if total > 0 or reaped > 0 do
      Logger.info(
        "Orphan sweep: dead_instances=#{length(dead_ids)} " <>
          "closed inbound=#{in_dead + in_null} outbound=#{out_dead + out_null} " <>
          "ws_sessions=#{ws_dead + ws_null} (null: in=#{in_null} out=#{out_null} ws=#{ws_null}) " <>
          "runs_failed=#{runs_failed} registry_reaped=#{reaped}"
      )
    end

    :ok
  rescue
    error ->
      Logger.error("Orphan sweep failed: #{inspect(error)}")
      {:error, error}
  end

  # --- Dead-instance detection ---

  defp dead_instance_ids(dead_before, self_id) do
    from(r in "instance_registry",
      where: r.last_heartbeat_at < ^dead_before and r.instance_id != ^self_id,
      select: r.instance_id
    )
    |> Repo.all()
  end

  # --- Sweeps ---

  # `instance_id in []` compiles to `WHERE false` (a no-op), but skip the round
  # trips entirely when there are no dead instances.
  defp sweep_dead_instances([], _now), do: {0, 0, 0}

  defp sweep_dead_instances(dead_ids, now) do
    inbound = close_open_connections("inbound_connections", now, instance_in: dead_ids)
    outbound = close_open_connections("outbound_connections", now, instance_in: dead_ids)
    sessions = close_open_sessions(now, instance_in: dead_ids)
    {inbound, outbound, sessions}
  end

  defp sweep_null_instances(null_before, now) do
    inbound = close_open_connections("inbound_connections", now, null_before: null_before)
    outbound = close_open_connections("outbound_connections", now, null_before: null_before)
    sessions = close_open_sessions(now, null_before: null_before)
    {inbound, outbound, sessions}
  end

  defp close_open_connections(table, now, filter) do
    {count, _} =
      table
      |> connection_scope(filter)
      |> Repo.update_all(
        set: [
          disconnected_at: now,
          close_reason: @connection_close_reason,
          updated_at: now
        ]
      )

    count
  end

  defp connection_scope(table, instance_in: dead_ids) do
    from(c in table, where: c.instance_id in ^dead_ids and is_nil(c.disconnected_at))
  end

  defp connection_scope(table, null_before: null_before) do
    from(c in table,
      where: is_nil(c.instance_id) and is_nil(c.disconnected_at) and c.inserted_at < ^null_before
    )
  end

  defp close_open_sessions(now, filter) do
    {count, _} =
      "websocket_sessions"
      |> session_scope(filter)
      |> Repo.update_all(
        set: [
          status: "closed",
          disconnected_at: now,
          close_code: @session_close_code,
          close_reason: @session_close_reason,
          updated_at: now
        ]
      )

    count
  end

  defp session_scope(table, instance_in: dead_ids) do
    from(s in table,
      where: s.instance_id in ^dead_ids and s.status in ["connected", "connecting"]
    )
  end

  defp session_scope(table, null_before: null_before) do
    from(s in table,
      where:
        is_nil(s.instance_id) and s.status in ["connected", "connecting"] and
          s.inserted_at < ^null_before
    )
  end

  # --- Observatory test runs ---

  # Fail runs left `:running` by a dead instance. Only `:running` (not
  # `:pending`): a running run is owned by the executor that died, whereas a
  # pending run is unstarted and may still be picked up on a live node — that
  # case is left to StuckRunCleanupWorker's timeout. Bulk update (like the
  # connection sweeps) skips per-run broadcast/LiveOutput, which is fine: the
  # owning node is gone and DB-backed history stays correct.
  defp fail_dead_instance_runs([], _now), do: 0

  defp fail_dead_instance_runs(dead_ids, now) do
    {count, _} =
      from(r in "observatory_test_runs",
        where: r.instance_id in ^dead_ids and r.status == "running"
      )
      |> Repo.update_all(
        set: [
          status: "failed",
          finished_at: now,
          failure_summary: "Interrupted by server restart",
          raw_output: "Marked as failed by orphan sweep (owning instance is dead)",
          updated_at: now
        ]
      )

    count
  end

  # --- Registry reaping ---

  defp reap_registry(reap_before, self_id) do
    {count, _} =
      from(r in "instance_registry",
        where: r.last_heartbeat_at < ^reap_before and r.instance_id != ^self_id
      )
      |> Repo.delete_all()

    count
  end
end

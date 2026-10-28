defmodule AlterneraProxy.Workers.OrphanSweepWorkerTest do
  @moduledoc """
  Verifies the multi-instance orphan sweeper's core safety invariants:

    * it closes open connection rows owned by a DEAD instance,
    * it spares open rows owned by a LIVE (heartbeating) instance,
    * it NEVER closes this instance's own rows, even if this instance's own
      heartbeat is stale (self is always excluded from the dead set),
    * it closes legacy NULL-instance rows only once they are past the grace
      window, sparing recent ones.

  Rows are inserted straight into the partitioned tables via `Repo` (the tenant
  and its default partition are pre-created in test_helper.exs), and the worker
  reads/writes via the same `Repo`, so everything shares one sandbox
  connection.
  """
  use AlterneraProxy.DataCase, async: true

  import Ecto.Query

  alias AlterneraProxy.InstanceIdentity
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Workers.OrphanSweepWorker

  setup do
    tenant_id = Application.fetch_env!(:alternera_proxy, :connection_recorder_test_tenant_id)
    %{tenant_id: tenant_id}
  end

  # Inserts an open inbound_connections row and returns its string UUID.
  defp insert_open_inbound(tenant_id, opts) do
    id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()
    inserted_at = Keyword.get(opts, :inserted_at, now)

    record = %{
      id: Ecto.UUID.dump!(id),
      connection_id: "conn-#{System.unique_integer([:positive])}",
      connection_type: "https",
      client_ip: "203.0.113.10",
      connected_at: now,
      tenant_id: Ecto.UUID.dump!(tenant_id),
      instance_id: Keyword.fetch!(opts, :instance_id),
      inserted_at: inserted_at,
      updated_at: inserted_at
    }

    {1, _} = Repo.insert_all("inbound_connections", [record])
    id
  end

  # Upserts a heartbeat row for an instance with a chosen last_heartbeat_at.
  defp put_heartbeat(instance_id, last_heartbeat_at) do
    now = DateTime.utc_now()

    record = %{
      id: Ecto.UUID.dump!(Uniq.UUID.uuid7()),
      instance_id: instance_id,
      node_name: "test@127.0.0.1",
      started_at: last_heartbeat_at,
      last_heartbeat_at: last_heartbeat_at,
      inserted_at: now,
      updated_at: now
    }

    {1, _} = Repo.insert_all("instance_registry", [record])
    :ok
  end

  defp closed?(id) do
    from(c in "inbound_connections",
      where: c.id == type(^id, :binary_id),
      select: {c.disconnected_at, c.close_reason}
    )
    |> Repo.one()
    |> case do
      {nil, _} -> false
      {_disconnected_at, _reason} -> true
    end
  end

  defp minutes_ago(n), do: DateTime.add(DateTime.utc_now(), -n, :minute)

  test "closes open rows of a dead instance, spares a live instance's rows", %{
    tenant_id: tenant_id
  } do
    dead = "dead-instance-#{System.unique_integer([:positive])}"
    live = "live-instance-#{System.unique_integer([:positive])}"

    # Dead: last heartbeat 5 minutes ago (well past the ~90s dead window).
    put_heartbeat(dead, minutes_ago(5))
    # Live: heartbeat just now.
    put_heartbeat(live, DateTime.utc_now())

    dead_conn = insert_open_inbound(tenant_id, instance_id: dead)
    live_conn = insert_open_inbound(tenant_id, instance_id: live)

    assert :ok = OrphanSweepWorker.perform(%Oban.Job{})

    assert closed?(dead_conn), "dead instance's open row should be closed"
    refute closed?(live_conn), "live instance's open row must be left open"
  end

  test "never closes this instance's own rows even when its heartbeat is stale", %{
    tenant_id: tenant_id
  } do
    self_id = InstanceIdentity.id()

    # Register OUR OWN id as dead in the registry — the sweeper must still
    # exclude self, because running this job proves we are alive. (The live
    # InstanceHeartbeat GenServer may already have committed a fresh self row;
    # replace it with a stale one within this sandbox transaction.)
    Repo.delete_all(from(r in "instance_registry", where: r.instance_id == ^self_id))
    put_heartbeat(self_id, minutes_ago(5))

    own_conn = insert_open_inbound(tenant_id, instance_id: self_id)

    assert :ok = OrphanSweepWorker.perform(%Oban.Job{})

    refute closed?(own_conn), "self-owned rows must never be swept"
  end

  test "closes legacy NULL-instance rows past the grace window, spares recent ones", %{
    tenant_id: tenant_id
  } do
    # Grace default is 1h; 2h-old NULL row is an orphan, a fresh one is not.
    old_null = insert_open_inbound(tenant_id, instance_id: nil, inserted_at: minutes_ago(120))
    fresh_null = insert_open_inbound(tenant_id, instance_id: nil, inserted_at: DateTime.utc_now())

    assert :ok = OrphanSweepWorker.perform(%Oban.Job{})

    assert closed?(old_null), "NULL-instance row older than the grace window should be closed"
    refute closed?(fresh_null), "recent NULL-instance row must be spared"
  end
end

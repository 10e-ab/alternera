defmodule Alternera.Integration.WebSocketSessionCleanupTest do
  @moduledoc """
  The stale-session sweep reads a PARTITIONED table, so its query must carry a
  bound `RequireTimeRange` accepts — `updated_at` alone is not one, and the
  sweep used to fail on every run (and on every server boot) with
  `TimeRangeRequired`.
  """

  # `Manager.create_tenant_partition/1,2` takes ACCESS EXCLUSIVE on the shared
  # parent table and the sandbox transaction holds it for the rest of the test,
  # blocking every other async test's queries against that table. Not async —
  # see `Partition.Manager.create_tenant_partition/2`.
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers

  alias Alternera.Partition.Manager
  alias Alternera.Proxy.WebSocketSession
  alias Alternera.Proxy.WebSocketSessionCleanup
  alias Alternera.Repo
  alias Alternera.UUIDv7TestHelper

  setup do
    tenant = create_tenant(%{name: "WS Session Cleanup Test"})
    :ok = Manager.create_tenant_partition(:websocket_sessions, tenant.id)
    {year, week} = current_week()
    :ok = Manager.create_week_partition(:websocket_sessions, tenant.id, year, week)

    %{tenant: tenant}
  end

  test "closes a stale session inside the lookback window", %{tenant: tenant} do
    {:ok, session} = create_session(tenant)

    assert {:ok, 1} =
             WebSocketSessionCleanup.cleanup_stale_sessions(
               tenant_id: tenant.id,
               stale_after_minutes: 0
             )

    assert %{status: "closed"} = reload(session, tenant)
  end

  # A node that started without the database cleans up when that is back, and
  # has sessions of its own by then.
  test "leaves a session that began after the given time alone", %{tenant: tenant} do
    boot_time = DateTime.utc_now()
    {:ok, session} = create_session(tenant)
    options = [tenant_id: tenant.id, lookback: :retention_horizon]

    assert {:ok, 0} =
             WebSocketSessionCleanup.cleanup_stale_sessions([stale_before: boot_time] ++ options)

    assert %{status: "connecting"} = reload(session, tenant)
    later = DateTime.add(DateTime.utc_now(), 1)

    assert {:ok, 1} =
             WebSocketSessionCleanup.cleanup_stale_sessions([stale_before: later] ++ options)

    assert %{status: "closed"} = reload(session, tenant)
  end

  # The bound is a real filter, not just a formality: a session outside the
  # window is not visited.
  test "does not visit a session outside the lookback window", %{tenant: tenant} do
    {:ok, session} = create_session(tenant)

    assert {:ok, 0} =
             WebSocketSessionCleanup.cleanup_stale_sessions(
               tenant_id: tenant.id,
               stale_after_minutes: 0,
               lookback: DateTime.add(DateTime.utc_now(), 1, :hour)
             )

    assert %{status: "connecting"} = reload(session, tenant)
  end

  # Nothing else closes a LIVE instance's own stale rows — OrphanSweepWorker
  # sweeps dead instances and NULL-instance rows only — so the boot pass has
  # to REACH as far back as rows can exist. With the periodic tick's
  # one-interval window it would not see this row at all.
  #
  # Reach is all this asserts. Actually closing a row older than 24h is
  # currently impossible: `Ash.update` re-reads through the resource's primary
  # read action, which `LimitDefaultDateRange` clamps to the last 24 hours when
  # it sees no explicit filter, so the update comes back `StaleRecord` — which
  # `close_stale_session/2` counts as a success. That defect is independent of
  # the window and is not fixed here; see the module docs.
  test "the retention-horizon pass reaches a session older than one interval",
       %{tenant: tenant} do
    aged_session!(tenant, DateTime.add(DateTime.utc_now(), -20, :day))

    assert {:ok, 0} =
             WebSocketSessionCleanup.cleanup_stale_sessions(
               tenant_id: tenant.id,
               stale_after_minutes: 0,
               lookback: :default
             )

    assert {:ok, 1} =
             WebSocketSessionCleanup.cleanup_stale_sessions(
               tenant_id: tenant.id,
               stale_after_minutes: 0,
               lookback: :retention_horizon
             )
  end

  defp current_week do
    :calendar.iso_week_number(Date.to_erl(Date.utc_today()))
  end

  defp create_session(tenant) do
    WebSocketSession
    |> Ash.Changeset.for_create(:create, %{
      session_id: "cleanup-session-#{System.unique_integer([:positive])}",
      tenant_id: tenant.id,
      client_ip: "127.0.0.1",
      client_port: 12_345,
      upstream_url: "wss://example.com/ws",
      upstream_host: "example.com",
      upstream_port: 443,
      protocol: "wss",
      connected_at: DateTime.utc_now()
    })
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end

  # A row whose UUIDv7 id (the partition key) sits `at` — the id is what the
  # sweep's window filters on, so backdating `inserted_at` alone proves
  # nothing.
  defp aged_session!(tenant, at) do
    id = UUIDv7TestHelper.uuid7_from_datetime(at)
    {year, week} = :calendar.iso_week_number(at |> DateTime.to_date() |> Date.to_erl())
    :ok = Manager.create_week_partition(:websocket_sessions, tenant.id, year, week)

    {1, _} =
      Repo.insert_all("websocket_sessions", [
        %{
          id: Ecto.UUID.dump!(id),
          session_id: "aged-#{System.unique_integer([:positive])}",
          tenant_id: Ecto.UUID.dump!(tenant.id),
          client_ip: "127.0.0.1",
          client_port: 1234,
          upstream_url: "wss://example.com/ws",
          upstream_host: "example.com",
          upstream_port: 443,
          protocol: "wss",
          status: "connecting",
          headers: %{},
          metadata: %{},
          connected_at: at,
          inserted_at: at,
          updated_at: at
        }
      ])

    id
  end

  defp reload(session, tenant) do
    Ash.get!(WebSocketSession, session.id, authorize?: false, tenant: tenant.id)
  end
end

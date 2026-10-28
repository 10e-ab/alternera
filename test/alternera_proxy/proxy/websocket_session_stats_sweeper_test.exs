defmodule AlterneraProxy.Proxy.WebSocketSessionStatsSweeperTest do
  @moduledoc """
  The sweeper replaced a per-10-messages, per-session single-row UPDATE (one
  TrafficRepo checkout each) with one bulk UPDATE per tick for every session
  whose counters changed. These tests pin the properties that make dropping a
  sweep safe: absolute values, monotonic writes, and a baseline that retries
  what it could not write.

  The periodic timer is `:disabled` in test config (a tick would query from
  the sweeper's own process, outside the ExUnit sandbox) — every test drives
  `sweep_now/0` explicitly.
  """
  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import Ecto.Query
  import AlterneraProxy.TestHelpers, only: [create_tenant: 1]

  alias AlterneraProxy.Proxy.RecordingBufferTables
  alias AlterneraProxy.Proxy.WebSocketSessionStatsSweeper
  alias AlterneraProxy.TrafficRepo

  @counters_table :websocket_recorder_counters

  setup do
    # The counters table is owned by RecordingBufferTables, which the app tree
    # starts before the recording island. Standalone starts must start it first.
    if :ets.whereis(@counters_table) == :undefined do
      start_supervised!(RecordingBufferTables)
    end

    :ets.delete_all_objects(@counters_table)

    # The app tree already runs the sweeper (with its timer disabled in test
    # config); only a standalone run needs to start one. The sandbox is in
    # shared mode here (async: false), so its process sees this test's
    # connection.
    if Process.whereis(WebSocketSessionStatsSweeper) == nil do
      start_supervised!(WebSocketSessionStatsSweeper)
    end

    on_exit(fn ->
      if :ets.whereis(@counters_table) != :undefined do
        :ets.delete_all_objects(@counters_table)
      end
    end)

    :ok
  end

  test "one sweep writes the live tallies for every changed session" do
    tenant = create_tenant(%{})
    a = insert_session!(tenant.id)
    b = insert_session!(tenant.id)

    put_counters(a, tenant.id, bytes_sent: 100, bytes_received: 20, messages_sent: 3)
    put_counters(b, tenant.id, bytes_sent: 7, messages_received: 11)

    assert {:ok, 2} = WebSocketSessionStatsSweeper.sweep_now()

    assert %{bytes_sent: 100, bytes_received: 20, messages_sent: 3, messages_received: 0} =
             stats_row(a.db_id)

    assert %{bytes_sent: 7, messages_received: 11} = stats_row(b.db_id)
  end

  test "an unchanged session is not written again" do
    tenant = create_tenant(%{})
    session = insert_session!(tenant.id)
    put_counters(session, tenant.id, bytes_sent: 42)

    assert {:ok, 1} = WebSocketSessionStatsSweeper.sweep_now()
    # Nothing bumped the counters in between: the diff must find no work.
    assert {:ok, 0} = WebSocketSessionStatsSweeper.sweep_now()

    put_counters(session, tenant.id, bytes_sent: 99)
    assert {:ok, 1} = WebSocketSessionStatsSweeper.sweep_now()
    assert %{bytes_sent: 99} = stats_row(session.db_id)
  end

  test "counters never move backwards (GREATEST)" do
    # A sweep that read before a close and lands after it must not undo the
    # close path's final, higher tallies.
    tenant = create_tenant(%{})
    session = insert_session!(tenant.id)

    put_counters(session, tenant.id, bytes_sent: 500, messages_sent: 9)
    assert {:ok, 1} = WebSocketSessionStatsSweeper.sweep_now()

    put_counters(session, tenant.id, bytes_sent: 10, messages_sent: 1)
    assert {:ok, 1} = WebSocketSessionStatsSweeper.sweep_now()

    assert %{bytes_sent: 500, messages_sent: 9} = stats_row(session.db_id)
  end

  test "a session whose row has not landed yet is retried until it does" do
    # The session INSERT is still parked in WebSocketSessionBuffer: the bulk
    # UPDATE matches nothing for it, but the statement still succeeds. Such a
    # session must NOT be counted as written — otherwise it is retired from the
    # diff, and if it then goes quiet (no further messages to change its ETS
    # counters) its stats would never be written at all.
    tenant = create_tenant(%{})

    pending = %{
      session_id: "late-insert-#{System.unique_integer([:positive])}",
      db_id: Uniq.UUID.uuid7()
    }

    present = insert_session!(tenant.id)

    put_counters(pending, tenant.id, bytes_sent: 1)
    put_counters(present, tenant.id, bytes_sent: 2)

    # Only the session that exists is written; the other raises no error.
    assert {:ok, 1} = WebSocketSessionStatsSweeper.sweep_now()
    assert %{bytes_sent: 2} = stats_row(present.db_id)

    # The buffered INSERT lands. The counters have NOT changed since the last
    # sweep, so only an un-retired baseline entry can bring this row up to date.
    insert_session!(tenant.id, pending.session_id, pending.db_id)

    assert {:ok, 1} = WebSocketSessionStatsSweeper.sweep_now()
    assert %{bytes_sent: 1} = stats_row(pending.db_id)
  end

  test "rows without identity slots are skipped" do
    # WebSocketRecorder.update_stats/3 (relay finalizer) can create a counters
    # row from a bare session_id, with no tenant_id/row id to target. The close
    # that follows writes those tallies; the sweeper must ignore the row rather
    # than crash on the shape.
    tenant = create_tenant(%{})
    session = insert_session!(tenant.id)

    :ets.insert(@counters_table, {"identity-less-session", 0, 5, 5, 1, 1, nil, nil})
    put_counters(session, tenant.id, bytes_sent: 3)

    assert {:ok, 1} = WebSocketSessionStatsSweeper.sweep_now()
    assert %{bytes_sent: 3} = stats_row(session.db_id)
  end

  ## ── helpers ─────────────────────────────────────────────────────────────

  defp put_counters(session, tenant_id, values) do
    :ets.insert(
      @counters_table,
      {session.session_id, 0, Keyword.get(values, :bytes_sent, 0),
       Keyword.get(values, :bytes_received, 0), Keyword.get(values, :messages_sent, 0),
       Keyword.get(values, :messages_received, 0), Ecto.UUID.dump!(tenant_id),
       Ecto.UUID.dump!(session.db_id)}
    )
  end

  defp stats_row(db_id) do
    TrafficRepo.one(
      from(s in "websocket_sessions",
        where: s.id == type(^db_id, :binary_id),
        select: %{
          bytes_sent: s.bytes_sent,
          bytes_received: s.bytes_received,
          messages_sent: s.messages_sent,
          messages_received: s.messages_received
        }
      )
    )
  end

  defp insert_session!(tenant_id) do
    insert_session!(
      tenant_id,
      "sweeper-test-#{System.unique_integer([:positive])}",
      Uniq.UUID.uuid7()
    )
  end

  defp insert_session!(tenant_id, session_id, db_id) do
    now = DateTime.utc_now()

    record = %{
      id: Ecto.UUID.dump!(db_id),
      session_id: session_id,
      tenant_id: Ecto.UUID.dump!(tenant_id),
      client_ip: "127.0.0.1",
      client_port: 1234,
      upstream_url: "ws://upstream.test/sock",
      upstream_host: "upstream.test",
      upstream_port: 80,
      protocol: "ws",
      status: "connected",
      headers: %{},
      metadata: %{},
      connected_at: now,
      inserted_at: now,
      updated_at: now
    }

    {1, _} = TrafficRepo.insert_all("websocket_sessions", [record])
    %{db_id: db_id, session_id: session_id}
  end
end

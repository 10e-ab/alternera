defmodule AlterneraProxy.Proxy.WebSocketRecorderCountersRaceTest do
  @moduledoc """
  The per-session counters row is created lazily by whichever bump gets there
  first, in a PUBLIC ETS table written by both relay directions and by
  `update_stats/3`. So "the bump raised" and "the row is absent" are two
  different instants, and the recorder must not decide between "create it" and
  "this row is corrupt" by looking the key up again after the fact: when both
  directions open a session together, the loser sees the winner's row and
  reports the first message of a healthy session as corruption — then
  re-raises, losing the frame (observed live 2026-09-03, session
  01a06623-3328-7211-b297-f3762018f941, `not a key that exists in the table`,
  i.e. the row was ABSENT during the bump).
  """
  use AlterneraProxy.DataCase, async: true

  @moduletag :use_traffic_repo

  import AlterneraProxy.TestHelpers, only: [create_tenant: 1]

  alias AlterneraProxy.Proxy.WebSocketRecorder
  alias AlterneraProxy.TrafficRepo

  @counters_table :websocket_recorder_counters

  test "concurrent first messages on one session all land in the counters" do
    tenant = create_tenant(%{})
    {db_id, session_id} = insert_session!(tenant.id)
    ctx = ctx(db_id, session_id, tenant.id)

    on_exit(fn -> :ets.delete(@counters_table, session_id) end)

    # Both directions racing to create the same row is the live shape.
    tasks =
      for direction <- [:client_to_server, :server_to_client], _ <- 1..25 do
        Task.async(fn -> WebSocketRecorder.record_message(ctx, direction, :text, "hi") end)
      end

    assert Enum.all?(Task.await_many(tasks, 10_000), &(&1 == :ok))

    stats = WebSocketRecorder.get_session_stats(session_id)
    assert stats.messages_received == 25
    assert stats.messages_sent == 25
  end

  # A row that really is unbumpable must still be loud. This is the case the
  # discarded `:ets.member` check was there to catch, and it is caught by
  # construction instead: the create form raises too, because the row exists.
  test "a genuinely corrupt counters row still raises" do
    tenant = create_tenant(%{})
    {db_id, session_id} = insert_session!(tenant.id)
    ctx = ctx(db_id, session_id, tenant.id)

    on_exit(fn -> :ets.delete(@counters_table, session_id) end)

    :ets.insert(@counters_table, {session_id, :not_an_integer, 0, 0, 0, 0, nil, nil})

    assert_raise ArgumentError, fn ->
      WebSocketRecorder.record_message(ctx, :client_to_server, :text, "boom")
    end
  end

  defp ctx(db_id, session_id, tenant_id) do
    %{
      session_id: session_id,
      db_id: db_id,
      tenant_id: tenant_id,
      upstream_url: "ws://upstream.test/sock"
    }
  end

  defp insert_session!(tenant_id) do
    db_id = Uniq.UUID.uuid7()
    session_id = "counters-race-#{System.unique_integer([:positive])}"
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
    {db_id, session_id}
  end
end

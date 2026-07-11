defmodule ReactiveProxy.Proxy.WebSocketRecorderUntrackedSessionTest do
  @moduledoc """
  L1.1 (docs/WS_RECORDER_DROP_RETHINK.md): messages on a session that is NOT
  tracked in WebSocketRecorder's in-memory map (e.g. registered while over
  `websocket_max_in_memory_sessions`) must still be recorded — the session
  context carried on the `record_message` cast replaces the map lookup.
  Before this fix every such message was dropped with no log, no counter,
  no marker.
  """
  use ReactiveProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import Ecto.Query
  import ReactiveProxy.TestHelpers, only: [create_tenant: 1, assert_eventually: 2]

  alias ReactiveProxy.Proxy.WebSocketRecorder
  alias ReactiveProxy.TrafficRepo

  test "messages on an untracked session record via the carried session_ctx" do
    tenant = create_tenant(%{})
    {db_id, session_id} = insert_session!(tenant.id)

    # Deliberately NOT registered in the recorder's in-memory map — this is
    # the over-limit shape.
    ctx = %{
      session_id: session_id,
      db_id: db_id,
      tenant_id: tenant.id,
      upstream_url: "ws://upstream.test/sock"
    }

    :ok = WebSocketRecorder.record_message(ctx, :client_to_server, :text, "hello untracked")

    assert_eventually(
      fn -> message_count(db_id) == 1 end,
      timeout: 5_000
    )
  end

  test "a bare session_id for an untracked session is not silently accepted" do
    # Backcompat path: no ctx and no in-memory entry — the message cannot be
    # attributed. It must be loud (telemetry + warning log) rather than
    # vanish. Asserted via telemetry: deterministic, no global Logger-level
    # juggling (config/test.exs runs `level: :none`).
    session_id = "no-such-session-#{System.unique_integer([:positive])}"
    handler_id = "unattributable-test-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:reactive_proxy, :websocket_recorder, :message_unattributable],
      fn _event, measurements, metadata, _config ->
        send(test_pid, {:unattributable, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    :ok = WebSocketRecorder.record_message(session_id, :client_to_server, :text, "orphan")

    # record_message is a cast — sync on the GenServer before asserting.
    _ = :sys.get_state(WebSocketRecorder)

    assert_receive {:unattributable, %{count: 1}, %{session_id: ^session_id}}
  end

  test "messages get monotonic sequence numbers via the ETS counters (L3)" do
    tenant = create_tenant(%{})
    {db_id, session_id} = insert_session!(tenant.id)

    ctx = %{
      session_id: session_id,
      db_id: db_id,
      tenant_id: tenant.id,
      upstream_url: "ws://upstream.test/sock"
    }

    :ok = WebSocketRecorder.record_message(ctx, :client_to_server, :text, "one")
    :ok = WebSocketRecorder.record_message(ctx, :server_to_client, :text, "two")
    :ok = WebSocketRecorder.record_message(ctx, :client_to_server, :text, "three")

    assert_eventually(
      fn ->
        seqs =
          TrafficRepo.all(
            from(m in "websocket_messages",
              where: m.session_id == type(^db_id, :binary_id),
              order_by: m.sequence_number,
              select: m.sequence_number
            )
          )

        seqs == [1, 2, 3]
      end,
      timeout: 5_000
    )

    # Live counters reflect both directions (L3 ETS table).
    stats = WebSocketRecorder.get_session_stats(session_id)
    assert stats.messages_received == 2
    assert stats.messages_sent == 1
    assert stats.bytes_received == byte_size("one") + byte_size("three")
    assert stats.bytes_sent == byte_size("two")
  end

  test "recording gaps are stamped on the session row (L1.2)" do
    tenant = create_tenant(%{})
    {db_id, session_id} = insert_session!(tenant.id)

    ctx = %{
      session_id: session_id,
      db_id: db_id,
      tenant_id: tenant.id,
      upstream_url: "ws://upstream.test/sock"
    }

    WebSocketRecorder.record_recording_skip(ctx)
    WebSocketRecorder.record_recording_skip(ctx)
    WebSocketRecorder.record_recording_stopped(ctx, "pmd_inflate_error:server_to_client")

    assert_eventually(
      fn ->
        row =
          TrafficRepo.one(
            from(s in "websocket_sessions",
              where: s.id == type(^db_id, :binary_id),
              select: %{
                skipped: s.messages_recording_skipped,
                stopped: s.recording_stopped_reason
              }
            )
          )

        row.skipped == 2 and row.stopped == "pmd_inflate_error:server_to_client"
      end,
      timeout: 5_000
    )
  end

  ## ── helpers ─────────────────────────────────────────────────────────────

  defp insert_session!(tenant_id) do
    db_id = Uniq.UUID.uuid7()
    session_id = "untracked-test-#{System.unique_integer([:positive])}"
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

  defp message_count(session_db_id) do
    TrafficRepo.one(
      from(m in "websocket_messages",
        where: m.session_id == type(^session_db_id, :binary_id),
        select: count()
      )
    )
  end
end

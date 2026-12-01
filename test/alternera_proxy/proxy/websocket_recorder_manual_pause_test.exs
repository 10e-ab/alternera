defmodule AlterneraProxy.Proxy.WebSocketRecorderManualPauseTest do
  @moduledoc """
  Regression test for the WebSocket twin of the HTTP manual-pause recording
  bug: an admin's manual recording pause must skip WS messages even for
  tenants with `rate_limit_enabled: false`, because
  `RateLimitChecker.check_websocket_limit/1` short-circuits to
  `{:ok, :record}` for such tenants without consulting the mode table.
  The HTTP path has an equivalent test in
  `test/integration/reverse_proxy_recording_test.exs`.
  """
  # async: false — the rows are written by the named WebSocketMessageBuffer,
  # which reaches the test's data only in shared sandbox mode. Run async, no
  # row ever lands, so "paused → 0 rows" holds vacuously and "resumed → 1 row"
  # times out.
  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import Ecto.Query
  import AlterneraProxy.TestHelpers, only: [create_tenant: 1, assert_eventually: 2]

  alias AlterneraProxy.Proxy.WebSocketRecorder
  alias AlterneraProxy.RateLimiting.RateLimitChecker
  alias AlterneraProxy.TrafficRepo

  test "a manual WS pause skips message recording; resume restores it" do
    tenant = create_tenant(%{})
    {db_id, session_id} = insert_session!(tenant.id)

    ctx = %{
      session_id: session_id,
      db_id: db_id,
      tenant_id: tenant.id,
      upstream_url: "ws://upstream.test/sock"
    }

    :ok = RateLimitChecker.manual_pause(tenant.id, :websocket)
    on_exit(fn -> RateLimitChecker.manual_resume(tenant.id, :websocket) end)

    :ok = WebSocketRecorder.record_message(ctx, :client_to_server, :text, "paused-msg")

    # record_message hands off async work — sync on the recorder, then give
    # a persist that (wrongly) slipped through time to land before asserting.
    # The :sys.get_state above is the real synchronization; the sleep only
    # covers a further async hop, so it does not need to be long.
    _ = :sys.get_state(WebSocketRecorder)
    Process.sleep(150)

    assert message_count(db_id) == 0,
           "a message arriving under a manual WS pause must not be recorded"

    # Bytes still count toward the live session totals (matches the
    # rate-limited branch), even though the message row was skipped.
    stats = WebSocketRecorder.get_session_stats(session_id)
    assert stats.bytes_received == byte_size("paused-msg")
    assert stats.messages_received == 0

    # Resuming restores recording — proving the paused-state zero above came
    # from the pause gate, not a broken recording pipeline.
    :ok = RateLimitChecker.manual_resume(tenant.id, :websocket)

    :ok = WebSocketRecorder.record_message(ctx, :client_to_server, :text, "resumed-msg")

    assert_eventually(
      fn -> assert message_count(db_id) == 1 end,
      timeout: 5_000
    )
  end

  ## ── helpers ─────────────────────────────────────────────────────────────

  defp insert_session!(tenant_id) do
    db_id = Uniq.UUID.uuid7()
    session_id = "manual-pause-test-#{System.unique_integer([:positive])}"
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

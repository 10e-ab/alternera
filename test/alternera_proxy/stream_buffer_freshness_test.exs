defmodule AlterneraProxy.StreamBufferFreshnessTest do
  @moduledoc """
  Live-tail freshness gate (docs/WS_RECORDER_DROP_RETHINK.md): rows that
  land in the DB long after capture (a recording-buffer backlog draining
  after a burst) must be recorded but NOT broadcast to the monitor's live
  stream — the UI was streaming 8-minute-old messages as "new" after load
  tests.
  """
  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import Ecto.Query
  import AlterneraProxy.TestHelpers, only: [assert_eventually: 2]

  alias AlterneraProxy.Proxy.WebSocketMessageBuffer
  alias AlterneraProxy.StreamBuffer
  alias AlterneraProxy.Testing.TestExecutionBuffer
  alias AlterneraProxy.Testing.TestExecutionRecorder
  alias AlterneraProxy.TrafficRepo

  describe "fresh?/2" do
    test "recent timestamps are fresh" do
      assert StreamBuffer.fresh?(DateTime.utc_now())
      assert StreamBuffer.fresh?(DateTime.add(DateTime.utc_now(), -2, :second))
    end

    test "old timestamps are stale" do
      refute StreamBuffer.fresh?(DateTime.add(DateTime.utc_now(), -30, :second))
      refute StreamBuffer.fresh?(DateTime.add(DateTime.utc_now(), -480, :second))
    end

    test "the age threshold is an argument" do
      ts = DateTime.add(DateTime.utc_now(), -30, :second)
      assert StreamBuffer.fresh?(ts, 60)
      refute StreamBuffer.fresh?(ts, 10)
    end

    test "missing or non-DateTime timestamps default to fresh (broadcast)" do
      assert StreamBuffer.fresh?(nil)
      assert StreamBuffer.fresh?(:whatever)
    end
  end

  describe "WebSocketMessageBuffer live-tail gate" do
    test "stale-landing rows are inserted but not broadcast; fresh rows are both" do
      tenant_id = Ecto.UUID.generate()
      stream_type = AlterneraProxy.StreamTypes.websocket_messages(tenant_id)

      StreamBuffer.subscribe([stream_type], self(), [])
      on_exit(fn -> StreamBuffer.unsubscribe(self()) end)

      # A row captured 8 minutes ago, landing NOW (backlog-drain shape).
      stale = message_record(tenant_id, DateTime.add(DateTime.utc_now(), -480, :second), "stale")
      fresh = message_record(tenant_id, DateTime.utc_now(), "fresh")

      WebSocketMessageBuffer.record_message_async(stale.db_record, stale.attrs)
      WebSocketMessageBuffer.record_message_async(fresh.db_record, fresh.attrs)

      # Both rows land in the DB — recording is never affected by the gate.
      assert_eventually(
        fn ->
          assert TrafficRepo.one(
                   from(m in "websocket_messages",
                     where: m.tenant_id == type(^tenant_id, :binary_id),
                     select: count()
                   )
                 ) == 2
        end,
        timeout: 5_000
      )

      # Only the fresh row reaches the live stream.
      assert_receive {:stream_batch, ^stream_type, batch}, 3_000

      previews =
        Enum.map(batch.messages, fn {:websocket_message_created, m} -> m.payload_preview end)

      assert "fresh" in previews
      refute "stale" in previews

      refute_receive {:stream_batch, ^stream_type, %{messages: [_ | _]}}, 300
    end
  end

  describe "TestExecutionBuffer live-tail gate" do
    test "stale-landing executions insert but do not broadcast; fresh ones do both" do
      test_pid = self()

      broadcast_fn = fn record_id, data ->
        send(test_pid, {:test_broadcast, record_id, data.marker})
      end

      # The buffer table is a shared global — other tests running in the same
      # suite can land their own execution rows in it. Drain whatever is
      # already there so their rows don't inflate our flush count.
      {:ok, _} = TestExecutionBuffer.flush()

      # Seed the buffer table directly with the stored tuple shape — a fresh
      # capture and one 8 minutes old (backlog-drain shape).
      fresh_id = seed_execution(DateTime.utc_now(), %{marker: :fresh}, broadcast_fn)

      _stale_id =
        seed_execution(
          DateTime.add(DateTime.utc_now(), -480, :second),
          %{marker: :stale},
          broadcast_fn
        )

      {:ok, flushed} = TestExecutionBuffer.flush()

      # >= not ==: a concurrent test can still insert between our drain and
      # this flush; the property under test is that BOTH our rows flushed
      # (fresh broadcasts, stale doesn't), not the exact global count.
      assert flushed >= 2

      assert_receive {:test_broadcast, ^fresh_id, :fresh}, 1_000
      refute_receive {:test_broadcast, _, :stale}, 100
    end
  end

  defp seed_execution(captured_at, execution_data, broadcast_fn) do
    # db_record columns must match the test_executions table exactly (the
    # recorder passes attrs verbatim); the broadcast payload (execution_data)
    # is free-form and carries the test marker.
    {record_id, db_record} =
      TestExecutionRecorder.build_db_record(%{
        test_id: Ecto.UUID.generate(),
        tenant_id: Ecto.UUID.generate(),
        execution_type: "mock",
        execution_result: "success"
      })

    :ets.insert(
      :test_execution_buffer,
      {record_id, {db_record, execution_data, broadcast_fn, captured_at}}
    )

    record_id
  end

  defp message_record(tenant_id, captured_at, preview) do
    id = Uniq.UUID.uuid7()
    session_db_id = Uniq.UUID.uuid7()

    attrs = %{
      id: id,
      session_id: session_db_id,
      tenant_id: tenant_id,
      direction: "client_to_server",
      message_type: "text",
      payload_size: byte_size(preview),
      payload_preview: preview,
      sequence_number: 1,
      timestamp: captured_at,
      opcode: 1,
      is_truncated: false,
      upstream_url: "ws://upstream.test/sock"
    }

    db_record = %{
      id: Ecto.UUID.dump!(id),
      session_id: Ecto.UUID.dump!(session_db_id),
      tenant_id: Ecto.UUID.dump!(tenant_id),
      direction: "client_to_server",
      message_type: "text",
      opcode: 1,
      payload_size: byte_size(preview),
      payload_preview: preview,
      payload_text: preview,
      payload_binary: nil,
      payload_file_path: nil,
      payload_storage_type: "inline_text",
      sequence_number: 1,
      timestamp: captured_at,
      is_truncated: false,
      is_masked: false,
      is_compressed: false,
      is_fragmented: false,
      inserted_at: DateTime.utc_now(),
      updated_at: DateTime.utc_now()
    }

    %{attrs: attrs, db_record: db_record}
  end
end

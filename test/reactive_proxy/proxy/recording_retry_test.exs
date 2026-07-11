defmodule ReactiveProxy.Proxy.RecordingRetryTest do
  @moduledoc """
  L1.3 (docs/WS_RECORDER_DROP_RETHINK.md): recording buffers must never
  silently delete rows on insert failure — transient errors keep rows for
  retry, poison rows are quarantined individually so their batchmates land,
  and replaying an already-landed row is an idempotent no-op.
  """
  use ReactiveProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import Ecto.Query
  import ReactiveProxy.TestHelpers, only: [create_tenant: 1]

  alias ReactiveProxy.Proxy.RecordingRetry
  alias ReactiveProxy.Proxy.WebSocketMessageBuffer
  alias ReactiveProxy.TrafficRepo

  describe "classify/1" do
    test "connection errors are retriable" do
      assert RecordingRetry.classify(%DBConnection.ConnectionError{message: "refused"}) ==
               :retriable
    end

    test "transient SQLSTATE classes are retriable" do
      for pg_code <- ~w(08006 40001 40P01 53300 57P01 58000 XX000) do
        assert RecordingRetry.classify(%Postgrex.Error{postgres: %{pg_code: pg_code}}) ==
                 :retriable
      end
    end

    test "data-rejection SQLSTATEs are poison" do
      for pg_code <- ~w(23502 23503 23514 22P02 42703) do
        assert RecordingRetry.classify(%Postgrex.Error{postgres: %{pg_code: pg_code}}) ==
                 :poison
      end
    end

    test "unknown exceptions default to retriable" do
      # Keeping a row too long is recoverable; deleting it is not.
      assert RecordingRetry.classify(%RuntimeError{message: "?"}) == :retriable
    end
  end

  describe "insert_classified/2" do
    setup do
      tenant = create_tenant(%{})
      session_id = insert_session!(tenant.id)
      %{tenant: tenant, session_id: session_id}
    end

    test "inserts a valid row", ctx do
      record = message_db_record(ctx.session_id, ctx.tenant.id)

      assert {:ok, 1} = RecordingRetry.insert_classified("websocket_messages", [record])
      assert message_count(record.id) == 1
    end

    test "replaying an already-landed row is an idempotent no-op", ctx do
      record = message_db_record(ctx.session_id, ctx.tenant.id)

      assert {:ok, 1} = RecordingRetry.insert_classified("websocket_messages", [record])
      assert {:ok, 0} = RecordingRetry.insert_classified("websocket_messages", [record])
      assert message_count(record.id) == 1
    end

    test "a row the DB permanently rejects classifies as poison", ctx do
      poison = message_db_record(ctx.session_id, ctx.tenant.id, %{direction: nil})

      assert {:error, :poison, %Postgrex.Error{}} =
               RecordingRetry.insert_classified("websocket_messages", [poison])
    end
  end

  describe "WebSocketMessageBuffer poison-batch salvage" do
    setup do
      tenant = create_tenant(%{})
      session_id = insert_session!(tenant.id)
      %{tenant: tenant, session_id: session_id}
    end

    test "good rows land and only the poison row is quarantined", ctx do
      good1 = message_db_record(ctx.session_id, ctx.tenant.id)
      poison = message_db_record(ctx.session_id, ctx.tenant.id, %{direction: nil})
      good2 = message_db_record(ctx.session_id, ctx.tenant.id)

      Enum.each([good1, poison, good2], &seed_buffer(&1, ctx.tenant.id))

      {:ok, _flushed} = WebSocketMessageBuffer.flush()

      assert message_count(good1.id) == 1
      assert message_count(good2.id) == 1
      assert message_count(poison.id) == 0

      # The poison row was quarantined (removed) and the good rows landed —
      # nothing is left behind to retry forever.
      for record <- [good1, poison, good2] do
        assert :ets.lookup(:websocket_message_buffer, record.id) == []
      end
    end
  end

  ## ── helpers ─────────────────────────────────────────────────────────────

  defp insert_session!(tenant_id) do
    id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

    record = %{
      id: Ecto.UUID.dump!(id),
      session_id: "recording-retry-test-#{System.unique_integer([:positive])}",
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
    id
  end

  defp message_db_record(session_id, tenant_id, overrides \\ %{}) do
    now = DateTime.utc_now()

    Map.merge(
      %{
        id: Ecto.UUID.dump!(Uniq.UUID.uuid7()),
        session_id: Ecto.UUID.dump!(session_id),
        tenant_id: Ecto.UUID.dump!(tenant_id),
        direction: "client_to_server",
        message_type: "text",
        opcode: 1,
        payload_size: 5,
        payload_preview: "hello",
        payload_text: "hello",
        payload_binary: nil,
        payload_file_path: nil,
        payload_storage_type: "inline_text",
        sequence_number: 1,
        timestamp: now,
        is_truncated: false,
        is_masked: false,
        is_compressed: false,
        is_fragmented: false,
        inserted_at: now,
        updated_at: now
      },
      overrides
    )
  end

  defp message_count(raw_id) do
    id = Ecto.UUID.load!(raw_id)

    TrafficRepo.one(
      from(m in "websocket_messages",
        where: m.id == type(^id, :binary_id),
        select: count()
      )
    )
  end

  # Mimics WebSocketMessageBuffer.buffer_record/2's stored tuple shape.
  defp seed_buffer(db_record, tenant_id) do
    attrs = %{
      id: Ecto.UUID.load!(db_record.id),
      session_id: Ecto.UUID.load!(db_record.session_id),
      tenant_id: tenant_id,
      direction: db_record.direction || "client_to_server",
      message_type: db_record.message_type,
      payload_size: db_record.payload_size,
      payload_preview: db_record.payload_preview,
      sequence_number: db_record.sequence_number,
      timestamp: db_record.timestamp,
      opcode: db_record.opcode,
      upstream_url: "ws://upstream.test/sock"
    }

    :ets.insert(
      :websocket_message_buffer,
      {db_record.id, {db_record, attrs, System.monotonic_time(:millisecond)}}
    )
  end
end

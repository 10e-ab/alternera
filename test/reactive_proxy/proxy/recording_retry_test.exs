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

    test "client-side encode errors are poison: those bytes can never be encoded" do
      # F8 (docs/CONFORMANCE_FINDINGS.md): a non-UTF-8 header name reached a
      # jsonb column; the JSON encoder raised BEFORE the server saw the row,
      # so there is no pg_code — and the batch was retried once a second,
      # forever.
      assert RecordingRetry.classify(%Jason.EncodeError{message: "invalid byte 0x85 in <<…>>"}) ==
               :poison

      assert RecordingRetry.classify(%DBConnection.EncodeError{message: "expected a binary"}) ==
               :poison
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

  describe "insert_classified/2 with bytes Postgrex cannot encode" do
    setup do
      tenant = create_tenant(%{})
      session_id = insert_session!(tenant.id)
      %{tenant: tenant, session_id: session_id}
    end

    test "a non-UTF-8 value in a text column is rejected by the server: poison", ctx do
      poison =
        message_db_record(ctx.session_id, ctx.tenant.id, %{payload_text: "header" <> <<0x85>>})

      assert {:error, :poison, %Postgrex.Error{postgres: %{pg_code: "22021"}}} =
               RecordingRetry.insert_classified("websocket_messages", [poison])
    end

    test "a non-UTF-8 key in a jsonb column fails in the JSON encoder: poison, not transient",
         ctx do
      # This is the F8 shape: the header map goes to jsonb, and the encoder
      # raises client-side with no SQLSTATE.
      poison =
        message_db_record(ctx.session_id, ctx.tenant.id, %{metadata: %{"header\x85" => "v"}})

      assert {:error, :poison, %Jason.EncodeError{}} =
               RecordingRetry.insert_classified("websocket_messages", [poison])
    end

    test "its batchmates land and it is quarantined instead of retried forever", ctx do
      good1 = message_db_record(ctx.session_id, ctx.tenant.id)

      poison =
        message_db_record(ctx.session_id, ctx.tenant.id, %{metadata: %{"header\x85" => "v"}})

      good2 = message_db_record(ctx.session_id, ctx.tenant.id)

      Enum.each([good1, poison, good2], &seed_buffer(&1, ctx.tenant.id))

      {:ok, _flushed} = WebSocketMessageBuffer.flush()

      assert message_count(good1.id) == 1
      assert message_count(good2.id) == 1
      assert message_count(poison.id) == 0

      for record <- [good1, poison, good2] do
        assert :ets.lookup(:websocket_message_buffer, record.id) == []
      end
    end
  end

  describe "bounded retry" do
    test "a row is overdue once it has waited max_age or longer" do
      refute RecordingRetry.retry_exhausted?(1_000, 500, 1_499)
      assert RecordingRetry.retry_exhausted?(1_000, 500, 1_500)
      assert RecordingRetry.overdue_ids([{:a, 0}, {:b, 900}, {:c, 100}], 500, 1_000) == [:a, :c]
    end

    test "the window is configured and positive" do
      assert RecordingRetry.max_age_ms() ==
               Application.get_env(:reactive_proxy, :recording_retry)[:max_age_ms]

      assert is_integer(RecordingRetry.max_age_ms()) and RecordingRetry.max_age_ms() > 0
    end

    test "salvage quarantines an overdue row that fails again, keeps a fresh one, lands the rest" do
      test = self()
      transient = %DBConnection.ConnectionError{message: "down"}

      insert = fn _table, [%{id: id}] ->
        if id == :lands, do: {:ok, 1}, else: {:error, :retriable, transient}
      end

      result =
        RecordingRetry.salvage_row_by_row(
          "t",
          [{:overdue, %{id: :overdue}}, {:fresh, %{id: :fresh}}, {:lands, %{id: :lands}}],
          "[test]",
          %{
            durable: fn id -> send(test, {:durable, id}) end,
            quarantine: fn id, _e -> send(test, {:quarantine, id}) end,
            exhausted: fn id, _e -> send(test, {:exhausted, id}) end
          },
          insert: insert,
          exhausted?: &(&1 == :overdue)
        )

      assert result == %{durable: 1, retriable: 1, quarantined: 0, exhausted: 1}
      assert_received {:durable, :lands}
      assert_received {:exhausted, :overdue}
      refute_received {:quarantine, _}
      refute_received {:exhausted, :fresh}
    end

    test "without an exhausted callback, an overdue row goes through quarantine" do
      test = self()

      result =
        RecordingRetry.salvage_row_by_row(
          "t",
          [{:overdue, %{id: :overdue}}],
          "[test]",
          %{
            durable: fn _ -> :ok end,
            quarantine: fn id, _e -> send(test, {:quarantine, id}) end
          },
          insert: fn _, _ -> {:error, :retriable, %RuntimeError{message: "?"}} end,
          exhausted?: fn _ -> true end
        )

      assert result.exhausted == 1
      assert_received {:quarantine, :overdue}
    end

    test "without an exhausted? predicate, nothing is ever quarantined for being old" do
      result =
        RecordingRetry.salvage_row_by_row(
          "t",
          [{:row, %{id: :row}}],
          "[test]",
          %{durable: fn _ -> :ok end, quarantine: fn _, _ -> flunk("must not quarantine") end},
          insert: fn _, _ -> {:error, :retriable, %RuntimeError{message: "?"}} end
        )

      assert result == %{durable: 0, retriable: 1, quarantined: 0, exhausted: 0}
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

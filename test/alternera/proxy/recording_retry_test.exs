defmodule Alternera.Proxy.RecordingRetryTest do
  @moduledoc """
  L1.3 (docs/design/WS_RECORDER_DROP_RETHINK.md): recording buffers must never
  silently delete rows on insert failure — transient errors keep rows for
  retry, poison rows are quarantined individually so their batchmates land,
  and replaying an already-landed row is an idempotent no-op.
  """
  use Alternera.DataCase, async: false

  @moduletag :use_traffic_repo

  import Ecto.Query
  import ExUnit.CaptureLog
  import Alternera.TestHelpers, only: [create_tenant: 1]

  alias Alternera.Proxy.RecordingRetry
  alias Alternera.Proxy.RecordingRetry.PoolExitError
  alias Alternera.Proxy.WebSocketMessageBuffer
  alias Alternera.TrafficRepo
  alias Ash.Error.Changes.InvalidAttribute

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
      assert RecordingRetry.classify(%ErlangError{original: {:invalid_byte, 0x85}}) == :poison

      # A value that stops inside a UTF-8 sequence ("caf\xE9") raises
      # `:unexpected_end`. It was retriable, and one such row kept its whole
      # batch from landing for the ten-minute retry window.
      # A term with no encoder at all raises another exception.
      assert RecordingRetry.classify(%Protocol.UndefinedError{protocol: JSON.Encoder, value: {1}}) ==
               :poison

      for reason <- [:unexpected_end, {:unexpected_sequence, "\xE9"}, {:unsupported_type, self()}] do
        assert RecordingRetry.classify(%ErlangError{original: reason}) == :poison
      end

      assert RecordingRetry.classify(%Jason.EncodeError{message: "invalid byte 0x85 in <<…>>"}) ==
               :poison

      assert RecordingRetry.classify(%DBConnection.EncodeError{message: "expected a binary"}) ==
               :poison
    end

    test "unknown exceptions default to retriable" do
      # Keeping a row too long is recoverable; deleting it is not.
      assert RecordingRetry.classify(%RuntimeError{message: "?"}) == :retriable
    end

    test "an Ash writer's rejected data is poison, not a retriable unknown" do
      # A writer that creates through Ash gets an error class struct back
      # instead of a raise, so none of the shapes above are what the
      # classifier sees on that path. Falling to the catch-all would burn the
      # whole ladder on a validation failure before logging it.
      invalid =
        Ash.Error.to_error_class(
          InvalidAttribute.exception(field: :tenant_id, message: "is required")
        )

      assert %Ash.Error.Invalid{} = invalid
      assert RecordingRetry.classify(invalid) == :poison
    end

    test "an Ash error that wraps an outage is still retriable" do
      # The row is fine and the pool is not: quarantining it would delete a
      # good recording because the database was down.
      wrapped =
        Ash.Error.to_error_class(%Ash.Error.Unknown.UnknownError{
          error: %DBConnection.ConnectionError{message: "queue timeout"}
        })

      assert RecordingRetry.classify(%Ash.Error.Invalid{errors: wrapped.errors}) == :retriable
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

  describe "insert_with_retry/3" do
    setup do
      tenant = create_tenant(%{})
      session_id = insert_session!(tenant.id)
      %{tenant: tenant, session_id: session_id}
    end

    test "a transient failure is retried until the row lands, not lost", ctx do
      record = message_db_record(ctx.session_id, ctx.tenant.id)
      attempts = :counters.new(1, [])

      # Two pool failures, then the real insert — the shape a direct writer
      # meets when a burst of recording tasks exhausts the TrafficRepo pool.
      insert = fn table, records ->
        :counters.add(attempts, 1, 1)

        if :counters.get(attempts, 1) <= 2 do
          {:error, :retriable, %DBConnection.ConnectionError{message: "queue timeout"}}
        else
          RecordingRetry.insert_classified(table, records)
        end
      end

      assert {:ok, 1} =
               RecordingRetry.insert_with_retry("websocket_messages", [record],
                 insert: insert,
                 backoffs: [0, 0, 0]
               )

      assert :counters.get(attempts, 1) == 3
      assert message_count(record.id) == 1
    end

    test "the ladder is bounded: an outage that never ends returns instead of looping", ctx do
      record = message_db_record(ctx.session_id, ctx.tenant.id)
      attempts = :counters.new(1, [])

      insert = fn _table, _records ->
        :counters.add(attempts, 1, 1)
        {:error, :retriable, %DBConnection.ConnectionError{message: "queue timeout"}}
      end

      # A direct writer holds the only copy of the row in its own memory, so
      # unlike a buffer it cannot retry forever — one sleeping process per
      # unrecorded row would outlive the outage. The caller logs the loss.
      assert {:error, :retriable, %DBConnection.ConnectionError{}} =
               RecordingRetry.insert_with_retry("websocket_messages", [record],
                 insert: insert,
                 backoffs: [0, 0]
               )

      # The first attempt plus one per backoff step.
      assert :counters.get(attempts, 1) == 3
      assert message_count(record.id) == 0
    end

    test "a poison row is returned at once — retrying identical bytes cannot help", ctx do
      poison = message_db_record(ctx.session_id, ctx.tenant.id, %{direction: nil})
      attempts = :counters.new(1, [])

      insert = fn table, records ->
        :counters.add(attempts, 1, 1)
        RecordingRetry.insert_classified(table, records)
      end

      assert {:error, :poison, %Postgrex.Error{}} =
               RecordingRetry.insert_with_retry("websocket_messages", [poison],
                 insert: insert,
                 backoffs: [0, 0, 0]
               )

      assert :counters.get(attempts, 1) == 1
    end

    test "it defaults to a real, idempotent insert", ctx do
      record = message_db_record(ctx.session_id, ctx.tenant.id)

      assert {:ok, 1} = RecordingRetry.insert_with_retry("websocket_messages", [record])
      assert message_count(record.id) == 1

      # Inherits insert_classified/2's on_conflict: :nothing — replaying a row
      # that already landed is a no-op, not a unique_violation read as poison.
      # The count is "rows now durable", so the replay reports 1, not 0: the
      # only unique index is (tenant_id, id), so a skipped row is one whose own
      # id is already there. Callers log a lost row on {:error, _}, and a
      # zero-count success would make an idempotent replay look like data loss.
      assert {:ok, 1} = RecordingRetry.insert_with_retry("websocket_messages", [record])
      assert message_count(record.id) == 1
    end
  end

  describe "run_with_retry/2" do
    # The thunk-shaped sibling of insert_with_retry/3, for the direct writers
    # whose work is not one insert_all, such as ConnectionRecorder's UPDATEs.

    test "a returned value is success and is handed back untouched" do
      assert {:ok, {1, nil}} = RecordingRetry.run_with_retry(fn -> {1, nil} end)
    end

    test "a raised transient error is retried until the work succeeds" do
      attempts = :counters.new(1, [])

      fun = fn ->
        :counters.add(attempts, 1, 1)

        if :counters.get(attempts, 1) <= 2 do
          raise DBConnection.ConnectionError, "queue timeout"
        else
          :done
        end
      end

      assert {:ok, :done} = RecordingRetry.run_with_retry(fun, backoffs: [0, 0, 0])
      assert :counters.get(attempts, 1) == 3
    end

    test "the ladder is bounded, and the caller is handed the error to log" do
      attempts = :counters.new(1, [])

      fun = fn ->
        :counters.add(attempts, 1, 1)
        raise DBConnection.ConnectionError, "queue timeout"
      end

      assert {:error, :retriable, %DBConnection.ConnectionError{}} =
               RecordingRetry.run_with_retry(fun, backoffs: [0, 0])

      assert :counters.get(attempts, 1) == 3
    end

    test "a poison failure returns at once — the ladder is not entered" do
      attempts = :counters.new(1, [])

      fun = fn ->
        :counters.add(attempts, 1, 1)
        raise %Postgrex.Error{postgres: %{pg_code: "23502"}}
      end

      assert {:error, :poison, %Postgrex.Error{}} =
               RecordingRetry.run_with_retry(fun, backoffs: [0, 0, 0])

      assert :counters.get(attempts, 1) == 1
    end

    test "an {:error, reason} return is a failure, not a value" do
      # An Ash create reports failure this way rather than raising, so the
      # runner has to treat it as one or it would "succeed".
      attempts = :counters.new(1, [])

      fun = fn ->
        :counters.add(attempts, 1, 1)
        {:error, %DBConnection.ConnectionError{message: "queue timeout"}}
      end

      assert {:error, :retriable, %DBConnection.ConnectionError{}} =
               RecordingRetry.run_with_retry(fun, backoffs: [0])

      assert :counters.get(attempts, 1) == 2
    end

    test "a checkout that exits is caught and classified, not left to kill the writer" do
      # These writers run in bare spawns; before this an exit took the row with
      # it and logged nothing at all.
      attempts = :counters.new(1, [])

      fun = fn ->
        :counters.add(attempts, 1, 1)
        exit(:timeout)
      end

      assert {:error, :retriable, %PoolExitError{reason: :timeout}} =
               RecordingRetry.run_with_retry(fun, backoffs: [0])

      assert :counters.get(attempts, 1) == 2
    end

    test "an Ash validation failure returns on the first attempt" do
      # The whole point of classifying an Ash writer's error: identical attrs
      # earn an identical verdict, so the three sleeps would only delay the
      # log line that tells the operator the event is gone.
      attempts = :counters.new(1, [])

      fun = fn ->
        :counters.add(attempts, 1, 1)

        {:error,
         Ash.Error.to_error_class(
           InvalidAttribute.exception(field: :traffic_type, message: "invalid")
         )}
      end

      assert {:error, :poison, %Ash.Error.Invalid{}} =
               RecordingRetry.run_with_retry(fun, backoffs: [0, 0, 0])

      assert :counters.get(attempts, 1) == 1
    end

    test "an ownership error skips the ladder — no delay can fix it" do
      attempts = :counters.new(1, [])

      fun = fn ->
        :counters.add(attempts, 1, 1)
        raise DBConnection.OwnershipError, "cannot find ownership process"
      end

      assert {:error, :retriable, %DBConnection.OwnershipError{}} =
               RecordingRetry.run_with_retry(fun, backoffs: [0, 0, 0])

      assert :counters.get(attempts, 1) == 1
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

    test "bytes a jsonb column cannot hold are escaped and the row is stored", ctx do
      # The F8 shape (a header map headed for jsonb: the encoder raises
      # client-side, with no SQLSTATE), a value that ends inside a UTF-8
      # sequence, which was classed transient, and a NUL the server refuses.
      for {metadata, stored} <- [
            {%{"header\x85" => "v"}, %{"header\\x85" => "v"}},
            {%{"q" => "caf\xE9"}, %{"q" => "caf\\xE9"}},
            {%{"q" => ["a", <<"a", 0, "b">>]}, %{"q" => ["a", "a\\x00b"]}},
            {%{"value" => {:ok, "caf\xE9"}}, %{"value" => ~S({:ok, <<99, 97, 102, 233>>})}}
          ] do
        row = message_db_record(ctx.session_id, ctx.tenant.id, %{metadata: metadata})

        assert {:ok, 1} = RecordingRetry.insert_classified("websocket_messages", [row])
        assert message_metadata(row.id) == stored
      end
    end

    test "a row with bytes jsonb cannot hold lands with its batchmates, the bytes escaped",
         ctx do
      good1 = message_db_record(ctx.session_id, ctx.tenant.id)

      rows =
        for metadata <- [
              %{"header\x85" => "v"},
              %{"q" => "caf\xE9"},
              %{"q" => ["a", <<"a", 0, "b">>]}
            ] do
          message_db_record(ctx.session_id, ctx.tenant.id, %{metadata: metadata})
        end

      good2 = message_db_record(ctx.session_id, ctx.tenant.id)

      Enum.each([good1] ++ rows ++ [good2], &seed_buffer(&1, ctx.tenant.id))

      # ONE flush: the batch must not wait for the retry window.
      {:ok, _flushed} = WebSocketMessageBuffer.flush()

      assert message_count(good1.id) == 1
      assert message_count(good2.id) == 1

      assert Enum.map(rows, &message_metadata(&1.id)) == [
               %{"header\\x85" => "v"},
               %{"q" => "caf\\xE9"},
               %{"q" => ["a", "a\\x00b"]}
             ]

      for record <- [good1, good2 | rows] do
        assert :ets.lookup(:websocket_message_buffer, record.id) == []
      end
    end

    test "a row nothing can repair is quarantined and its batchmates land", ctx do
      good1 = message_db_record(ctx.session_id, ctx.tenant.id)

      # A text column, not jsonb: a top-level binary is left as it is.
      poison =
        message_db_record(ctx.session_id, ctx.tenant.id, %{payload_text: "header" <> <<0x85>>})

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

  describe "known_transient?/1" do
    test "connection-availability failures are known transient" do
      assert RecordingRetry.known_transient?(%DBConnection.ConnectionError{message: "down"})
      assert RecordingRetry.known_transient?(%PoolExitError{reason: :timeout})

      for pg_code <- ~w(08006 40001 53300 57P01 58000 XX000) do
        assert RecordingRetry.known_transient?(%Postgrex.Error{postgres: %{pg_code: pg_code}})
      end
    end

    test "an exception the classifier does not recognise is NOT known transient" do
      # This is what the retry budget exists for: it is retriable only because
      # deleting an unknown-failure row would be worse, not because we know it
      # will pass later.
      refute RecordingRetry.known_transient?(%RuntimeError{message: "?"})
      refute RecordingRetry.known_transient?(%Postgrex.Error{postgres: %{pg_code: "23502"}})
    end
  end

  describe "bounded retry" do
    test "a row is overdue once it has waited max_age or longer" do
      rows = [{:a, %{}, 0}, {:b, %{}, 900}, {:c, %{}, 100}]
      unknown = %RuntimeError{message: "?"}

      max_age = RecordingRetry.max_age_ms()
      assert RecordingRetry.overdue_ids(rows, unknown, max_age + 500) == [:a, :c]
      assert RecordingRetry.overdue_ids(rows, unknown, max_age + 899) == [:a, :c]
      assert RecordingRetry.overdue_ids(rows, unknown, max_age) == [:a]
      assert RecordingRetry.overdue_ids(rows, unknown, max_age - 1) == []
    end

    test "rows stamped with a DateTime are aged too, not crashed on" do
      # TestExecutionBuffer stamps `DateTime.utc_now()` (it also feeds that to
      # StreamBuffer.fresh?/1); the proxy buffers stamp monotonic ms.
      # Subtracting a DateTime raised inside the flush and took the buffer's
      # GenServer down with it.
      unknown = %RuntimeError{message: "?"}
      max_age = RecordingRetry.max_age_ms()
      old = DateTime.add(DateTime.utc_now(), -max_age - 1_000, :millisecond)

      rows = [{:old, %{}, old}, {:now, %{}, DateTime.utc_now()}]

      assert RecordingRetry.overdue_ids(rows, unknown, 0) == [:old]
    end

    test "the window is configured and positive" do
      assert RecordingRetry.max_age_ms() ==
               Application.get_env(:alternera, :recording_retry)[:max_age_ms]

      assert is_integer(RecordingRetry.max_age_ms()) and RecordingRetry.max_age_ms() > 0
    end

    test "a database that is merely DOWN never ages rows out, however long it stays down" do
      # The never-drop contract: an outage longer than the retry window must
      # not delete a single buffered row. `ts` is the row's BUFFERING time and
      # is never refreshed, so age-alone would quarantine everything here.
      old = [{:a, %{}, 0}, {:b, %{}, 0}]
      a_year_later = 365 * 24 * 60 * 60 * 1_000

      for down <- [
            %DBConnection.ConnectionError{message: "tcp connect: econnrefused"},
            %PoolExitError{reason: {:timeout, {DBConnection.Holder, :checkout, []}}},
            %Postgrex.Error{postgres: %{pg_code: "57P01"}}
          ] do
        assert RecordingRetry.overdue_ids(old, down, a_year_later) == []
      end
    end

    test "handle_failed_batch keeps the whole batch — and never salvages — while the DB is down" do
      # Row-by-row salvage against a dead pool costs one checkout timeout per
      # row, serially, in the buffer process. It must not even be attempted.
      ctx =
        ctx(
          insert: fn _, _ -> flunk("must not insert row-by-row while the pool is down") end,
          now_ms: 10 * RecordingRetry.max_age_ms()
        )

      assert RecordingRetry.handle_failed_batch(
               :retriable,
               %DBConnection.ConnectionError{message: "down"},
               [{:ancient, %{id: :ancient}, 0}],
               ctx
             ) == 0

      refute_received {:discard, _}
      assert_received {:telemetry, :bulk_insert_retrying}
    end

    test "an unrecognised error past the window quarantines the overdue row only" do
      unknown = %RuntimeError{message: "boom"}

      insert = fn _table, [%{id: id}] ->
        if id == :lands, do: {:ok, 1}, else: {:error, :retriable, unknown}
      end

      max_age = RecordingRetry.max_age_ms()

      # Buffered at 0 is exactly at the window at `now_ms`; buffered at 1 is
      # one millisecond inside it.
      rows = [
        {:overdue, %{id: :overdue}, 0},
        {:fresh, %{id: :fresh}, 1},
        {:lands, %{id: :lands}, 0}
      ]

      ctx = ctx(insert: insert, now_ms: max_age)

      assert RecordingRetry.handle_failed_batch(:retriable, unknown, rows, ctx) == 1

      assert_received {:telemetry, :bulk_insert_retry_exhausted}
      assert_received {:durable, :lands}
      assert_received {:discard, :overdue}
      assert_received {:telemetry, :retry_exhausted_quarantined}
      refute_received {:discard, :fresh}
    end

    test "an overdue row is kept if the salvage insert fails because the DB went down" do
      # The batch qualified for salvage on an unrecognised error, but by the
      # time the row is retried individually the pool is gone — that failure
      # says nothing about the row, so it must not consume the budget.
      ctx =
        ctx(
          insert: fn _, _ -> {:error, :retriable, %DBConnection.ConnectionError{message: "d"}} end,
          now_ms: RecordingRetry.max_age_ms()
        )

      assert RecordingRetry.handle_failed_batch(
               :retriable,
               %RuntimeError{message: "?"},
               [{:overdue, %{id: :overdue}, 0}],
               ctx
             ) == 0

      refute_received {:discard, _}
    end

    test "a poison batch is salvaged whatever the rows' age" do
      insert = fn _table, [%{id: id}] ->
        if id == :bad,
          do: {:error, :poison, %Postgrex.Error{postgres: %{pg_code: "23502"}}},
          else: {:ok, 1}
      end

      rows = [{:good, %{id: :good}, 0}, {:bad, %{id: :bad}, 0}]

      assert RecordingRetry.handle_failed_batch(
               :poison,
               %Postgrex.Error{postgres: %{pg_code: "23502"}},
               rows,
               ctx(insert: insert, now_ms: 0)
             ) == 1

      assert_received {:telemetry, :bulk_insert_rejected}
      assert_received {:durable, :good}
      assert_received {:discard, :bad}
      assert_received {:telemetry, :poison_row_quarantined}
      refute_received {:discard, :good}
    end

    test "the telemetry callback is optional" do
      ctx =
        %{
          table: "t",
          log_prefix: "[test]",
          durable: fn _ -> :ok end,
          discard: fn _ -> :ok end,
          insert: fn _, _ -> {:ok, 1} end,
          now_ms: 0
        }

      assert RecordingRetry.handle_failed_batch(:poison, %RuntimeError{message: "?"}, [], ctx) ==
               0
    end
  end

  describe "salvage_direct/2" do
    # The same row-by-row policy for a writer with no buffer table behind it
    # (Pipelines.Engine's pipeline executions). What differs is only what a
    # failure means: there is no next tick, so the row is lost either way.

    setup do
      # The test env runs at `level: :none`; the lost-row lines are the whole
      # point here, so raise the level for this module only.
      Logger.put_module_level(RecordingRetry, :warning)
      on_exit(fn -> Logger.delete_module_level(RecordingRetry) end)
    end

    test "good rows land and each lost row is reported once" do
      insert = fn _table, [%{id: id}] ->
        case id do
          :good -> {:ok, 1}
          :bad -> {:error, :poison, %Postgrex.Error{postgres: %{pg_code: "23502"}}}
          :down -> {:error, :retriable, %DBConnection.ConnectionError{message: "queue timeout"}}
        end
      end

      rows = for id <- [:good, :bad, :down], do: {id, %{id: id}, nil}

      log =
        capture_log(fn ->
          assert RecordingRetry.salvage_direct(rows, ctx(insert: insert, now_ms: 0)) == 1
        end)

      assert_received {:durable, :good}
      refute_received {:durable, _}

      # A transient failure is a lost row HERE — the caller holds the only
      # copy — where a buffer would have kept it for the next flush.
      assert log =~ "row :bad was permanently rejected"
      assert log =~ "row :down could not be written after retries"
    end

    test "the row subject is the writer's, so the operator reads its wording" do
      insert = fn _, _ -> {:error, :poison, %Jason.EncodeError{message: "invalid byte"}} end

      ctx =
        ctx(insert: insert, now_ms: 0)
        |> Map.put(:row_subject, fn _id -> "pipeline execution for exchange abc" end)
        |> Map.delete(:discard)

      log =
        capture_log(fn ->
          assert RecordingRetry.salvage_direct([{:bad, %{id: :bad}, nil}], ctx) == 0
        end)

      assert log =~ "pipeline execution for exchange abc was permanently rejected"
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

  # A RecordingRetry ctx that reports every callback back to the test process.
  defp ctx(opts) do
    test = self()

    %{
      table: "t",
      log_prefix: "[test]",
      durable: fn id -> send(test, {:durable, id}) end,
      discard: fn id -> send(test, {:discard, id}) end,
      telemetry: fn event -> send(test, {:telemetry, event}) end,
      insert: Keyword.fetch!(opts, :insert),
      now_ms: Keyword.fetch!(opts, :now_ms)
    }
  end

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

  defp message_metadata(raw_id) do
    id = Ecto.UUID.load!(raw_id)

    TrafficRepo.one(
      from(m in "websocket_messages", where: m.id == type(^id, :binary_id), select: m.metadata)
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

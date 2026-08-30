defmodule ReactiveProxy.Testing.TestExecutionRecorder do
  @moduledoc """
  Handles direct database inserts for test executions.

  Uses a bulk insert for performance, bypassing Ash overhead for system-only
  write operations in the hot path. Inserts go through
  `ReactiveProxy.Proxy.RecordingRetry` so a transient database failure retries
  instead of dropping the execution.
  """

  require Logger

  alias ReactiveProxy.Proxy.RecordingRetry

  @doc """
  Creates a test execution record using direct database insert.

  Attempts the insert ONCE by default. Every caller of this function is on a
  path that must not sleep:

    * the mock and scenario paths run inline on a connection process, between
      a matched test and the response the client is waiting for — the rule
      stated above `TestExecutor.record_mock_execution/7` is that nothing
      there may cost the client the mock, and a retry ladder would cost it
      latency instead;
    * the spy-assertion path is reached from `ExchangeBuffer`'s flush loop
      (`create_test_execution_from_result/1` runs in that GenServer, not in
      its insert Task), where sleeping stalls the draining of every other
      buffered exchange — during exactly the database trouble that provoked
      the retry.

  Durable-with-retry recording of an execution is `TestExecutionBuffer`'s job:
  it parks the row in crash-surviving ETS and retries across flushes without
  blocking anyone. Pass `:backoffs` only from a path proven to be neither
  client-facing nor inside a flusher.

  Returns `{:ok, execution_id}` on success, `{:error, reason}` on failure — and
  a failure here means the execution will never be recorded, so it is always
  logged (docs/WS_RECORDER_DROP_RETHINK.md).
  """
  def create(attrs, opts \\ []) when is_map(attrs) do
    record_id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

    db_record = attrs_to_db_record(attrs, record_id, now)
    backoffs = Keyword.get(opts, :backoffs, [])

    case RecordingRetry.insert_with_retry("test_executions", [db_record], backoffs: backoffs) do
      {:ok, count} when count > 0 ->
        {:ok, record_id}

      # A zero count is `on_conflict: :nothing` reporting that this id is
      # already in the table — the row landed on an earlier attempt whose
      # acknowledgement was lost. Durable, so the id is good to hand back.
      {:ok, 0} when backoffs != [] ->
        {:ok, record_id}

      # With no ladder there was no earlier attempt to have landed, so a zero
      # count can only mean the row is NOT there. Callers fold this id into the
      # mock response the client is waiting for and broadcast it to the
      # Executions tab — never hand them an id for a row that does not exist.
      {:ok, 0} ->
        Logger.error("Failed to insert test execution #{record_id}: no rows inserted")
        {:error, :insert_failed}

      {:error, class, error} ->
        RecordingRetry.log_lost_row(
          "[TestExecutionRecorder]",
          "test execution insert",
          class,
          error
        )

        {:error, error}
    end
  rescue
    # attrs_to_db_record raises on an invalid UUID — a data bug, not retriable.
    # insert_with_retry/3 itself never raises.
    error ->
      Logger.error("Failed to build test execution record: #{inspect(error)}")
      {:error, error}
  end

  @doc """
  Builds a DB-ready record without inserting.
  Returns `{record_id, db_record}` for use in bulk inserts.
  """
  def build_db_record(attrs) when is_map(attrs) do
    record_id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()
    db_record = attrs_to_db_record(attrs, record_id, now)
    {record_id, db_record}
  end

  @doc """
  Creates a test execution record, raising on failure.

  Returns the execution ID on success.
  """
  def create!(attrs) when is_map(attrs) do
    case create(attrs) do
      {:ok, id} -> id
      {:error, reason} -> raise "Failed to create test execution: #{inspect(reason)}"
    end
  end

  @doc """
  Builds an execution struct-like map for broadcasting/downstream use.

  This returns a map with the execution data that can be used for
  PubSub broadcasts without needing to reload from the database.
  """
  def build_execution_map(attrs, record_id) do
    now = DateTime.utc_now()

    attrs
    |> Map.put(:id, record_id)
    |> Map.put(:inserted_at, now)
    |> Map.put_new(:matched_conditions, %{})
    |> Map.put_new(:assertion_results, %{})
    |> Map.put_new(:failure_reason, nil)
    |> Map.put_new(:matching_duration_us, nil)
    |> Map.put_new(:execution_duration_us, nil)
    |> Map.put_new(:response_time_us, nil)
    |> Map.put_new(:request_snapshot, %{})
    |> Map.put_new(:response_snapshot, %{})
    |> Map.put_new(:variables_used, %{})
    |> Map.put_new(:triggered_by, :manual)
    |> Map.put_new(:request_sent_at, nil)
    |> Map.put_new(:response_received_at, nil)
    |> Map.put_new(:http_exchange_id, nil)
    |> Map.put_new(:scenario_execution_id, nil)
    |> Map.put_new(:environment_id, nil)
  end

  # Convert attrs map to a database-ready record for the bulk insert
  defp attrs_to_db_record(attrs, record_id, now) do
    attrs
    |> Map.put(:id, dump_uuid(record_id))
    |> Map.put(:inserted_at, now)
    |> Map.update(:tenant_id, nil, &dump_uuid/1)
    |> Map.update(:test_id, nil, &dump_uuid/1)
    |> Map.update(:http_exchange_id, nil, &dump_uuid/1)
    |> Map.update(:scenario_execution_id, nil, &dump_uuid/1)
    |> Map.update(:environment_id, nil, &dump_uuid/1)
    |> Map.update(:match_type, nil, &atom_to_string/1)
    |> Map.update(:execution_type, nil, &atom_to_string/1)
    |> Map.update(:execution_result, nil, &atom_to_string/1)
    |> Map.update(:triggered_by, nil, &atom_to_string/1)
    |> ensure_defaults()
  end

  defp ensure_defaults(record) do
    record
    |> Map.put_new(:matched_conditions, %{})
    |> Map.put_new(:assertion_results, %{})
    |> Map.put_new(:variables_used, %{})
    |> Map.put_new(:request_snapshot, %{})
    |> Map.put_new(:response_snapshot, %{})
  end

  defp dump_uuid(nil), do: nil

  defp dump_uuid(uuid) when is_binary(uuid) do
    case Ecto.UUID.dump(uuid) do
      {:ok, binary} -> binary
      :error -> raise "Invalid UUID: #{inspect(uuid)}"
    end
  end

  defp atom_to_string(nil), do: nil
  defp atom_to_string(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp atom_to_string(str) when is_binary(str), do: str
end

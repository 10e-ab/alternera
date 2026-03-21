defmodule ReactiveProxy.Testing.TestExecutionRecorder do
  @moduledoc """
  Handles direct database inserts for test executions.

  Uses TrafficRepo.insert_all for performance, bypassing Ash overhead
  for system-only write operations in the hot path.
  """

  require Logger

  alias ReactiveProxy.TrafficRepo

  @doc """
  Creates a test execution record using direct database insert.

  Returns `{:ok, execution_id}` on success, `{:error, reason}` on failure.
  """
  def create(attrs) when is_map(attrs) do
    record_id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    db_record = attrs_to_db_record(attrs, record_id, now)

    case TrafficRepo.insert_all("test_executions", [db_record]) do
      {1, _} ->
        {:ok, record_id}

      {0, _} ->
        Logger.error("Failed to insert test execution: no rows inserted")
        {:error, :insert_failed}

      error ->
        Logger.error("Failed to insert test execution: #{inspect(error)}")
        {:error, error}
    end
  rescue
    error ->
      Logger.error("Failed to insert test execution: #{inspect(error)}")
      {:error, error}
  end

  @doc """
  Builds a DB-ready record without inserting.
  Returns `{record_id, db_record}` for use in bulk inserts.
  """
  def build_db_record(attrs) when is_map(attrs) do
    record_id = Ecto.UUID.generate()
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
    |> Map.put_new(:matching_duration_ms, nil)
    |> Map.put_new(:execution_duration_ms, nil)
    |> Map.put_new(:response_time_ms, nil)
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

  # Convert attrs map to a database-ready record for TrafficRepo.insert_all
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

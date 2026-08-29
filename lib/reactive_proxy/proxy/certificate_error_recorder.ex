defmodule ReactiveProxy.Proxy.CertificateErrorRecorder do
  @moduledoc """
  Handles direct database inserts for certificate errors.

  Uses TrafficRepo.insert_all for performance, bypassing Ash overhead
  for system-only write operations.
  """

  require Logger

  alias ReactiveProxy.Proxy.RecordingRetry

  # Certificate errors are rare and the connection is already failing, so a
  # short synchronous backoff is an acceptable price for not losing the
  # record to transient DB pressure (L1.6, docs/WS_RECORDER_DROP_RETHINK.md).
  @insert_backoffs_ms [50, 150, 400, 1000]

  @doc """
  Creates a certificate error record using direct database insert.

  Retries transient failures with backoff; giving up (or a permanent data
  rejection) is logged loudly. Returns `{:ok, error_id}` on success,
  `{:error, reason}` on failure.
  """
  def create(attrs) when is_map(attrs) do
    record_id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

    db_record = attrs_to_db_record(attrs, record_id, now)

    insert_with_retry(db_record, record_id, @insert_backoffs_ms)
  rescue
    # attrs_to_db_record raises on invalid UUIDs — a data bug, not retriable.
    error ->
      Logger.error("Failed to insert certificate error: #{inspect(error)}")
      {:error, error}
  end

  defp insert_with_retry(db_record, record_id, backoffs) do
    case RecordingRetry.insert_classified("certificate_errors", [db_record]) do
      {:ok, _} ->
        {:ok, record_id}

      {:error, :retriable, error} ->
        case backoffs do
          [delay | rest] ->
            Process.sleep(delay)
            insert_with_retry(db_record, record_id, rest)

          [] ->
            Logger.error(
              "Failed to insert certificate error after retries — record lost: #{inspect(error)}"
            )

            {:error, error}
        end

      {:error, :poison, error} ->
        Logger.error(
          "Certificate error insert permanently rejected by the database — record lost: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  @doc """
  Builds an error struct-like map for broadcasting/downstream use.

  This returns a map with the error data that can be used for
  PubSub broadcasts without needing to reload from the database.
  """
  def build_error_map(attrs, record_id) do
    now = DateTime.utc_now()

    attrs
    |> Map.put(:id, record_id)
    |> Map.put(:inserted_at, now)
    |> Map.put(:updated_at, now)
    |> Map.put_new(:server_certificate_pem, nil)
    |> Map.put_new(:server_certificate_chain, [])
    |> Map.put_new(:http_exchange_id, nil)
    |> Map.put_new(:inbound_connection_id, nil)
    |> Map.put(:instance_id, ReactiveProxy.InstanceIdentity.id())
  end

  # Convert attrs map to a database-ready record for TrafficRepo.insert_all
  defp attrs_to_db_record(attrs, record_id, now) do
    attrs
    |> Map.put(:id, dump_uuid(record_id))
    |> Map.put(:inserted_at, now)
    |> Map.put(:updated_at, now)
    |> Map.update(:tenant_id, nil, &dump_uuid/1)
    |> Map.update(:http_exchange_id, nil, &dump_uuid/1)
    |> Map.update(:inbound_connection_id, nil, &dump_uuid/1)
    |> Map.update(:error_direction, nil, &atom_to_string/1)
    |> Map.update(:error_type, nil, &atom_to_string/1)
    # insert_all bypasses Ash, so the resource's `default` never runs — stamp
    # here instead. Unconditional, not put_new: the writing node is the only
    # authority on its own identity, so a caller-supplied value is always wrong.
    |> Map.put(:instance_id, ReactiveProxy.InstanceIdentity.id())
    |> ensure_defaults()
  end

  defp ensure_defaults(record) do
    record
    |> Map.put_new(:server_certificate_pem, nil)
    |> Map.put_new(:server_certificate_chain, [])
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

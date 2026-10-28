defmodule AlterneraProxy.Proxy.CertificateErrorRecorder do
  @moduledoc """
  Handles direct database inserts for certificate errors.

  Uses TrafficRepo.insert_all for performance, bypassing Ash overhead
  for system-only write operations.
  """

  require Logger

  alias AlterneraProxy.Proxy.RecordingRetry
  alias AlterneraProxy.Proxy.RecordingTasks

  @doc """
  Creates a certificate error record using direct database insert.

  Retries transient failures on `RecordingRetry`'s shared ladder; giving up (or
  a permanent data rejection) is logged loudly. Returns `{:ok, error_id}` on
  success, `{:error, reason}` on failure.

  Certificate errors are rare and the connection is already failing, so the
  synchronous backoff is an acceptable price for not losing the record to
  transient DB pressure (L1.6, docs/WS_RECORDER_DROP_RETHINK.md). Callers that
  cannot afford it — anything on a live connection or codec process — use
  `create_async/1` instead, or pass `backoffs: []` to attempt exactly once.
  """
  def create(attrs, opts \\ []) when is_map(attrs) do
    record_id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

    db_record = attrs_to_db_record(attrs, record_id, now)
    retry_opts = Keyword.take(opts, [:backoffs])

    case RecordingRetry.insert_with_retry("certificate_errors", [db_record], retry_opts) do
      {:ok, _count} ->
        {:ok, record_id}

      {:error, class, error} ->
        RecordingRetry.log_lost_row(
          "[CertificateErrorRecorder]",
          "certificate error insert",
          class,
          error
        )

        {:error, error}
    end
  rescue
    # attrs_to_db_record raises on invalid UUIDs — a data bug, not retriable.
    # insert_with_retry/3 itself never raises.
    error ->
      Logger.error("Failed to insert certificate error: #{inspect(error)}")
      {:error, error}
  end

  @doc """
  `create/2` off the caller's process, for a caller that must not sleep.

  The ladder is worth ~1.6s of `Process.sleep` in the worst case. On a live
  connection process that delays the error response the client is waiting for;
  on a codec that multiplexes streams (`H2HolderCodec`) it stalls frame
  processing for every other stream on the connection, none of which had
  anything to do with the failed handshake. The retries themselves are still
  worth having — the row is the operator's only record of the failure — so
  they move to an unlinked `Task` rather than being given up.

  Fire-and-forget by design: failures are already logged loudly by `create/2`.
  Returns `RecordingTasks.start/1`'s `{:ok, pid}`, which tests monitor instead of
  sleeping a guess at how long the write needs.
  """
  @spec create_async(map(), keyword()) :: {:ok, pid()} | {:error, term()}
  def create_async(attrs, opts \\ []) when is_map(attrs) do
    RecordingTasks.start(fn -> create(attrs, opts) end)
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
    |> Map.put(:instance_id, AlterneraProxy.InstanceIdentity.id())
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
    |> Map.put(:instance_id, AlterneraProxy.InstanceIdentity.id())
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

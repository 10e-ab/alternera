defmodule ReactiveProxy.Proxy.CertificateErrorRecorder do
  @moduledoc """
  Handles direct database inserts for certificate errors.

  Uses TrafficRepo.insert_all for performance, bypassing Ash overhead
  for system-only write operations.
  """

  require Logger

  alias ReactiveProxy.TrafficRepo

  @doc """
  Creates a certificate error record using direct database insert.

  Returns `{:ok, error_id}` on success, `{:error, reason}` on failure.
  """
  def create(attrs) when is_map(attrs) do
    record_id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    db_record = attrs_to_db_record(attrs, record_id, now)

    case TrafficRepo.insert_all("certificate_errors", [db_record]) do
      {1, _} ->
        {:ok, record_id}

      {0, _} ->
        Logger.error("Failed to insert certificate error: no rows inserted")
        {:error, :insert_failed}

      error ->
        Logger.error("Failed to insert certificate error: #{inspect(error)}")
        {:error, error}
    end
  rescue
    error ->
      Logger.error("Failed to insert certificate error: #{inspect(error)}")
      {:error, error}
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

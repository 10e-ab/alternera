defmodule Alternera.Proxy.ConnectionKeyExchange do
  @moduledoc """
  The key exchange of a recorded exchange's two connections, in the words a
  `key_exchange` pipeline condition compares (`Matching.Conditions`), for a
  preview that runs pipelines on a recorded exchange rather than a live one
  (`Pipelines.Preview`). A live request carries them from its sockets
  (`SSL.KeyExchange.condition_value/1`); a recorded one has them only on its
  inbound and outbound connection rows.
  """

  require Logger

  alias Alternera.Repo
  alias Alternera.SSL.KeyExchange

  @doc """
  `%{key_exchange: client, upstream_key_exchange: upstream}`, each
  `"post_quantum"`, `"classical"`, `"tls12"`, `"none"` (a row recorded as
  plain HTTP) or nil (no row, a TLS row that recorded no version, a TLS
  1.3 row that recorded no group, or the read failed).
  """
  @spec of_exchange(map()) :: %{
          key_exchange: String.t() | nil,
          upstream_key_exchange: String.t() | nil
        }
  def of_exchange(exchange) when is_map(exchange) do
    tenant_id = Map.get(exchange, :tenant_id)

    %{
      key_exchange:
        read("inbound_connections", tenant_id, Map.get(exchange, :inbound_connection_id)),
      upstream_key_exchange:
        read("outbound_connections", tenant_id, Map.get(exchange, :outbound_connection_id))
    }
  end

  defp read(_table, tenant_id, id) when not is_binary(tenant_id) or not is_binary(id), do: nil

  defp read(table, tenant_id, id) do
    with {:ok, tenant} <- Ecto.UUID.dump(tenant_id),
         {:ok, row_id} <- Ecto.UUID.dump(id) do
      case Repo.query(
             "SELECT connection_type, tls_version, key_exchange FROM #{table} " <>
               "WHERE tenant_id = $1 AND id = $2 LIMIT 1",
             [tenant, row_id]
           ) do
        {:ok, %{rows: [[connection_type, tls_version, group]]}} ->
          row_value(connection_type, tls_version, group)

        {:ok, %{rows: []}} ->
          nil

        {:error, error} ->
          Logger.error("Failed to read the key exchange of #{table} row #{id}: #{inspect(error)}")
          nil
      end
    else
      :error -> nil
    end
  end

  # A row with no TLS version is Not TLS only when it was recorded as plain
  # HTTP; an HTTPS, HTTP/2, WebSocket or passthrough row without one may
  # have had TLS the recorder did not see, so it is unknown.
  defp row_value(connection_type, tls_version, _group)
       when tls_version in [nil, ""] and connection_type != "http",
       do: nil

  defp row_value(_connection_type, tls_version, group),
    do: KeyExchange.recorded_condition_value(tls_version, group)
end

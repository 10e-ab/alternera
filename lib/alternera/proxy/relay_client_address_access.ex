defmodule Alternera.Proxy.RelayClientAddressAccess do
  @moduledoc """
  Answers whether a client may assert the end client's address on a relay
  channel (ALPN `rpsr/1`).

  A relay forwards other clients' traffic and says where each came from; that
  address is what gets recorded. Any authenticated client could assert
  one, so it is a permission: the client the channel authenticated as must
  have the `relay_client_address` flag set. `allowed?/2` is that check: one
  primary-key read of the client, selecting only the id, with the flag,
  `active` and the tenant in the filter, so a deactivated, deleted,
  foreign-tenant or never-granted user all read as "not found".

  There is no cache. The answer is read from the database on each call so a
  flag cleared or a user deactivated takes effect on the next channel, and the
  flag stays out of the authentication cache. The read fails closed: any
  error is logged and answers `false`, in which case the address the proxy
  observes is recorded.
  """

  require Logger
  require Ash.Query

  alias Alternera.Accounts.Client

  @doc """
  True only when `client_id` names an active client of `tenant_id`
  that has the `relay_client_address` flag set.
  """
  @spec allowed?(binary() | nil, binary() | nil) :: boolean()
  def allowed?(client_id, tenant_id)
      when is_binary(client_id) and is_binary(tenant_id) do
    Client
    |> Ash.Query.filter(
      id == ^client_id and tenant_id == ^tenant_id and active == true and
        relay_client_address == true
    )
    |> Ash.Query.select([:id])
    |> Ash.Query.limit(1)
    |> Ash.read(actor: Alternera.SystemActor.new())
    |> case do
      {:ok, [_ | _]} ->
        true

      {:ok, []} ->
        false

      {:error, error} ->
        Logger.error(
          "Could not read relay-client-address access of client #{client_id} " <>
            "(tenant #{tenant_id}), refusing: #{inspect(error)}"
        )

        false
    end
  rescue
    error ->
      Logger.error(
        "Could not read relay-client-address access of client #{inspect(client_id)} " <>
          "(tenant #{inspect(tenant_id)}), refusing: #{Exception.message(error)}"
      )

      false
  end

  def allowed?(_client_id, _tenant_id), do: false
end

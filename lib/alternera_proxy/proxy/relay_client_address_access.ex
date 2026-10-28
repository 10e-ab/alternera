defmodule AlterneraProxy.Proxy.RelayClientAddressAccess do
  @moduledoc """
  Answers whether a proxy user may assert the end client's address on a relay
  channel (ALPN `rpsr/1`).

  A relay forwards other clients' traffic and says where each came from; that
  address is what gets recorded. Any authenticated proxy user could assert
  one, so it is a permission: the proxy user the channel authenticated as must
  have the `relay_client_address` flag set. `allowed?/2` is that check: one
  primary-key read of the proxy user, selecting only the id, with the flag,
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

  alias AlterneraProxy.Accounts.ProxyUser

  @doc """
  True only when `proxy_user_id` names an active proxy user of `tenant_id`
  that has the `relay_client_address` flag set.
  """
  @spec allowed?(binary() | nil, binary() | nil) :: boolean()
  def allowed?(proxy_user_id, tenant_id)
      when is_binary(proxy_user_id) and is_binary(tenant_id) do
    ProxyUser
    |> Ash.Query.filter(
      id == ^proxy_user_id and tenant_id == ^tenant_id and active == true and
        relay_client_address == true
    )
    |> Ash.Query.select([:id])
    |> Ash.Query.limit(1)
    |> Ash.read(actor: AlterneraProxy.SystemActor.new())
    |> case do
      {:ok, [_ | _]} ->
        true

      {:ok, []} ->
        false

      {:error, error} ->
        Logger.error(
          "Could not read relay-client-address access of proxy user #{proxy_user_id} " <>
            "(tenant #{tenant_id}), refusing: #{inspect(error)}"
        )

        false
    end
  rescue
    error ->
      Logger.error(
        "Could not read relay-client-address access of proxy user #{inspect(proxy_user_id)} " <>
          "(tenant #{inspect(tenant_id)}), refusing: #{Exception.message(error)}"
      )

      false
  end

  def allowed?(_proxy_user_id, _tenant_id), do: false
end

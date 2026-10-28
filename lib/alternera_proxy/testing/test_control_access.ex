defmodule AlterneraProxy.Testing.TestControlAccess do
  @moduledoc """
  Answers whether a proxy user may drive the tenant's tests through the
  `ALTERNERA-PROXY-TEST-CREATE`, `-UPDATE` and `-DELETE` request headers.

  Those headers create, overwrite and delete tests, so a request is only
  allowed to use them when the proxy user it authenticated as has the
  `test_control_headers` flag set. `allowed?/2` is that check: one
  primary-key read of the proxy user, selecting only the id, with the
  flag, `active` and the tenant in the filter, so a deactivated, deleted,
  foreign-tenant or never-opted-in user all read as "not found".

  There is no cache. The answer is read from the database on each call so a
  flag cleared or a user deactivated takes effect on the next request, and
  the flag stays out of the authentication cache. The read fails closed:
  any error is logged and answers `false`.

  The tenant's own switches (`auto_mock_create_enabled` and its siblings)
  are a separate gate and are not consulted here.
  """

  require Logger
  require Ash.Query

  alias AlterneraProxy.Accounts.ProxyUser

  @doc """
  True only when `proxy_user_id` names an active proxy user of `tenant_id`
  that has the `test_control_headers` flag set.
  """
  @spec allowed?(binary() | nil, binary() | nil) :: boolean()
  def allowed?(proxy_user_id, tenant_id)
      when is_binary(proxy_user_id) and is_binary(tenant_id) do
    ProxyUser
    |> Ash.Query.filter(
      id == ^proxy_user_id and tenant_id == ^tenant_id and active == true and
        test_control_headers == true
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
          "Could not read test-control access of proxy user #{proxy_user_id} " <>
            "(tenant #{tenant_id}), refusing: #{inspect(error)}"
        )

        false
    end
  rescue
    error ->
      Logger.error(
        "Could not read test-control access of proxy user #{inspect(proxy_user_id)} " <>
          "(tenant #{inspect(tenant_id)}), refusing: #{Exception.message(error)}"
      )

      false
  end

  def allowed?(_proxy_user_id, _tenant_id), do: false
end

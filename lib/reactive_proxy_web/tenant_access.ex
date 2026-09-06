defmodule ReactiveProxyWeb.TenantAccess do
  @moduledoc """
  One answer to "may this actor act in that tenant" for the HTTP surfaces.

  Three rules, in this order:

    * a **tenant-bound API key** is confined to its own tenant, whatever its
      user could otherwise reach — including a super admin's bypass. The key
      names the tenant; the user's other memberships are irrelevant.
    * a **super admin** reaches every tenant, but only where
      `:super_admin_bypass` is licensed. Without the licence they fall back to
      the membership rule like anyone else.
    * everyone else needs an **enabled membership** in that tenant. A disabled
      membership revokes access without deleting the row, so it grants
      nothing (see `Accounts.UserTenantMembership`'s `enabled_*` read
      actions).

  This lived twice — once in `AshJsonApiRouter.validate_tenant_access/2`, once
  hand-copied into `WebhookController` — which is a poor shape for a tenant
  isolation boundary: a change to the pinning rule or the licence gate that
  reaches one copy and not the other leaves one surface quietly more
  permissive than the other. Both now call this.

  A `nil` actor is NOT handled here, deliberately: the two callers mean
  different things by it (the JSON:API router lets the auth middleware answer;
  the webhook treats it as a refusal), and folding those together would hide
  the difference.
  """

  require Logger

  alias ReactiveProxy.Accounts.UserTenantMembership

  @doc """
  `:ok` when `actor` may act in `tenant_id`, `{:error, :forbidden}` otherwise.

  Callers decide what a refusal looks like on the wire — the webhook answers
  the same `404` an unknown token gets, so a token cannot be probed across
  tenants.
  """
  @spec allows?(map(), String.t()) :: :ok | {:error, :forbidden}
  def allows?(actor, tenant_id) when is_binary(tenant_id) do
    case Map.get(actor.__metadata__ || %{}, :api_key) do
      %{tenant_id: key_tenant_id} when is_binary(key_tenant_id) and key_tenant_id == tenant_id ->
        :ok

      %{tenant_id: key_tenant_id} when is_binary(key_tenant_id) ->
        Logger.warning(
          "[TenantAccess] API key for tenant #{key_tenant_id} attempted to access tenant #{tenant_id}"
        )

        {:error, :forbidden}

      _ ->
        user_allows?(actor, tenant_id)
    end
  end

  defp user_allows?(%{is_super_admin: true} = actor, tenant_id) do
    if ReactiveProxy.Licensing.feature_enabled?(:super_admin_bypass) do
      :ok
    else
      membership_allows?(actor, tenant_id)
    end
  end

  defp user_allows?(actor, tenant_id), do: membership_allows?(actor, tenant_id)

  defp membership_allows?(actor, tenant_id) do
    query =
      UserTenantMembership
      |> Ash.Query.for_read(:enabled_for_user_and_tenant, %{
        user_id: actor.id,
        tenant_id: tenant_id
      })
      |> Ash.Query.limit(1)

    case Ash.read(query, actor: actor) do
      {:ok, [_membership | _]} ->
        :ok

      {:ok, []} ->
        Logger.warning(
          "[TenantAccess] User #{actor.id} attempted to access tenant #{tenant_id} " <>
            "without an enabled membership"
        )

        {:error, :forbidden}

      {:error, error} ->
        Logger.error("[TenantAccess] Error checking tenant membership: #{inspect(error)}")

        {:error, :forbidden}
    end
  end
end

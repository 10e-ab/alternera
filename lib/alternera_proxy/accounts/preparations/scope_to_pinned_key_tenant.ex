defmodule AlterneraProxy.Accounts.Preparations.ScopeToPinnedKeyTenant do
  @moduledoc """
  Narrows a read to the tenant an API key is pinned to.

  `AlterneraProxyWeb.TenantAccess` holds a pinned key to its tenant on every
  `/tenants/:tenant_id/...` route. The JSON:API reads that carry no tenant in
  the path never reach that check, so their policies decided alone, and those
  answer for the key's USER: a key pinned to tenant A listed every tenant the
  user belongs to, and every user who shares one of them. This applies the pin
  to those reads.

  Options:

    * `scope: :tenant` — the record is a tenant; keep the pinned one.
    * `scope: :member` — the record is a user; keep members of the pinned
      tenant.

  An actor without a pinned key (a session, an unpinned key, the system) is
  left to the action's policies unchanged.
  """

  use Ash.Resource.Preparation

  require Ash.Query

  alias AlterneraProxy.Accounts.ApiKey

  @impl true
  def init(opts) do
    if opts[:scope] in [:tenant, :member] do
      {:ok, opts}
    else
      {:error, "scope must be :tenant or :member, got: #{inspect(opts[:scope])}"}
    end
  end

  @impl true
  def prepare(query, opts, context) do
    case ApiKey.from_actor(context.actor) do
      %{tenant_id: tenant_id} when is_binary(tenant_id) -> scope(query, opts[:scope], tenant_id)
      _ -> query
    end
  end

  defp scope(query, :tenant, tenant_id), do: Ash.Query.filter(query, id == ^tenant_id)

  defp scope(query, :member, tenant_id),
    do: Ash.Query.filter(query, exists(tenant_memberships, tenant_id == ^tenant_id))
end

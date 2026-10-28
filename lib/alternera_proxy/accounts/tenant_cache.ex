defmodule AlterneraProxy.Accounts.TenantCache do
  @moduledoc """
  TTL-cached tenant lookups for the per-tab tenant context.

  `AlterneraProxyWeb.LiveUserAuth` resolves a `?tenant_id=` URL param on every
  LiveView mount, so the same tenant row is read many times per page load and
  across sessions. This memoizes it in `AlterneraProxy.RecordCache` under
  `{:membership_tenant, id}`.

  The cache owns the key so it can also be dropped on write:
  `AlterneraProxy.Accounts.Changes.InvalidateTenantCache` calls `invalidate/1`
  after any tenant update or destroy. Without that hook a tenant that was just
  disabled would keep resolving from a warm entry for the rest of its TTL, and
  the disabled-tenant gate in `LiveUserAuth.resolve_tenant_from_params/2` reads
  the flag off this struct.

  Invalidation is node-local, like the `SettingsCache` refresh on the same
  resource: only the node that handled the write drops its entry, and other
  nodes reconcile when the TTL expires.
  """

  require Logger

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.RecordCache
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.SystemActor

  @doc """
  Fetch a tenant by id, from cache when warm. Returns Ash's `{:ok, tenant}` or
  the `{:error, _}` it produced — errors are logged and never cached.
  """
  @spec fetch(binary()) :: {:ok, Tenant.t()} | {:error, term()}
  def fetch(tenant_id) do
    case RecordCache.get(key(tenant_id)) do
      {:ok, result} -> result
      :miss -> fetch_and_cache(tenant_id)
    end
  end

  @doc """
  Drop the cached row for `tenant_id`, so the next `fetch/1` reads the database.
  """
  @spec invalidate(binary()) :: :ok
  def invalidate(tenant_id) do
    RecordCache.delete(key(tenant_id))
  end

  defp fetch_and_cache(tenant_id) do
    case Ash.get(Tenant, tenant_id, actor: SystemActor.new()) do
      {:ok, _tenant} = result ->
        RecordCache.put(key(tenant_id), result, Defaults.tenant_membership_cache_ttl_ms())
        result

      error ->
        Logger.warning("[TenantCache] Failed to load tenant #{tenant_id}: #{inspect(error)}")
        error
    end
  end

  defp key(tenant_id), do: {:membership_tenant, tenant_id}
end

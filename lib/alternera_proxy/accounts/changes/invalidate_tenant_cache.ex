defmodule AlterneraProxy.Accounts.Changes.InvalidateTenantCache do
  @moduledoc """
  Ash change that drops the `AlterneraProxy.Accounts.TenantCache` entry after a
  tenant is updated or destroyed.

  The per-tab tenant context (`?tenant_id=`) resolves through that cache, and
  its default TTL is five minutes. Without this hook a tenant disabled by an
  admin would keep resolving as enabled for any member holding the URL until
  the entry aged out — the gate in
  `AlterneraProxyWeb.LiveUserAuth.resolve_tenant_from_params/2` reads the
  `disabled` flag off the cached struct.

  Runs in `after_transaction` for the same reason `RefreshSettingsCache` does:
  the drop must not happen until the write has committed, or a concurrent read
  could re-warm the cache with the pre-update row.
  """

  use Ash.Resource.Change

  alias AlterneraProxy.Accounts.TenantCache

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, tenant} = result ->
        TenantCache.invalidate(tenant.id)
        result

      _changeset, result ->
        result
    end)
  end
end

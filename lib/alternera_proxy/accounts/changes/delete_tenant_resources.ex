defmodule AlterneraProxy.Accounts.Changes.DeleteTenantResources do
  @moduledoc """
  Deletes a destroyed tenant's resource-package records (spec 069, FR-009).

  Resource tables have no foreign key to `tenants`: the resource repo may be
  on another database, so the cleanup cannot ride the destroy transaction and
  runs in `Ash.Changeset.after_transaction/2`, after the tenant's delete has
  committed and only when it succeeded.

  A failed cleanup does not fail the tenant delete: the tenant is already
  gone. `AlterneraProxy.Resources.TenantCleanup.delete_tenant/1` has logged
  the failure, and `AlterneraProxy.Resources.TenantSweeper` removes the
  orphaned rows later.
  """

  use Ash.Resource.Change

  alias AlterneraProxy.Resources.TenantCleanup

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, &cleanup/2)
  end

  defp cleanup(_changeset, {:ok, tenant} = result) do
    _ = TenantCleanup.delete_tenant(tenant.id)
    result
  end

  defp cleanup(_changeset, {:error, _error} = result), do: result
end

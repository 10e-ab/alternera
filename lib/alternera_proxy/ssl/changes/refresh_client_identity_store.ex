defmodule AlterneraProxy.SSL.Changes.RefreshClientIdentityStore do
  @moduledoc """
  Refreshes `AlterneraProxy.SSL.ClientIdentityStore` after any committed
  write to `UpstreamClientCertificate` (feature 028, FR-009).

  `after_transaction` (not `after_action`) so the reload reads committed
  data — and the reload runs IN THIS PROCESS via `refresh_tenant/1`, so
  the writing node is coherent before the Ash action even returns (and
  the read stays on the caller's sandbox connection in tests — see the
  store's moduledoc for why this deliberately differs from SiteCache).

  Runs on destroys too: a deleted identity must stop being presented as
  promptly as a deactivated one.
  """

  use Ash.Resource.Change

  alias AlterneraProxy.SSL.ClientIdentityStore

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, record} = result ->
        ClientIdentityStore.refresh_tenant(record.tenant_id)
        result

      _changeset, result ->
        result
    end)
  end
end

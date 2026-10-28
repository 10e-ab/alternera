defmodule AlterneraProxy.SSL.Changes.RefreshProxyClientCertStore do
  @moduledoc """
  Refreshes `AlterneraProxy.SSL.ProxyClientCertStore` after any committed
  write to `AlterneraProxy.SSL.ProxyClientCertificate` (feature 029,
  data-model.md §1/§4), and after any committed write to
  `AlterneraProxy.Accounts.ProxyUser` that could change what a stored
  entry denormalizes (`active`, `auth_methods`, `auth_match`).

  `after_transaction` (not `after_action`) so the reload reads committed
  data — and the reload runs IN THIS PROCESS via `refresh/0`, so the
  writing node is coherent before the Ash action even returns (and the
  read stays on the caller's sandbox connection in tests — see the
  store's moduledoc for why this deliberately differs from `SiteCache`).

  `refresh/0` reloads the whole table (there is no per-tenant variant,
  unlike `ClientIdentityStore.refresh_tenant/1`), so this change is
  resource-agnostic and is attached on both resources' write actions,
  including destroys — a deleted certificate or proxy user must stop
  matching as promptly as a deactivated one.
  """

  use Ash.Resource.Change

  alias AlterneraProxy.SSL.ProxyClientCertStore

  # This change contributes no attribute changes — only an after_transaction
  # hook — so it is safe on atomic actions. Without this, Ash cannot prove
  # that and every action carrying it would need `require_atomic? false`
  # (mirrors AlterneraProxy.Accounts.Changes.InvalidateProxyUserAuthCache).
  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, _record} = result ->
        ProxyClientCertStore.refresh()
        result

      _changeset, result ->
        result
    end)
  end
end

defmodule AlterneraProxy.Accounts.Changes.ForgetTrustedIssuer do
  @moduledoc """
  Drops what the reverse door caches for a trusted issuer once a write to it
  has committed (`Accounts.Hooks.trusted_issuer_changed/1`): its settings,
  its mapped subjects and its key set, so a change or a removal applies on
  the next request on this node. `after_transaction`, as
  `InvalidateProxyUserAuthCache`, so a concurrent request cannot cache the
  row from before the commit.
  """

  use Ash.Resource.Change

  alias AlterneraProxy.Accounts.Hooks

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, issuer} = result ->
        Hooks.trusted_issuer_changed(issuer.id)
        result

      _changeset, result ->
        result
    end)
  end
end

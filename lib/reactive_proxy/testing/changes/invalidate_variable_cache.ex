defmodule ReactiveProxy.Testing.Changes.InvalidateVariableCache do
  @moduledoc """
  Drops the tenant's entries from `ReactiveProxy.Testing.VariableSubstitutor`'s
  cache once a variable or environment write has committed.

  The hooks this replaces ran in `after_action`, inside the transaction. A
  request resolving `{{VAR}}` between the invalidation and the commit read the
  rows as they still were and cached them again, and nothing invalidated them
  a second time: a deleted environment's variables, or a variable's old
  value, kept resolving until some later variable write. In
  `after_transaction` every read that follows sees the committed state.
  """

  use Ash.Resource.Change

  alias ReactiveProxy.Testing.VariableSubstitutor

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, record} = result ->
        VariableSubstitutor.invalidate_cache(record.tenant_id)
        result

      _changeset, {:error, _error} = result ->
        result
    end)
  end
end

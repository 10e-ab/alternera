defmodule AlterneraProxy.Testing.Changes.InvalidateVariableCache do
  @moduledoc """
  Drops the tenant's entries from `AlterneraProxy.Testing.VariableSubstitutor`'s
  cache once a variable or environment write has committed.

  The hooks this replaces ran in `after_action`, inside the transaction. A
  request resolving `{{VAR}}` between the invalidation and the commit read the
  rows as they still were and cached them again, and nothing invalidated them
  a second time: a deleted environment's variables, or a variable's old
  value, kept resolving until some later variable write. In
  `after_transaction` every read that follows sees the committed state.

  The cache is per node, so the change is also broadcast on
  `"pipelines:changes"` as `{:variables_changed, tenant_id}`; every node's
  `Pipelines.Engine` drops the tenant's entries on it. Without that a
  rotated secret kept its old value on the other instances until one of
  their own variable writes.
  """

  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Testing.VariableSubstitutor

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, record} = result ->
        VariableSubstitutor.invalidate_cache(record.tenant_id)
        broadcast(record.tenant_id)
        result

      _changeset, {:error, _error} = result ->
        result
    end)
  end

  defp broadcast(tenant_id) do
    Phoenix.PubSub.broadcast(
      AlterneraProxy.PubSub,
      "pipelines:changes",
      {:variables_changed, tenant_id}
    )
  rescue
    # A broadcast that fails leaves the other nodes' entries stale until
    # their own writes; the write itself stands.
    error ->
      Logger.error(
        "Could not broadcast a variable change for tenant #{tenant_id}: #{Exception.message(error)}"
      )
  end
end

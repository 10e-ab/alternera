defmodule ReactiveProxy.Accounts.Validations.TenantDeletable do
  @moduledoc """
  Refuses to destroy a tenant while `ReactiveProxy.Accounts.TenantDeletion.blockers/2`
  reports anything left: the tenant must be disabled, have no other
  members, and the operator must have removed its content and credentials
  first. The error lists every remaining kind with a count.

  Declared `before_action?: true` on the `:destroy` action, so it runs once,
  inside the transaction, immediately before `CascadeTenantDeletion` purges
  anything — the placement that matters, since memberships and routing rules
  have no DB-level backstop.
  """
  use Ash.Resource.Validation

  alias ReactiveProxy.Accounts.Errors.TenantHasDependents
  alias ReactiveProxy.Accounts.TenantDeletion

  @impl true
  def validate(changeset, _opts, context) do
    case TenantDeletion.blockers(changeset.data, actor: context.actor) do
      [] -> :ok
      blockers -> {:error, TenantHasDependents.exception(blockers: blockers)}
    end
  end
end

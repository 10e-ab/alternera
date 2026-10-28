defmodule AlterneraProxy.SSL.Changes.DeactivateOtherEndpointCertificates do
  @moduledoc """
  Enforces "at most one active `AlterneraProxy.SSL.EndpointCertificate`
  installation-wide" from inside the `:activate` action itself.

  `TenantCertificate` enforces the same kind of exclusivity from inside its
  own `:activate` action too (see
  `AlterneraProxy.SSL.Changes.ActivateTenantCertificateExclusively`), scoped to
  a `tenant_id` column an identity can key off (`unique_active_per_tenant`).
  `EndpointCertificate` has no such scoping column — it is exclusive
  installation-wide — so this change bulk-deactivates every other active row
  as a `before_action` hook, in the same transaction as the activation.

  With no scoping column there is also no unique index behind that, which
  makes the installation-wide activation lock
  (`AlterneraProxy.SSL.CertificateActivationLock`) taken here load-bearing
  rather than a nicety: two concurrent activations would otherwise each read a
  snapshot in which the other's row is not yet active, find nothing to
  deactivate, and leave the table with two active rows for the secure-ingress
  listener to choose between. Under the lock the second activation sees the
  first one's row and deactivates it.
  """
  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias AlterneraProxy.SSL.CertificateActivationLock
  alias AlterneraProxy.SSL.EndpointCertificate

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &deactivate_others/1)
  end

  defp deactivate_others(changeset) do
    id = changeset.data.id
    actor = AlterneraProxy.SystemActor.new()

    # Held for the rest of this update transaction, so a concurrent activation
    # waits here and then sees this row as its sibling.
    CertificateActivationLock.acquire_endpoint_xact!()

    EndpointCertificate
    |> Ash.Query.filter(active == true and id != ^id)
    |> Ash.bulk_update(:deactivate, %{}, actor: actor, authorize?: false)
    |> case do
      %Ash.BulkResult{status: :error} = result ->
        Logger.error(
          "[DeactivateOtherEndpointCertificates] failed to deactivate sibling endpoint " <>
            "certificates while activating #{id}: #{inspect(result.errors)}"
        )

      _ ->
        :ok
    end

    changeset
  end
end

defmodule ReactiveProxy.SSL.Changes.DeactivateOtherEndpointCertificates do
  @moduledoc """
  Enforces "at most one active `ReactiveProxy.SSL.EndpointCertificate`
  installation-wide" from inside the `:activate` action itself.

  `TenantCertificate` enforces the same kind of exclusivity from inside its
  own `:activate` action too (see
  `ReactiveProxy.SSL.Changes.ActivateTenantCertificateExclusively`), scoped to
  a `tenant_id` column an identity can key off (`unique_active_per_tenant`).
  `EndpointCertificate` has no such scoping column — it is exclusive
  installation-wide — so this change bulk-deactivates every other active row
  as a `before_action` hook, in the same transaction as the activation.
  """
  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias ReactiveProxy.SSL.EndpointCertificate

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &deactivate_others/1)
  end

  defp deactivate_others(changeset) do
    id = changeset.data.id
    actor = ReactiveProxy.SystemActor.new()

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

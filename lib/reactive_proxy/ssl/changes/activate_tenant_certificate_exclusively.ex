defmodule ReactiveProxy.SSL.Changes.ActivateTenantCertificateExclusively do
  @moduledoc """
  Makes `TenantCertificate.activate/2` the single place that turns a row into
  "this tenant's active CA" — on disk and in the settings cache, not just in
  the database.

  Before this change, every caller (the LiveView tab, the MCP tool, the
  provisioner) had to independently: deactivate the tenant's other active
  certificate first (the DB has a partial unique index,
  `unique_active_per_tenant, where: active == true`, which raises otherwise),
  materialize the CA files to disk, refresh the settings cache, and reconcile
  the "no active CA" notification. Only the LiveView tab did all of that; the
  MCP tool and the JSON:API route just flipped the `active` flag and, most of
  the time, immediately raised on the unique constraint.

  ## Before-action: exclusivity

  Takes this tenant's activation advisory lock (see
  `ReactiveProxy.SSL.CertificateActivationLock`), then bulk-deactivates every
  OTHER currently-active certificate row for this tenant in the same
  transaction as the activation, so the partial unique index never fires. The
  lock is what makes the read-then-write pair atomic: without it two
  concurrent activations for one tenant each see no sibling to deactivate and
  the second one is refused by the index. Runs as the system actor — this is
  bookkeeping, not a user-initiated deactivation.

  ## After-action: materialize + notify (best-effort)

  Writes the CA cert/key to disk and refreshes the settings cache via
  `CertificateManager.activate_tenant_certificate/2` (skipped when the row has
  no `ca_cert_pem` yet — some tests create bare rows, and `File.write!/2`
  would raise on `nil`), then reconciles the "no active CA" notification via
  `CaNotifications.reconcile/1`. Both are best-effort: the DB row is the
  source of truth, and `CertificateManager` already re-materializes on demand
  when a leaf is requested (see `TenantCaProvisioner.materialize_to_disk/2`,
  which this mirrors) — so a disk or cache hiccup is logged, never raised,
  and never fails the activation itself.
  """
  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias ReactiveProxy.SSL.CaNotifications
  alias ReactiveProxy.SSL.CertificateActivationLock
  alias ReactiveProxy.SSL.CertificateManager
  alias ReactiveProxy.SSL.TenantCertificate

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.before_action(&deactivate_others/1)
    |> Ash.Changeset.after_action(fn changeset, cert ->
      materialize_and_notify(changeset, cert)
      {:ok, cert}
    end)
  end

  defp deactivate_others(changeset) do
    id = changeset.data.id
    tenant_id = changeset.tenant || Ash.Changeset.get_attribute(changeset, :tenant_id)
    actor = ReactiveProxy.SystemActor.new()

    # Held for the rest of this update transaction, so a concurrent activation
    # for the same tenant waits here and then sees this row as its sibling.
    CertificateActivationLock.acquire_tenant_xact!(tenant_id)

    TenantCertificate
    |> Ash.Query.set_tenant(tenant_id)
    |> Ash.Query.filter(active == true and id != ^id)
    |> Ash.bulk_update(:deactivate, %{}, actor: actor, authorize?: false, tenant: tenant_id)
    |> case do
      %Ash.BulkResult{status: :error} = result ->
        Logger.error(
          "[ActivateTenantCertificateExclusively] failed to deactivate sibling " <>
            "certificates for tenant #{tenant_id} while activating #{id}: " <>
            "#{inspect(result.errors)}"
        )

      _ ->
        :ok
    end

    changeset
  end

  defp materialize_and_notify(changeset, cert) do
    tenant_id = changeset.tenant || cert.tenant_id

    materialize_to_disk(tenant_id, cert)
    reconcile_notifications(tenant_id)
  end

  defp materialize_to_disk(tenant_id, %{ca_cert_pem: nil}) do
    Logger.warning(
      "[ActivateTenantCertificateExclusively] skipping disk materialization for tenant " <>
        "#{tenant_id}: certificate has no ca_cert_pem"
    )

    :ok
  end

  defp materialize_to_disk(tenant_id, cert) do
    case CertificateManager.activate_tenant_certificate(tenant_id, cert.id) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[ActivateTenantCertificateExclusively] CA row active but disk materialization " <>
            "failed for tenant #{tenant_id} cert #{cert.id} (will materialize on demand): " <>
            "#{inspect(reason)}"
        )

        :ok
    end
  rescue
    e ->
      Logger.error(
        "[ActivateTenantCertificateExclusively] disk materialization raised for tenant " <>
          "#{tenant_id} cert #{cert.id}: #{inspect(e)}"
      )

      :ok
  catch
    :exit, reason ->
      Logger.error(
        "[ActivateTenantCertificateExclusively] disk materialization exited for tenant " <>
          "#{tenant_id} cert #{cert.id}: #{inspect(reason)}"
      )

      :ok
  end

  defp reconcile_notifications(tenant_id) do
    CaNotifications.reconcile(tenant_id)
    :ok
  rescue
    e ->
      Logger.error(
        "[ActivateTenantCertificateExclusively] CaNotifications.reconcile raised for tenant " <>
          "#{tenant_id}: #{inspect(e)}"
      )

      :ok
  catch
    :exit, reason ->
      Logger.error(
        "[ActivateTenantCertificateExclusively] CaNotifications.reconcile exited for tenant " <>
          "#{tenant_id}: #{inspect(reason)}"
      )

      :ok
  end
end

defmodule AlterneraProxy.SSL.Changes.ActivateTenantCertificateExclusively do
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
  `AlterneraProxy.SSL.CertificateActivationLock`), then bulk-deactivates every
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

  ## After-transaction: publish the new active CA (best-effort)

  The after-action's `Settings.refresh/0` runs inside the transaction and the
  settings cache reloads on its own database connection, so it can still read
  the *previous* active certificate. After the commit this change therefore
  reloads the settings cache synchronously and then drops the tenant's cached
  leaf-certificate paths on every node
  (`CertificateManager.invalidate_tenant_everywhere/1`) — without that, hosts
  already intercepted keep being served leaves signed by the CA this
  activation replaced, because the leaf cache's fast path never re-checks which
  CA is active. Best-effort like the rest.
  """
  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias AlterneraProxy.Settings
  alias AlterneraProxy.SSL.CaNotifications
  alias AlterneraProxy.SSL.CertificateActivationLock
  alias AlterneraProxy.SSL.CertificateManager
  alias AlterneraProxy.SSL.TenantCertificate

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.before_action(&deactivate_others/1)
    |> Ash.Changeset.after_action(fn changeset, cert ->
      materialize_and_notify(changeset, cert)
      {:ok, cert}
    end)
    |> Ash.Changeset.after_transaction(fn changeset, result ->
      with {:ok, cert} <- result do
        publish_active_ca(changeset.tenant || cert.tenant_id)
      end

      result
    end)
  end

  defp deactivate_others(changeset) do
    id = changeset.data.id
    tenant_id = changeset.tenant || Ash.Changeset.get_attribute(changeset, :tenant_id)
    actor = AlterneraProxy.SystemActor.new()

    # Held for the rest of this update transaction, so a concurrent activation
    # for the same tenant waits here and then sees this row as its sibling.
    CertificateActivationLock.acquire_tenant_xact!(tenant_id)

    TenantCertificate
    |> Ash.Query.set_tenant(tenant_id)
    |> Ash.Query.filter(active == true and id != ^id)
    # `ca_release: :skip` tells `Notifiers.ReleaseTenantCertificate` that this
    # is an activation's bookkeeping, not an operator deactivating a CA: the
    # after-transaction hook below publishes the new active CA, and running the
    # release cleanup per sibling would refresh the settings cache, purge the
    # leaf cache and reconcile the "no active CA" warning for a tenant that is
    # about to have an active CA again. A safeguard rather than load-bearing
    # today: the `[:atomic]` strategy this bulk update runs under emits no
    # per-record notification for the notifier to act on.
    |> Ash.bulk_update(:deactivate, %{},
      actor: actor,
      authorize?: false,
      tenant: tenant_id,
      context: %{ca_release: :skip}
    )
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
    best_effort("disk materialization for tenant #{tenant_id} cert #{cert.id}", fn ->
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
    end)
  end

  # Runs after the commit, which is the first moment another process can read
  # the new active CA: the settings cache reloads on its own connection, so the
  # `Settings.refresh/0` inside the after-action above may still have seen the
  # previous active certificate. Reload synchronously, then drop the tenant's
  # cached leaf-certificate paths — the ETS fast path in
  # `CertificateManager.get_certificate_for_domain/2` does not consult the
  # active CA, so hosts already intercepted on this node would keep being
  # served leaves signed by the CA this activation replaced.
  defp publish_active_ca(tenant_id) do
    best_effort("settings reload + leaf-cache invalidation for tenant #{tenant_id}", fn ->
      Settings.refresh_sync()
      CertificateManager.invalidate_tenant_everywhere(tenant_id)
    end)
  end

  defp reconcile_notifications(tenant_id) do
    best_effort("CaNotifications.reconcile for tenant #{tenant_id}", fn ->
      CaNotifications.reconcile(tenant_id)
      :ok
    end)
  end

  # The after-action's policy in one place: the DB row is the source of truth
  # and both steps re-run on demand, so nothing either of them does may fail
  # the activation the operator asked for — including by raising or exiting,
  # which `CertificateManager` and `CaNotifications` can both do (a GenServer
  # call to a manager that is down, a File.write! on an unwritable data
  # directory). Everything is logged, `label` saying which step it was.
  defp best_effort(label, fun) do
    fun.()
  rescue
    e ->
      Logger.error("[ActivateTenantCertificateExclusively] #{label} raised: #{inspect(e)}")

      :ok
  catch
    :exit, reason ->
      Logger.error("[ActivateTenantCertificateExclusively] #{label} exited: #{inspect(reason)}")

      :ok
  end
end

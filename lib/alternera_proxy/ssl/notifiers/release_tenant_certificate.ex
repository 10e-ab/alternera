defmodule AlterneraProxy.SSL.Notifiers.ReleaseTenantCertificate do
  @moduledoc """
  Performs the node-local cleanup a tenant CA needs when it stops being the
  tenant's signing CA — on `:deactivate` and on `:destroy`, whichever caller
  ran the action.

  ## Why a notifier and not a change

  `:activate` gets its side effects from a change
  (`AlterneraProxy.SSL.Changes.ActivateTenantCertificateExclusively`), but the
  other two directions cannot: `:deactivate` and `:destroy` both
  `require_atomic?` (the default), and `ActivateTenantCertificateExclusively`
  bulk-deactivates a tenant's other rows through `Ash.bulk_update/4`, whose
  strategy is `[:atomic]`. A change carrying hooks would either be skipped on
  the atomic path — silently doing nothing for the single-record callers we
  are here to fix — or, with `require_atomic? false`, break the sibling
  bulk-deactivation that keeps the partial unique index from firing during an
  activation. A notifier is orthogonal to both: Ash holds the notification
  until the transaction for the resource closes, then delivers it whatever
  strategy the action used.

  Before this, only the certificates tab did the cleanup, by calling
  `CertificateManager` and `CaNotifications` itself. The MCP tools
  (`deactivate_tenant_certificate`, `delete_tenant_certificate`) and the
  JSON:API routes (`PATCH /:id/deactivate`, `DELETE`) ran the bare Ash action,
  so over those two interfaces a deactivated CA kept its `active_certificate_id`
  in the settings cache and its leaves in the certificate cache — CONNECTs went
  on being intercepted with it, the leaf cache never converging — a deleted CA
  left its key material on disk, and the "no active CA" notification was never
  raised.

  ## What it does

  * `:deactivate` — `CertificateManager.deactivate_tenant_certificate/1`:
    reloads the settings cache synchronously and drops the tenant's cached leaf
    paths on this node and across the cluster.
  * `:destroy` — `CertificateManager.delete_tenant_certificate/2`: the same,
    plus removing the CA directory (cert, encrypted key, minted leaves) from
    disk.
  * Both — `CaNotifications.reconcile/1`, which raises the "no active CA —
    HTTPS is 100% passthrough" warning when that is now the tenant's state and
    resolves it when it is not. As bookkeeping the action implies rather than a
    user-initiated write, it runs as the system actor, like the activation's
    own reconciliation.

  Each step is best-effort and logged: the row is already gone or already
  inactive by the time we are called, and the caller asked to deactivate a
  certificate, not to hear about a cache. `CertificateManager` re-resolves the
  active CA on the next leaf request and the settings cache reloads
  periodically, so a failure here degrades rather than breaks.

  Skipped when the changeset carries `ca_release: :skip`, which
  `ActivateTenantCertificateExclusively` sets on its sibling bulk-deactivation:
  that is an activation in progress, and its own change publishes the new
  active CA afterwards. That is a safeguard, not today's behaviour — the
  `[:atomic]` strategy the bulk update runs under produces no per-record
  notification — so it is pinned by a test against `notify/1` directly rather
  than through an activation.

  The calls go through `AlterneraProxy.SSL.Notifiers.Effects`, so
  `TenantCertificate`, which names this notifier, does not depend on
  `CertificateManager` at compile time.
  """

  use Ash.Notifier

  require Logger

  alias AlterneraProxy.SSL.Notifiers.Effects

  @impl true
  def notify(%Ash.Notifier.Notification{action: %{name: name}} = notification)
      when name in [:deactivate, :destroy] do
    cond do
      skip?(notification) ->
        :ok

      is_nil(tenant_id(notification)) ->
        Logger.error(
          "[cert] #{name} notification for #{inspect(notification.resource)} carried no tenant; " <>
            "skipping certificate cleanup"
        )

        :ok

      true ->
        release(name, tenant_id(notification), certificate_id(notification))
    end
  end

  def notify(_notification), do: :ok

  defp release(:deactivate, tenant_id, _certificate_id) do
    best_effort("deactivation cleanup for tenant #{tenant_id}", fn ->
      Effects.deactivate_tenant_certificate(tenant_id)
    end)

    reconcile(tenant_id)
  end

  defp release(:destroy, tenant_id, nil) do
    Logger.error(
      "[cert] destroy notification for tenant #{tenant_id} carried no certificate id; " <>
        "the CA files could not be removed from disk"
    )

    reconcile(tenant_id)
  end

  defp release(:destroy, tenant_id, certificate_id) do
    best_effort("deletion cleanup for tenant #{tenant_id} cert #{certificate_id}", fn ->
      Effects.delete_tenant_certificate(tenant_id, certificate_id)
    end)

    reconcile(tenant_id)
  end

  defp reconcile(tenant_id) do
    best_effort("CaNotifications.reconcile for tenant #{tenant_id}", fn ->
      Effects.reconcile_ca_notifications(tenant_id)
    end)
  end

  # The activation's sibling bookkeeping, not an operator deactivation.
  defp skip?(%{changeset: %Ash.Changeset{context: %{ca_release: :skip}}}), do: true
  defp skip?(_notification), do: false

  # `data` is the record as the action left it; the changeset is the fallback
  # for a destroy that did not return one.
  defp tenant_id(%{changeset: %Ash.Changeset{tenant: tenant}}) when is_binary(tenant), do: tenant
  defp tenant_id(%{data: %{tenant_id: tenant_id}}) when is_binary(tenant_id), do: tenant_id

  defp tenant_id(%{changeset: %Ash.Changeset{data: %{tenant_id: tenant_id}}})
       when is_binary(tenant_id),
       do: tenant_id

  defp tenant_id(_notification), do: nil

  defp certificate_id(%{data: %{id: id}}) when is_binary(id), do: id

  defp certificate_id(%{changeset: %Ash.Changeset{data: %{id: id}}}) when is_binary(id), do: id

  defp certificate_id(_notification), do: nil

  # `CertificateManager` shells out to the file system and calls into the
  # settings cache, and `CaNotifications` writes a row: both can raise or exit
  # (an unwritable data directory, a manager that is down, a database that just
  # went away). None of that may surface as a failure of an action that has
  # already committed. Same policy, and the same `label`, as the activation's
  # after-action hook.
  defp best_effort(label, fun) do
    fun.()
  rescue
    e -> Logger.error("[cert] #{label} raised: #{inspect(e)}")
  catch
    :exit, reason -> Logger.error("[cert] #{label} exited: #{inspect(reason)}")
  end
end

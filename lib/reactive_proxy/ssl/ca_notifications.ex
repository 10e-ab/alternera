defmodule ReactiveProxy.SSL.CaNotifications do
  @moduledoc """
  Manages the persistent "no active CA" notification for a tenant.

  Since the CA-removal work (H5), a tenant with no active MITM CA has all its
  HTTPS traffic pass through untouched — not intercepted, recorded, or modified.
  This surfaces that state as a persistent, tenant-scoped warning notification
  that shows wherever `@persistent_notifications` render (monitor, search, …).

  `reconcile/1,2` raises the notification when the tenant has no active CA and
  resolves it when one is active, through `SystemNotifications` like every
  other producer: the row is kept as history with a Recovered mark, an
  acknowledged row stays silent instead of erroring on every reconcile, and a
  recurrence revives it. Call it from the `CertificateExpiryChecker` (all
  tenants) and whenever a CA is activated/deactivated/deleted (for
  immediacy). It is idempotent and only broadcasts a `notifications_updated`
  event when it actually changed state.
  """
  require Logger

  alias ReactiveProxy.Monitoring.SystemNotifications
  alias ReactiveProxy.SSL.TenantCertificate

  @reference_id "no_active_ca"
  @category :security
  @severity :warning
  @title "No active CA — HTTPS is 100% passthrough"
  @message "This tenant has no active CA certificate, so all HTTPS traffic is " <>
             "tunneled through untouched — it is not intercepted, recorded, or modified."

  @doc """
  Ensure the "no active CA" notification is raised iff the tenant has no active CA.
  Broadcasts `{:notifications_updated, tenant_id}` on change so live pages refresh.
  """
  @spec reconcile(String.t(), Ash.Resource.record() | struct() | nil) :: :ok
  def reconcile(tenant_id, actor \\ ReactiveProxy.SystemActor.new()) when is_binary(tenant_id) do
    result =
      if has_active_ca?(tenant_id, actor) do
        SystemNotifications.resolve(@reference_id, tenant_id: tenant_id, broadcast: false)
      else
        SystemNotifications.upsert(@reference_id, @severity, @title, @message,
          tenant_id: tenant_id,
          category: @category,
          broadcast: false,
          link: "/tenants/#{tenant_id}?tenants_tab=certificates",
          link_text: "View Certificates"
        )
      end

    if result in [:created, :updated, :resolved],
      do: SystemNotifications.broadcast_change(tenant_id)

    :ok
  end

  @doc """
  Reconcile the notification for every tenant. Used to seed/backfill the state
  (e.g. one-off after this feature ships) and as a safety net.
  """
  @spec reconcile_all(Ash.Resource.record() | struct() | nil) :: :ok
  def reconcile_all(actor \\ ReactiveProxy.SystemActor.new()) do
    case Ash.read(ReactiveProxy.Accounts.Tenant, actor: actor, authorize?: false) do
      {:ok, tenants} ->
        Enum.each(tenants, &reconcile(&1.id, actor))
        :ok

      {:error, error} ->
        Logger.error("[CaNotifications] reconcile_all failed to list tenants: #{inspect(error)}")
        :ok
    end
  end

  defp has_active_ca?(tenant_id, actor) do
    case TenantCertificate.get_active_for_tenant(%{tenant_id: tenant_id},
           actor: actor,
           tenant: tenant_id,
           not_found_error?: false
         ) do
      {:ok, cert} when not is_nil(cert) -> true
      _ -> false
    end
  end
end

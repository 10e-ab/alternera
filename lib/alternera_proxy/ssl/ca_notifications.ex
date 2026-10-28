defmodule AlterneraProxy.SSL.CaNotifications do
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

  alias AlterneraProxy.Monitoring.SystemNotifications
  alias AlterneraProxy.SSL.TenantCertificate

  @reference_id "no_active_ca"
  @category :security
  @severity :warning
  @title "No active CA — HTTPS is 100% passthrough"
  @message "This tenant has no active CA certificate, so all HTTPS traffic is " <>
             "tunneled through untouched — it is not intercepted, recorded, or modified."

  # A SECOND way to reach the same passthrough state, which `reconcile/1`
  # cannot see: the tenant has an active CA row, but its private key will not
  # decrypt (a rotated CLOAK_KEY, a rotated SECRET_KEY_BASE under the legacy
  # envelope, a corrupt blob). `has_active_ca?/2` asks only whether an active
  # row exists, so on its own it would RESOLVE the warning above and report
  # the tenant healthy while every HTTPS connection passes through
  # unintercepted. Hence a separate reference id, raised from the decrypt call
  # sites and cleared when a decrypt next succeeds.
  @undecryptable_reference_id "ca_key_undecryptable"
  @undecryptable_severity :error
  @undecryptable_title "CA private key cannot be decrypted — HTTPS is passthrough"
  @undecryptable_message "The active CA certificate's private key could not be decrypted, so " <>
                           "it cannot sign intercepted connections and all HTTPS traffic is " <>
                           "tunneled through untouched. The key was most likely encrypted " <>
                           "under a different CLOAK_KEY (or, for a pre-migration row, a " <>
                           "different SECRET_KEY_BASE)."

  @doc """
  Ensure the "no active CA" notification is raised iff the tenant has no active CA.
  Broadcasts `{:notifications_updated, tenant_id}` on change so live pages refresh.
  """
  @spec reconcile(String.t(), Ash.Resource.record() | struct() | nil) :: :ok
  def reconcile(tenant_id, actor \\ AlterneraProxy.SystemActor.new()) when is_binary(tenant_id) do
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
  def reconcile_all(actor \\ AlterneraProxy.SystemActor.new()) do
    case Ash.read(AlterneraProxy.Accounts.Tenant, actor: actor, authorize?: false) do
      {:ok, tenants} ->
        Enum.each(tenants, &reconcile(&1.id, actor))
        :ok

      {:error, error} ->
        Logger.error("[CaNotifications] reconcile_all failed to list tenants: #{inspect(error)}")
        :ok
    end
  end

  @doc """
  Raise the persistent "CA key cannot be decrypted" notification for a tenant.

  Call this from any path that holds an active CA row but could not decrypt its
  key. Idempotent, and safe to call on the interception hot path: it never
  raises and never blocks the fallback to passthrough.
  """
  @spec flag_undecryptable_key(String.t(), Ash.Resource.record() | struct() | nil) :: :ok
  def flag_undecryptable_key(tenant_id, _actor \\ AlterneraProxy.SystemActor.new())
      when is_binary(tenant_id) do
    result =
      SystemNotifications.upsert(
        @undecryptable_reference_id,
        @undecryptable_severity,
        @undecryptable_title,
        @undecryptable_message,
        tenant_id: tenant_id,
        category: @category,
        broadcast: false,
        link: "/tenants/#{tenant_id}?tenants_tab=certificates",
        link_text: "View Certificates"
      )

    if result in [:created, :updated], do: SystemNotifications.broadcast_change(tenant_id)
    :ok
  end

  @doc """
  Clear the "CA key cannot be decrypted" notification after a decrypt succeeds.
  """
  @spec clear_undecryptable_key(String.t(), Ash.Resource.record() | struct() | nil) :: :ok
  def clear_undecryptable_key(tenant_id, _actor \\ AlterneraProxy.SystemActor.new())
      when is_binary(tenant_id) do
    resolved? =
      SystemNotifications.resolve(@undecryptable_reference_id,
        tenant_id: tenant_id,
        broadcast: false
      ) == :resolved

    if resolved?, do: SystemNotifications.broadcast_change(tenant_id)
    :ok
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

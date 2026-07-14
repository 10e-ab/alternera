defmodule ReactiveProxy.SSL.CaNotifications do
  @moduledoc """
  Manages the persistent "no active CA" notification for a tenant.

  Since the CA-removal work (H5), a tenant with no active MITM CA has all its
  HTTPS traffic pass through untouched — not intercepted, recorded, or modified.
  This surfaces that state as a persistent, tenant-scoped warning notification
  that shows wherever `@persistent_notifications` render (monitor, search, …).

  `reconcile/1,2` upserts the notification when the tenant has no active CA and
  resolves (destroys) it when one is active. Call it from the daily
  `CertificateExpiryChecker` (all tenants) and whenever a CA is
  activated/deactivated/deleted (for immediacy). It is idempotent and only
  broadcasts a `notifications_updated` event when it actually changed state.
  """
  require Logger
  require Ash.Query
  import Ash.Expr

  alias ReactiveProxy.Accounts.Notification
  alias ReactiveProxy.SSL.TenantCertificate

  @reference_id "no_active_ca"
  @category :security
  @severity :warning
  @title "No active CA — HTTPS is 100% passthrough"
  @message "This tenant has no active CA certificate, so all HTTPS traffic is " <>
             "tunneled through untouched — it is not intercepted, recorded, or modified."

  @doc """
  Ensure the "no active CA" notification exists iff the tenant has no active CA.
  Broadcasts `{:notifications_updated, tenant_id}` on change so live pages refresh.
  """
  @spec reconcile(String.t(), Ash.Resource.record() | struct() | nil) :: :ok
  def reconcile(tenant_id, actor \\ ReactiveProxy.SystemActor.new()) when is_binary(tenant_id) do
    changed? =
      if has_active_ca?(tenant_id, actor) do
        resolve(tenant_id, actor)
      else
        upsert(tenant_id, actor)
      end

    if changed?, do: broadcast(tenant_id)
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

  # Returns true when a NEW notification was created (false when it already
  # existed and was just refreshed) so callers only broadcast on real changes.
  defp upsert(tenant_id, actor) do
    existed? = notification_exists?(tenant_id, actor)

    case Ash.create(
           Notification,
           %{
             tenant_id: tenant_id,
             category: @category,
             severity: @severity,
             title: @title,
             message: @message,
             reference_id: @reference_id
           },
           actor: actor,
           tenant: tenant_id
         ) do
      {:ok, _notification} ->
        not existed?

      {:error, error} ->
        Logger.error(
          "[CaNotifications] failed to upsert for tenant #{tenant_id}: #{inspect(error)}"
        )

        false
    end
  end

  # Returns true when at least one notification was destroyed.
  defp resolve(tenant_id, actor) do
    case pending(tenant_id, actor) do
      [] ->
        false

      notifications ->
        Enum.each(notifications, fn n ->
          case Ash.destroy(n, actor: actor, tenant: tenant_id) do
            :ok ->
              :ok

            {:ok, _} ->
              :ok

            {:error, error} ->
              Logger.warning(
                "[CaNotifications] failed to resolve notification for tenant #{tenant_id}: #{inspect(error)}"
              )
          end
        end)

        true
    end
  end

  defp notification_exists?(tenant_id, actor), do: pending(tenant_id, actor) != []

  defp pending(tenant_id, actor) do
    query =
      Notification
      |> Ash.Query.filter(
        expr(tenant_id == ^tenant_id and reference_id == ^@reference_id and acknowledged == false)
      )

    case Ash.read(query, actor: actor, tenant: tenant_id) do
      {:ok, notifications} ->
        notifications

      {:error, error} ->
        Logger.error(
          "[CaNotifications] failed to read notifications for tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  defp broadcast(tenant_id) do
    Phoenix.PubSub.broadcast(
      ReactiveProxy.PubSub,
      "notifications:#{tenant_id}",
      {:notifications_updated, tenant_id}
    )
  end
end

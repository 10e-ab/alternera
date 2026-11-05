defmodule AlterneraProxy.SSL.Notifiers.Effects do
  @moduledoc """
  What the SSL notifiers (`ReleaseTenantCertificate`, `RetireUpstreamPools`)
  do once their resource's action has committed: drop a deactivated or
  deleted tenant CA from the caches and the disk, reconcile the "no active
  CA" notification, and retire upstream pools (also for
  `AlterneraProxy.SSL.TrustStore.Loader`).

  A notifier is named in its resource at compile time, so the resource
  depends at compile time on everything the notifier reaches. The work here
  is `CertificateManager`'s, `CaNotifications`' and `PoolManager`'s, and they
  reach most of the proxy, back to the SSL resources themselves. This
  module references none of them: each call goes to the implementation
  `config/config.exs` names under `:ssl_notifier_effects`
  (`AlterneraProxy.Application.SSLNotifierEffects`), looked up when the notifier runs.
  """

  @doc "`CertificateManager.deactivate_tenant_certificate/1`."
  @callback deactivate_tenant_certificate(tenant_id :: String.t()) :: term()

  @doc "`CertificateManager.delete_tenant_certificate/2`."
  @callback delete_tenant_certificate(tenant_id :: String.t(), certificate_id :: String.t()) ::
              term()

  @doc "`CaNotifications.reconcile/1`."
  @callback reconcile_ca_notifications(tenant_id :: String.t()) :: :ok

  @doc "`PoolManager.retire_pools_everywhere/2`."
  @callback retire_pools_everywhere(tenant_id :: String.t(), reason :: atom()) :: term()

  @doc """
  `PoolManager.retire_pools/2` on this node for each tenant, or for every
  tenant that has pools here (`:all`).
  """
  @callback retire_pools_on_node(:all | [String.t()], reason :: atom()) :: term()

  @doc "See `c:deactivate_tenant_certificate/1`."
  def deactivate_tenant_certificate(tenant_id),
    do: impl().deactivate_tenant_certificate(tenant_id)

  @doc "See `c:delete_tenant_certificate/2`."
  def delete_tenant_certificate(tenant_id, certificate_id),
    do: impl().delete_tenant_certificate(tenant_id, certificate_id)

  @doc "See `c:reconcile_ca_notifications/1`."
  def reconcile_ca_notifications(tenant_id), do: impl().reconcile_ca_notifications(tenant_id)

  @doc "See `c:retire_pools_everywhere/2`."
  def retire_pools_everywhere(tenant_id, reason),
    do: impl().retire_pools_everywhere(tenant_id, reason)

  @doc "See `c:retire_pools_on_node/2`."
  def retire_pools_on_node(scope, reason), do: impl().retire_pools_on_node(scope, reason)

  defp impl, do: Application.fetch_env!(:alternera_proxy, :ssl_notifier_effects)
end

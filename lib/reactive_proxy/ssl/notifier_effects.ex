defmodule ReactiveProxy.SSL.NotifierEffects do
  @moduledoc """
  The implementation of `ReactiveProxy.SSL.Notifiers.Effects`: each call goes
  to the module that does the work.
  """

  @behaviour ReactiveProxy.SSL.Notifiers.Effects

  alias ReactiveProxy.Proxy.PoolManager
  alias ReactiveProxy.SSL.CaNotifications
  alias ReactiveProxy.SSL.CertificateManager

  @impl true
  defdelegate deactivate_tenant_certificate(tenant_id), to: CertificateManager

  @impl true
  defdelegate delete_tenant_certificate(tenant_id, certificate_id), to: CertificateManager

  @impl true
  def reconcile_ca_notifications(tenant_id), do: CaNotifications.reconcile(tenant_id)

  @impl true
  defdelegate retire_pools_everywhere(tenant_id, reason), to: PoolManager
end

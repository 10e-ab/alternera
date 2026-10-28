defmodule AlterneraProxy.SSL.NotifierEffects do
  @moduledoc """
  The implementation of `AlterneraProxy.SSL.Notifiers.Effects`: each call goes
  to the module that does the work.
  """

  @behaviour AlterneraProxy.SSL.Notifiers.Effects

  alias AlterneraProxy.Proxy.PoolManager
  alias AlterneraProxy.SSL.CaNotifications
  alias AlterneraProxy.SSL.CertificateManager

  @impl true
  defdelegate deactivate_tenant_certificate(tenant_id), to: CertificateManager

  @impl true
  defdelegate delete_tenant_certificate(tenant_id, certificate_id), to: CertificateManager

  @impl true
  def reconcile_ca_notifications(tenant_id), do: CaNotifications.reconcile(tenant_id)

  @impl true
  defdelegate retire_pools_everywhere(tenant_id, reason), to: PoolManager
end

defmodule AlterneraProxy.Application.SSLNotifierEffects do
  @moduledoc """
  The implementation of `AlterneraProxy.SSL.Notifiers.Effects`: each call goes
  to the module that does the work. It sits in the composition root because
  retiring pools is `Proxy`'s, which `SSL` may not name.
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

  @impl true
  def retire_pools_on_node(:all, reason), do: PoolManager.retire_all_pools(reason)

  def retire_pools_on_node(tenant_ids, reason) when is_list(tenant_ids),
    do: Enum.each(tenant_ids, &PoolManager.retire_pools(&1, reason))
end

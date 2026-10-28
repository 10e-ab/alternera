defmodule AlterneraProxy.SSL.Notifiers.RetireUpstreamPools do
  @moduledoc """
  Retires a tenant's upstream connection pools when one of its upstream CA
  certificates is deleted.

  A pooled upstream connection was TLS-verified under the trust in force when
  it was dialled. Deleting a CA removes trust, but the connections already in
  the tenant's H1 pools and H2 holders would stay and be reused. On a
  `:destroy` of `AlterneraProxy.SSL.UpstreamCaCertificate` this calls
  `AlterneraProxy.Proxy.PoolManager.retire_pools_everywhere/2` with the reason
  `:upstream_ca_removed`, which bumps the tenant's pool generation on this node
  and announces it to the other nodes.

  Every other action is ignored: `:create` adds trust, and `:update` only
  accepts the name and description.

  It is a notifier, not a change, for the same reason as
  `AlterneraProxy.SSL.Notifiers.ReleaseTenantCertificate`: `:destroy` is atomic,
  and Ash delivers the notification after the transaction closes whatever
  strategy the action used, to every caller (UI, MCP tools, JSON:API).

  Best-effort and logged: the row is already gone when we are called. An exit
  from the pool manager (it is down) is logged as a warning, and a
  notification with no tenant id is logged as an error and skipped. Neither
  surfaces as a failure of the action.

  The call goes through `AlterneraProxy.SSL.Notifiers.Effects`, so
  `UpstreamCaCertificate`, which names this notifier, does not depend on
  `PoolManager` at compile time.
  """

  use Ash.Notifier

  require Logger

  alias AlterneraProxy.SSL.Notifiers.Effects

  @impl true
  def notify(%Ash.Notifier.Notification{action: %{name: :destroy}} = notification) do
    case tenant_id(notification) do
      nil ->
        Logger.error(
          "[pool] destroy notification for #{inspect(notification.resource)} carried no tenant; " <>
            "skipping pool retirement"
        )

      tenant_id ->
        retire(tenant_id)
    end

    :ok
  end

  def notify(_notification), do: :ok

  defp retire(tenant_id) do
    Effects.retire_pools_everywhere(tenant_id, :upstream_ca_removed)
  rescue
    e ->
      Logger.error("[pool] retiring pools for tenant #{tenant_id} raised: #{inspect(e)}")
  catch
    :exit, reason ->
      Logger.warning(
        "[pool] could not retire pools for tenant #{tenant_id} after an upstream CA " <>
          "was removed: #{inspect(reason)}"
      )
  end

  defp tenant_id(%{changeset: %Ash.Changeset{tenant: tenant}}) when is_binary(tenant), do: tenant
  defp tenant_id(%{data: %{tenant_id: tenant_id}}) when is_binary(tenant_id), do: tenant_id

  defp tenant_id(%{changeset: %Ash.Changeset{data: %{tenant_id: tenant_id}}})
       when is_binary(tenant_id),
       do: tenant_id

  defp tenant_id(_notification), do: nil
end

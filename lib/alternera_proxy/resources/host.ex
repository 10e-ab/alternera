defmodule AlterneraProxy.Resources.Host do
  @moduledoc """
  The proxy's side of `AlterneraProxy.Resource.Host`: what a resource
  package's policy checks, version rows and cache change ask the proxy.

  The roles follow the proxy's own tenant resources
  (`Pipelines.Schema`'s policies): a read needs an enabled membership in the
  tenant, or an API key whose effective role there is `tenant_admin`,
  `test_admin` or `log_viewer`; a write needs `tenant_admin`, for a key its
  effective role (`Checks.ActorRoles.one_of?/3`, the lower of the key's role
  and its user's). The system actor and a licensed super admin pass
  everything.
  """

  @behaviour AlterneraProxy.Resource.Host

  alias AlterneraProxy.Checks.ActorRoles
  alias AlterneraProxy.Policies.SuperAdminCheck
  alias AlterneraProxy.Resources.Cache

  @read_key_roles [:tenant_admin, :test_admin, :log_viewer]

  @impl true
  def system_actor?(%{system: true}), do: true
  def system_actor?(actor), do: SuperAdminCheck.match?(actor, %{}, [])

  @impl true
  def licensed?, do: AlterneraProxy.Resources.available?()

  @impl true
  def role_allows?(nil, _tenant_id, _mode), do: false

  def role_allows?(actor, tenant_id, mode) do
    case ActorRoles.api_key(actor) do
      nil -> member?(actor, tenant_id, mode)
      _key -> ActorRoles.one_of?(actor, tenant_id, key_roles(mode))
    end
  end

  # A cached resource's write: the lookup cache drops the key on every node.
  @impl true
  def changed(tenant_id, name, key),
    do: Cache.changed(tenant_id, name, key)

  @impl true
  def actor_id(actor) do
    case ActorRoles.user_id(actor) do
      {:ok, id} when is_binary(id) -> id
      _ -> nil
    end
  end

  defp member?(actor, tenant_id, mode) do
    case ActorRoles.user_id(actor) do
      {:ok, user_id} when is_binary(user_id) ->
        ActorRoles.membership?(user_id, tenant_id, if(mode == :write, do: [:tenant_admin]))

      _ ->
        false
    end
  end

  defp key_roles(:read), do: @read_key_roles
  defp key_roles(:write), do: [:tenant_admin]
end

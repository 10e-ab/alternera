defmodule ReactiveProxy.Checks.ActorTenantMembership do
  @moduledoc """
  Ash policy check that verifies the actor (User) has a membership in the
  tenant specified by the changeset's tenant_id attribute.

  Use this instead of `relates_to_actor_via([:tenant, :memberships, :user])`
  for create actions, where the record doesn't exist yet and Ash can't
  traverse relationships.

  ## Options

    * `:roles` - optional list of role atoms to require (e.g. `[:tenant_admin, :test_admin]`).
      When omitted, any non-disabled membership matches.
  """
  use Ash.Policy.SimpleCheck

  require Ash.Query

  @impl Ash.Policy.Check
  def describe(opts) do
    case Keyword.get(opts, :roles) do
      nil -> "actor has a membership in the target tenant"
      roles -> "actor has a membership with role in #{inspect(roles)} in the target tenant"
    end
  end

  @impl Ash.Policy.SimpleCheck
  def match?(nil, _context, _opts), do: false

  def match?(%ReactiveProxy.Accounts.User{id: user_id}, %{changeset: changeset}, opts) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
    roles = Keyword.get(opts, :roles)

    cond do
      is_nil(tenant_id) or is_nil(user_id) ->
        false

      is_nil(roles) ->
        membership_exists?(user_id, tenant_id)

      true ->
        membership_exists_with_role?(user_id, tenant_id, roles)
    end
  end

  def match?(_actor, _context, _opts), do: false

  defp membership_exists?(user_id, tenant_id) do
    case ReactiveProxy.Accounts.UserTenantMembership
         |> Ash.Query.filter(user_id == ^user_id and tenant_id == ^tenant_id and not disabled)
         |> Ash.Query.limit(1)
         |> Ash.read(authorize?: false) do
      {:ok, [_ | _]} -> true
      _ -> false
    end
  end

  defp membership_exists_with_role?(user_id, tenant_id, roles) do
    case ReactiveProxy.Accounts.UserTenantMembership
         |> Ash.Query.filter(
           user_id == ^user_id and tenant_id == ^tenant_id and not disabled and role in ^roles
         )
         |> Ash.Query.limit(1)
         |> Ash.read(authorize?: false) do
      {:ok, [_ | _]} -> true
      _ -> false
    end
  end
end

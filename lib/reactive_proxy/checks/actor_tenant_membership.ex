defmodule ReactiveProxy.Checks.ActorTenantMembership do
  @moduledoc """
  Ash policy check that verifies the actor (User) has a membership in the
  tenant specified by the changeset's tenant_id attribute.

  Use this instead of `relates_to_actor_via([:tenant, :memberships, :user])`
  for create actions, where the record doesn't exist yet and Ash can't
  traverse relationships.
  """
  use Ash.Policy.SimpleCheck

  require Ash.Query

  @impl Ash.Policy.Check
  def describe(_opts) do
    "actor has a membership in the target tenant"
  end

  @impl Ash.Policy.SimpleCheck
  def match?(nil, _context, _opts), do: false

  def match?(%ReactiveProxy.Accounts.User{id: user_id}, %{changeset: changeset}, _opts) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    if is_nil(tenant_id) or is_nil(user_id) do
      false
    else
      case ReactiveProxy.Accounts.UserTenantMembership
           |> Ash.Query.filter(user_id == ^user_id and tenant_id == ^tenant_id and not disabled)
           |> Ash.Query.limit(1)
           |> Ash.read(authorize?: false) do
        {:ok, [_ | _]} -> true
        _ -> false
      end
    end
  end

  def match?(_actor, _context, _opts), do: false
end

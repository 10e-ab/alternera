defmodule ReactiveProxy.Checks.ActorTenantMembership do
  @moduledoc """
  Ash policy check that verifies the actor (User) has a membership in the
  tenant specified by the changeset's tenant_id attribute.

  Use this instead of `relates_to_actor_via([:tenant, :memberships, :user])`
  for create actions, where the record doesn't exist yet and Ash can't
  traverse relationships.

  ## Options

    * `:roles` - optional list of role atoms to require. Must be a subset of
      `#{inspect([:tenant_admin, :test_admin, :log_viewer])}`. Unknown roles
      raise at policy evaluation time so typos surface loudly instead of
      silently denying every request. When omitted, any non-disabled
      membership matches.
  """
  use Ash.Policy.SimpleCheck

  require Ash.Query
  require Logger

  # Mirrors UserTenantMembership's `attribute :role` constraints `one_of` set.
  @valid_roles [:tenant_admin, :test_admin, :log_viewer]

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
    roles = validate_roles(Keyword.get(opts, :roles))

    if is_nil(tenant_id) or is_nil(user_id) do
      false
    else
      membership_exists?(user_id, tenant_id, roles)
    end
  end

  def match?(_actor, _context, _opts), do: false

  defp validate_roles(nil), do: nil

  defp validate_roles([]) do
    raise ArgumentError,
          "ActorTenantMembership: :roles cannot be an empty list — " <>
            "omit the option entirely to allow any membership, or list valid roles"
  end

  defp validate_roles(roles) when is_list(roles) do
    case Enum.reject(roles, &(&1 in @valid_roles)) do
      [] ->
        roles

      invalid ->
        raise ArgumentError,
              "ActorTenantMembership: unknown role(s) #{inspect(invalid)}; " <>
                "valid roles are #{inspect(@valid_roles)}"
    end
  end

  defp validate_roles(other) do
    raise ArgumentError,
          "ActorTenantMembership: :roles must be a list of atoms, got #{inspect(other)}"
  end

  defp membership_exists?(user_id, tenant_id, roles) do
    query =
      ReactiveProxy.Accounts.UserTenantMembership
      |> Ash.Query.filter(user_id == ^user_id and tenant_id == ^tenant_id and not disabled)

    query =
      if roles do
        Ash.Query.filter(query, role in ^roles)
      else
        query
      end

    case query |> Ash.Query.limit(1) |> Ash.read(authorize?: false) do
      {:ok, [_ | _]} ->
        true

      {:ok, []} ->
        false

      {:error, error} ->
        Logger.error(
          "ActorTenantMembership check failed for user #{user_id}/tenant #{tenant_id} " <>
            "(roles: #{inspect(roles)}): #{inspect(error)}"
        )

        false
    end
  end
end

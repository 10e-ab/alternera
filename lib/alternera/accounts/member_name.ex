defmodule Alternera.Accounts.MemberName do
  @moduledoc """
  What a member of a tenant is called where other members see it.

  Every role may see who the members are by name: a request, a task, an
  alert and a message all say whose they are. An e-mail address is only the
  tenant admins' to see, so it never stands in for a name that is missing: a
  member without one is "Member" and the last four characters of their id,
  which tells two of them apart and says nothing about them.
  """

  alias Alternera.Accounts.EffectiveRole

  @doc "`user`'s name as any member may see it."
  @spec shown(map()) :: String.t()
  def shown(user) do
    case Map.get(user, :name) do
      name when is_binary(name) and name != "" -> name
      _none -> nameless(Map.get(user, :id))
    end
  end

  defp nameless(id) when is_binary(id), do: "Member " <> String.slice(id, -4, 4)
  defp nameless(_none), do: "A member"

  @doc "As `shown/1`, but a missing name is the address where the viewer `may_see_addresses?`."
  @spec shown(map(), boolean()) :: String.t()
  def shown(user, true) do
    case Map.get(user, :name) do
      name when is_binary(name) and name != "" -> name
      _none -> to_string(Map.get(user, :email) || shown(user))
    end
  end

  def shown(user, false), do: shown(user)

  @doc "Whether `actor` may see the members' addresses in the tenant: a tenant admin, or the system."
  @spec may_see_addresses?(term(), String.t()) :: boolean()
  def may_see_addresses?(%{system: true}, _tenant_id), do: true

  def may_see_addresses?(actor, tenant_id),
    do: EffectiveRole.one_of?(actor, tenant_id, [:tenant_admin])
end

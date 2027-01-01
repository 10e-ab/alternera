defmodule Alternera.Accounts.TenantRole do
  @moduledoc """
  Answers "is this user a tenant admin of that tenant?" for the web layer.

  The answer has three outcomes, not two: yes, no, and *could not be
  determined* (the membership read failed — a dropped pool checkout, a
  DB outage). Callers that gate access must not present the third one as
  the second: "you don't have permission" is false when the question was
  never answered. `tenant_admin/2` keeps the three apart; `tenant_admin?/2`
  fails closed for call sites where read-only is the right degraded state.

  Super-admin bypasses and licensing gates stay at the call site — this
  module is about the membership row only. A disabled membership never
  counts.

  A user who carries their memberships (`Checks.ActorRoles.memberships/1`) is
  answered from them, as `EffectiveRole` does.
  """

  require Logger

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.Checks.ActorRoles

  @doc """
  `{:ok, true}` when the user holds an enabled `:tenant_admin` membership in
  the tenant, `{:ok, false}` when they do not, `{:error, reason}` when the
  membership could not be read. The error is logged here so no caller has
  to remember to.
  """
  @spec tenant_admin(struct(), Ash.UUID.t() | String.t(), [struct()] | nil) ::
          {:ok, boolean()} | {:error, term()}
  def tenant_admin(user, tenant_id, memberships \\ nil)

  def tenant_admin(user, tenant_id, memberships) when is_list(memberships) do
    {:ok,
     Enum.any?(memberships, fn membership ->
       EffectiveRole.enabled_membership?(membership, user.id, tenant_id) and
         membership.role == :tenant_admin
     end)}
  end

  def tenant_admin(user, tenant_id, nil) do
    case ActorRoles.memberships(user) do
      nil -> read_tenant_admin(user, tenant_id)
      memberships -> tenant_admin(user, tenant_id, memberships)
    end
  end

  defp read_tenant_admin(user, tenant_id) do
    case UserTenantMembership.by_user_and_tenant(user.id, tenant_id, actor: user) do
      {:ok, [membership | _]} ->
        # The same rule the list branch applies; the read already narrowed to
        # this user and tenant, so only the `disabled` flag decides here.
        {:ok,
         EffectiveRole.enabled_membership?(membership, user.id, tenant_id) and
           membership.role == :tenant_admin}

      {:ok, []} ->
        {:ok, false}

      {:error, error} ->
        Logger.error(
          "Could not read tenant membership for user #{user.id} in tenant #{tenant_id}: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  @doc """
  Fail-closed form of `tenant_admin/2`: a read failure answers `false`
  (after logging). Use only where denying is a safe degraded state — e.g.
  hiding an edit affordance — never where the user is then told they lack
  permission.
  """
  @spec tenant_admin?(struct(), Ash.UUID.t() | String.t(), [struct()] | nil) :: boolean()
  def tenant_admin?(user, tenant_id, memberships \\ nil) do
    case tenant_admin(user, tenant_id, memberships) do
      {:ok, admin?} -> admin?
      {:error, _error} -> false
    end
  end
end

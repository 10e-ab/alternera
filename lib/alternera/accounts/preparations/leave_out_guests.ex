defmodule Alternera.Accounts.Preparations.LeaveOutGuests do
  @moduledoc """
  Leaves guest memberships out of every read of `UserTenantMembership`
  (plan 072 phase 9). A guest is a membership with the role `:guest`, but
  every question the code asks of a membership ("may this user work in that
  tenant, and as what") means a member: the tenant switcher, the LiveView
  mount, `EffectiveRole`, the MCP and JSON:API plugs. Leaving guests out
  here, and in the `Tenant.memberships` and `User.tenant_memberships`
  relationships that policy expressions traverse, keeps a guest out of all
  of them by default; a new check written the usual way refuses a guest
  without knowing guests exist.

  The places that mean guests too read with `context: %{include_guests:
  true}` (`Accounts.GuestLogins`) or through the `:with_guests` action
  (`User.guest_memberships`, which an `exists` in a filter reads through:
  Ash applies the destination's preparations there as well).
  """

  use Ash.Resource.Preparation

  require Ash.Query

  @impl true
  def prepare(query, _opts, _context) do
    if query.context[:include_guests] == true or query.action.name == :with_guests,
      do: query,
      else: Ash.Query.filter(query, role != :guest)
  end
end

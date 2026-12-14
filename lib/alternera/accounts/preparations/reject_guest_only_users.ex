defmodule Alternera.Accounts.Preparations.RejectGuestOnlyUsers do
  @moduledoc """
  Filters a guest (plan 072 phase 9: a user whose only memberships have the
  role `:guest`) out of `:sign_in_with_api_key`. A guest has their pages
  under `/guest` and no API or MCP: a key of theirs, made before they
  became a guest or by an admin, stops signing in. A user who is a member
  somewhere, or has no membership at all, is not affected.
  """
  use Ash.Resource.Preparation

  require Ash.Query

  @impl true
  def prepare(query, _opts, _context) do
    Ash.Query.filter(
      query,
      not exists(guest_memberships, true) or exists(tenant_memberships, true)
    )
  end
end

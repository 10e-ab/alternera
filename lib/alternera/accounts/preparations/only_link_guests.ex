defmodule Alternera.Accounts.Preparations.OnlyLinkGuests do
  @moduledoc """
  Narrows `:request_magic_link` to a user made for a guest login
  (`made_for_guest`) that is not turned off and has an opened login that
  signs in with a link (`GuestLogins.link_user_ids/1`, read as the system),
  and only when the sign-in page
  asked (`AlterneraWeb.SignInLive` sets `alternera_link_request: true` in
  the query's context, after its limits per address and per account).

  The strategy's own route, `/auth/user/magic_link/request`, sets no such
  context, so it finds nobody: no token row is stored and nothing is sent,
  for an admin's address as for an unknown one. `Senders.SendSignInLink`
  checks the licence and mail before it sends.
  """
  use Ash.Resource.Preparation

  require Ash.Query

  alias Alternera.Accounts.GuestLogins

  @impl true
  def prepare(query, _opts, _context) do
    if query.context[:alternera_link_request] == true do
      ids = GuestLogins.link_user_ids(Ash.Query.get_argument(query, :email))
      Ash.Query.filter(query, id in ^ids and made_for_guest == true and disabled == false)
    else
      Ash.Query.filter(query, false)
    end
  end
end

defmodule Alternera.Accounts.Preparations.AcceptedInvitation do
  @moduledoc """
  Lets `:sign_in_with_invitation` find a user only through an invitation
  that was accepted on the welcome page (`Accounts.GuestLogins.accept/2`):
  the token's jti must be the current invitation of a guest login that has
  been opened, the user must be that login's and made for a guest login.
  Anything else finds nobody, so a token posted straight to
  `/auth/user/invitation` without accepting it signs nobody in.

  The token's signature, expiry and revocation are checked by
  AshAuthentication's `SignInPreparation`, the next preparation, in its
  `prepare` (`Jwt.verify/3`): a token that fails, a withdrawn one included,
  filters the query to nobody, so the hook below finds no user and the
  login keeps its jti. Read after_action hooks run newest first, so that
  preparation's sign-in hook runs before this one, and an error there stops
  the chain. Only a sign-in that has succeeded lets go of the jti
  (`GuestLogins.invitation_used/1`): the token is used up.
  """
  use Ash.Resource.Preparation

  require Ash.Query

  alias Alternera.Accounts.GuestLogins
  alias AshAuthentication.Jwt

  @impl true
  def prepare(query, _opts, _context) do
    with token when is_binary(token) <- Ash.Query.get_argument(query, :token),
         {:ok, %{"jti" => jti}} <- Jwt.peek(token),
         %{opened_at: %DateTime{}} = login <- GuestLogins.current_invitation(jti) do
      query
      |> Ash.Query.filter(id == ^login.user_id and made_for_guest == true)
      |> Ash.Query.after_action(fn _query, users ->
        if users != [], do: GuestLogins.invitation_used(login)
        {:ok, users}
      end)
    else
      _ -> Ash.Query.filter(query, false)
    end
  end
end

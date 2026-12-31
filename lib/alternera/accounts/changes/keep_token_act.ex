defmodule Alternera.Accounts.Changes.KeepTokenAct do
  @moduledoc """
  Keeps the action a stored token is for (its `act` claim) in the row's
  `extra_data`, `%{"act" => …}`. A session's token has none. The token
  itself is not stored, and a password reset is stored under the same
  `purpose` as a session, so without it the two cannot be told apart
  (`Changes.RevokeLinksOnEmailChange`).
  """
  use Ash.Resource.Change

  alias AshAuthentication.Jwt

  @impl true
  def change(changeset, _opts, _context) do
    with token when is_binary(token) <- Ash.Changeset.get_argument(changeset, :token),
         {:ok, %{"act" => act}} when is_binary(act) <- Jwt.peek(token) do
      extra = Ash.Changeset.get_attribute(changeset, :extra_data) || %{}
      Ash.Changeset.change_attribute(changeset, :extra_data, Map.put(extra, "act", act))
    else
      # A session's, or one `StoreTokenChange` has refused already.
      _no_act -> changeset
    end
  end
end

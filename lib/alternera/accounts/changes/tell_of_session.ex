defmodule Alternera.Accounts.Changes.TellOfSession do
  @moduledoc """
  Tells what signs users in while the database is away
  (`Accounts.Hooks.user_sessions_changed/1`) that a token of theirs was stored
  or revoked. Attached to every action of `Accounts.Token` that does so.

  A token that is for one thing only (a mailed link, a password reset) is no
  session, and storing one is not told of.
  """
  use Ash.Resource.Change

  alias Alternera.Accounts.Hooks
  alias AshAuthentication.Jwt

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  @impl true
  def change(changeset, _opts, _context) do
    case user_id(changeset) do
      nil ->
        changeset

      user_id ->
        Ash.Changeset.after_transaction(changeset, fn
          _changeset, {:ok, _token} = result ->
            Hooks.user_sessions_changed(user_id)
            result

          _changeset, result ->
            result
        end)
    end
  end

  defp user_id(changeset) do
    case subject(changeset) do
      "user?id=" <> id -> id
      _other -> nil
    end
  end

  defp subject(changeset) do
    with :error <- Ash.Changeset.fetch_argument(changeset, :subject),
         {:ok, token} when is_binary(token) <- Ash.Changeset.fetch_argument(changeset, :token),
         {:ok, %{"sub" => subject} = claims} <- Jwt.peek(token) do
      if changeset.action.name != :store_token or session?(changeset, claims), do: subject
    else
      {:ok, subject} -> subject
      _no_subject -> nil
    end
  end

  defp session?(changeset, claims) do
    not is_map_key(claims, "act") and
      Ash.Changeset.get_attribute(changeset, :purpose) == "user"
  end
end

defmodule AlterneraWeb.SessionUser do
  @moduledoc """
  The signed-in user of a browser session, with a failed read told apart
  from a session that ended.

  AshAuthentication answers both with no user: its session reads match the
  token's row and the user, and take every other result, a database error
  included, for "not signed in". The plug then also deletes the token from the
  session, so one read that failed (the database restarting, the pool
  exhausted) signed the user out for good, and the connected mount sent them
  to `/sign-in` and off the page they were on.

  AshAuthentication still decides who is let in. Only when it finds no user
  for a session that holds a token is the token read again
  (`refuse_unreadable!/1`), to learn why:

    * the token is gone, expired, revoked or not ours, or its user is: the
      session ended, and the answer stands;
    * the read fails, or finds the session good after all (the first one
      failed): `AlterneraWeb.AccessUnreadableError`, a 503. Nobody is let in,
      and the session keeps its token for the next request. A LiveView's
      client joins again by itself.
  """

  require Logger

  alias Alternera.Accounts.{Token, User}
  alias AlterneraWeb.AccessUnreadableError
  alias AshAuthentication.{Jwt, TokenResource}
  alias AshAuthentication.Plug.Helpers

  @session_key "user_token"
  @message "Your session could not be read. Try again in a moment."

  @doc """
  `AshAuthentication.Plug.Helpers.retrieve_from_session/2` for this
  application: assigns `current_user`, or nil and drops the token of a session
  that ended. Raises `AccessUnreadableError` when the session could not be
  read.
  """
  @spec load(Plug.Conn.t()) :: Plug.Conn.t()
  def load(conn) do
    conn = Plug.Conn.fetch_session(conn)
    token = Plug.Conn.get_session(conn, @session_key)
    conn = Helpers.retrieve_from_session(conn, :alternera)

    if is_nil(conn.assigns[:current_user]), do: refuse_unreadable!(token)
    conn
  end

  @doc """
  For a session in which no user was found: raises `AccessUnreadableError`
  unless its token (or the LiveView session map holding it) is of a session
  that ended.
  """
  @spec refuse_unreadable!(map() | String.t() | nil) :: :ok
  def refuse_unreadable!(%{} = session), do: refuse_unreadable!(session[@session_key])

  def refuse_unreadable!(token) when is_binary(token) do
    case ended?(token) do
      true ->
        :ok

      false ->
        Logger.warning("[SessionUser] a session's first read failed and a second found it good")
        raise AccessUnreadableError, @message

      {:error, error} ->
        Logger.error("[SessionUser] a session could not be read: #{inspect(error)}")
        raise AccessUnreadableError, @message
    end
  end

  def refuse_unreadable!(_no_token), do: :ok

  # Every read here keeps its error. `Jwt.verify/2` does not: it looks for a
  # revocation and answers a failed read as it does a bad signature. Revoking
  # a token overwrites its row (the `jti` is the key), so a row with the
  # purpose "user" is of a token not revoked, and the rest of the check
  # (`verify/1`) needs no database.
  defp ended?(token) do
    with {:ok, %{"jti" => jti}} <- Jwt.peek(token),
         {:ok, [_row]} <-
           TokenResource.Actions.get_token(Token, %{"jti" => jti, "purpose" => "user"}),
         {:ok, %{"sub" => subject} = claims} when not is_map_key(claims, "act") <-
           verify(token) do
      user_gone?(subject)
    else
      {:error, %{class: class} = error} when class != :invalid -> {:error, error}
      _ended -> true
    end
  end

  # `Jwt.verify/2` without its look for a revocation.
  defp verify(token) do
    with {:ok, User} <- Jwt.token_to_resource(token, :alternera),
         {:ok, claims} <- Joken.verify(token, Jwt.Config.token_signer(User)) do
      User |> Jwt.Config.default_claims() |> Map.delete("jti") |> Joken.validate(claims, User)
    else
      _not_ours -> :error
    end
  end

  defp user_gone?(subject) do
    case AshAuthentication.subject_to_user(subject, User) do
      {:ok, %User{}} -> false
      {:ok, nil} -> true
      {:error, %Ash.Error.Query.NotFound{}} -> true
      {:error, error} -> {:error, error}
    end
  end
end

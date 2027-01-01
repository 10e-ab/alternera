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

  ## While the database is away

  With the installation's Database offline mode on, the copy in memory answers
  instead (`AlterneraWeb.OfflineSignIn`), from the first check the database
  misses, and also for a read that fails before that. A session the copy does
  not know is let in nowhere, but its token stays: the copy may be a few
  seconds behind, and the database has the last word when it is back.
  """

  require Logger

  alias Alternera.Accounts.{Token, User}
  alias Alternera.Proxy.SignInCopy
  alias AlterneraWeb.AccessUnreadableError
  alias AlterneraWeb.OfflineSignIn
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

    if OfflineSignIn.active?(),
      do: Plug.Conn.assign(conn, :current_user, OfflineSignIn.user(token)),
      else: load(conn, token)
  end

  defp load(conn, token) do
    with_token = conn
    conn = Helpers.retrieve_from_session(conn, :alternera)

    if is_nil(conn.assigns[:current_user]) do
      case found_unreadable(token) do
        :ended -> conn
        %User{} = user -> Plug.Conn.assign(with_token, :current_user, user)
      end
    else
      conn
    end
  end

  @doc """
  The user of a LiveView session in which the first read found none: from the
  copy when the database is away, or nil for a session that ended. Raises as
  `refuse_unreadable!/1` does.
  """
  @spec recover(map()) :: User.t() | nil
  def recover(%{} = session) do
    case found_unreadable(session[@session_key]) do
      :ended -> nil
      user -> user
    end
  end

  # The health check may notice an outage after the read that failed for it.
  defp found_unreadable(token) do
    refuse_unreadable!(token)
    :ended
  rescue
    error in AccessUnreadableError ->
      user = if SignInCopy.loaded?(), do: OfflineSignIn.user(token)
      user || reraise(error, __STACKTRACE__)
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
  # (`OfflineSignIn.claims/1`) needs no
  # database.
  defp ended?(token) do
    with {:ok, %{"jti" => jti}} <- Jwt.peek(token),
         {:ok, [_row]} <-
           TokenResource.Actions.get_token(Token, %{"jti" => jti, "purpose" => "user"}),
         {:ok, %{"sub" => subject}} <- OfflineSignIn.claims(token) do
      user_gone?(subject)
    else
      {:error, %{class: class} = error} when class != :invalid -> {:error, error}
      _ended -> true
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

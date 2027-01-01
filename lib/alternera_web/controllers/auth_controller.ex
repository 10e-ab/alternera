defmodule AlterneraWeb.AuthController do
  use AlterneraWeb, :controller
  use AshAuthentication.Phoenix.Controller
  require Logger

  alias Alternera.Accounts.Errors.SignInThrottled
  alias Alternera.Accounts.{GuestLogins, SignInThrottle}
  alias Alternera.Accounts.User
  alias Alternera.DatabaseOfflineMode
  alias AlterneraWeb.OfflineSignIn
  alias AlterneraWeb.Plugs.ReturnTo
  alias AshAuthentication.{Info, TokenResource}

  # A request for a link through a magic link strategy's own route
  # (`/auth/user/magic_link/request`, `/auth/user/invitation/request`)
  # signs nobody in: AshAuthentication hands no user. The answer is the
  # same whether the address has a login or not.
  def success(conn, {_strategy, :request}, nil, _token) do
    conn
    |> put_flash(:info, "If the address may sign in with a link, one is on its way.")
    |> redirect(to: ~p"/sign-in")
  end

  # Confirming an email change signs nobody in. The link goes to the NEW
  # address, which nothing has shown belongs to the account's owner, and the
  # confirm route needs only the token: the stock answer (store the user the
  # confirm action hands back, with the token it minted) gave whoever received
  # a mistyped address a session as that user, without a password. The minted
  # token is revoked, and a browser not already signed in as the user is sent
  # to the sign-in page.
  def success(conn, {:confirm_change, :confirm}, user, token) do
    revoke_token(token, "an email-change confirmation")

    if owner_session?(conn, user) do
      conn
      |> put_flash(:info, "Your email address has been changed")
      |> redirect(to: ~p"/settings")
    else
      conn
      |> put_flash(:info, "Your new email address is confirmed. Sign in to continue.")
      |> redirect(to: ~p"/sign-in")
    end
  end

  def success(conn, activity, user, _token) do
    guest? = GuestLogins.guest_only?(user)

    # A guest's link requests from where they signed in are not held back
    # by the account's shared total (`SignInThrottle.link_request/3`).
    # `conn.remote_ip` is the client as `Plugs.ClientIp` resolved it, by the
    # same `TrustedProxies` rules `SignInLive` applies to the address a link
    # is asked for from, so the two match behind a trusted proxy.
    if guest?, do: SignInThrottle.known_address(conn.remote_ip, to_string(user.email))

    return_to = ReturnTo.after_sign_in(conn, guest?)

    user = record_sign_in(activity, user, guest?)

    message =
      case activity do
        {:confirm_new_user, :confirm} -> "Your email address has now been confirmed"
        {:password, :reset} -> "Your password has successfully been reset"
        _ -> "You are now signed in"
      end

    conn
    |> forget_return_to(user)
    |> store_in_session(user)
    |> put_live_socket_id()
    # If your resource has a different name, update the assign name here (i.e :current_admin)
    |> assign(:current_user, user)
    |> put_flash(:info, message)
    |> redirect(to: return_to)
  end

  @doc """
  Ends a sign-in made while the database is away: takes the code the sign-in
  page was given (`AlterneraWeb.OfflineSignIn`) and begins the session.
  """
  def sign_in_offline(conn, params) do
    case OfflineSignIn.exchange(params["token"]) do
      {:ok, user, token} ->
        return_to = ReturnTo.after_sign_in(conn, false)

        conn
        # As `store_in_session/2` does: the id of a session from before the
        # sign-in is not the one after it.
        |> configure_session(renew: true)
        |> forget_return_to(user)
        |> put_session(:user_token, token)
        |> put_live_socket_id()
        |> put_flash(:info, "You are now signed in")
        |> redirect(to: return_to)

      :error ->
        conn
        |> put_flash(:error, "Your sign-in took too long. Try again.")
        |> redirect(to: ~p"/sign-in")
    end
  end

  # The id this session's LiveView sockets share, so that sign-out can
  # disconnect them (`sign_out/2`). One per sign-in, not per user: signing
  # out in one browser leaves the user's other sessions connected.
  defp put_live_socket_id(conn) do
    put_session(
      conn,
      :live_socket_id,
      "users_sessions:" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    )
  end

  # A temporary password is changed before any page opens, and the change ends
  # the session: the page is kept for the sign-in after it.
  defp forget_return_to(conn, %{must_change_password: true}), do: conn
  defp forget_return_to(conn, _user), do: delete_session(conn, :return_to)

  # Records the time of a sign-in with a password or a link, and a guest's
  # sign-in on their login.
  #
  # Both password phases count: the sign-in form is a LiveView, so it
  # validates the credentials itself and then POSTs a short-lived sign-in
  # token to the token-exchange route. That arrives here as
  # :sign_in_with_token, and matching only :sign_in left last_signed_in_at
  # permanently nil.
  defp record_sign_in({strategy, phase}, user, guest?)
       when (strategy == :password and phase in [:sign_in, :sign_in_with_token]) or
              strategy in [:magic_link, :invitation] do
    if guest?,
      do:
        GuestLogins.signed_in(
          user,
          if(strategy == :password, do: "with a password", else: "with a link")
        )

    case Ash.update(user, %{}, action: :record_sign_in, actor: Alternera.SystemActor.new()) do
      {:ok, updated_user} ->
        updated_user

      {:error, error} ->
        Logger.warning("Failed to record sign-in timestamp: #{inspect(error)}")
        user
    end
  end

  defp record_sign_in(_activity, user, _guest?), do: user

  defp owner_session?(conn, %{id: id}) do
    case conn.assigns[:current_user] do
      %{id: ^id} -> true
      _other -> false
    end
  end

  defp owner_session?(_conn, _user), do: false

  defp revoke_token(token, what) when is_binary(token) do
    token_resource = Info.authentication_tokens_token_resource!(User)

    case TokenResource.Actions.revoke(token_resource, token) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Failed to revoke the token minted by #{what}: #{inspect(error)}")
    end
  end

  defp revoke_token(_token, _what), do: :ok

  # A link by mail that has run out or was used already has a page of its
  # own on the sign-in page, which offers a new one.
  # An invitation used or withdrawn between opening the page and "Go to my
  # view" ends on the same page.
  def failure(conn, {:invitation, _phase}, reason) do
    Logger.info("An invitation was refused at sign-in: #{inspect(reason, limit: 5)}")
    redirect(conn, to: ~p"/sign-in?link=expired")
  end

  def failure(conn, {:magic_link, _phase}, reason) do
    Logger.info("A sign-in link was refused: #{inspect(reason, limit: 5)}")
    redirect(conn, to: ~p"/sign-in?link=expired")
  end

  def failure(conn, activity, reason) do
    message =
      case {activity, reason} do
        {_,
         %AshAuthentication.Errors.AuthenticationFailed{
           caused_by: %Ash.Error.Forbidden{
             errors: [%AshAuthentication.Errors.CannotConfirmUnconfirmedUser{}]
           }
         }} ->
          """
          You have already signed in another way, but have not confirmed your account.
          You can confirm your account using the link we sent to you, or by resetting your password.
          """

        {_, reason} ->
          if SignInThrottled.throttled?(reason) do
            "Too many sign-in attempts. Try again in a few minutes."
          else
            "Incorrect email or password"
          end
      end

    conn
    |> put_flash(:error, message)
    |> redirect(to: ~p"/sign-in")
  end

  def sign_out(conn, _params) do
    return_to = get_session(conn, :return_to) || ~p"/monitor"

    revoke_user_session_token(conn)

    # The token is revoked and the cookie cleared below, but a LiveView that is
    # already connected (another tab, the Workbench) checked both when it
    # mounted and would go on working until it remounted. Closing the
    # session's sockets makes each reconnect, and find no session.
    if live_socket_id = get_session(conn, :live_socket_id) do
      AlterneraWeb.Endpoint.broadcast(live_socket_id, "disconnect", %{})
    end

    # Not AshAuthentication's clear_session/2: it revokes session tokens for
    # every authenticated resource, and Tenant (API-key auth) has no token
    # resource, so it raises. The User token is revoked above instead.
    conn
    |> Plug.Conn.clear_session()
    |> Plug.Conn.configure_session(renew: true)
    |> put_flash(:info, "You are now signed out")
    |> redirect(to: return_to)
  end

  # Clearing the cookie alone leaves the token valid until it expires, so a
  # copy of the session cookie taken before sign-out would keep working.
  # Revoking it makes the presence check (require_token_presence_for_authentication?)
  # refuse it. A failed revocation is logged and sign-out still goes ahead.
  defp revoke_user_session_token(conn) do
    subject_name = Info.authentication_subject_name!(User)

    case get_session(conn, "#{subject_name}_token") do
      token when is_binary(token) ->
        if OfflineSignIn.signs_in?(), do: OfflineSignIn.sign_out(token), else: revoke(token)

      _none ->
        :ok
    end
  end

  defp revoke(token) do
    token_resource = Info.authentication_tokens_token_resource!(User)

    case TokenResource.Actions.revoke(token_resource, token) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Failed to revoke the session token on sign-out: #{inspect(error)}")
        # Lost with the database: it is written when that is back.
        if DatabaseOfflineMode.enabled?(), do: OfflineSignIn.sign_out(token)
    end
  end
end

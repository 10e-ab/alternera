defmodule AlterneraProxyWeb.AuthController do
  use AlterneraProxyWeb, :controller
  use AshAuthentication.Phoenix.Controller
  require Logger

  alias AlterneraProxy.Accounts.Errors.SignInThrottled
  alias AlterneraProxy.Accounts.User
  alias AshAuthentication.{Info, TokenResource}

  def success(conn, activity, user, _token) do
    return_to = get_session(conn, :return_to) || ~p"/monitor"

    # Record sign-in timestamp for password-based sign-ins.
    #
    # Both phases count: the sign-in form is a LiveView, so it validates the
    # credentials itself and then POSTs a short-lived sign-in token to the
    # token-exchange route. That arrives here as :sign_in_with_token, and
    # matching only :sign_in left last_signed_in_at permanently nil.
    user =
      case activity do
        {:password, phase} when phase in [:sign_in, :sign_in_with_token] ->
          case Ash.update(user, %{},
                 action: :record_sign_in,
                 actor: AlterneraProxy.SystemActor.new()
               ) do
            {:ok, updated_user} ->
              updated_user

            {:error, error} ->
              Logger.warning("Failed to record sign-in timestamp: #{inspect(error)}")
              user
          end

        _ ->
          user
      end

    message =
      case activity do
        {:confirm_new_user, :confirm} -> "Your email address has now been confirmed"
        {:password, :reset} -> "Your password has successfully been reset"
        _ -> "You are now signed in"
      end

    conn
    |> delete_session(:return_to)
    |> store_in_session(user)
    # The id this session's LiveView sockets share, so that sign-out can
    # disconnect them (`sign_out/2`). One per sign-in, not per user: signing
    # out in one browser leaves the user's other sessions connected.
    |> put_session(
      :live_socket_id,
      "users_sessions:" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    )
    # If your resource has a different name, update the assign name here (i.e :current_admin)
    |> assign(:current_user, user)
    |> put_flash(:info, message)
    |> redirect(to: return_to)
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
      AlterneraProxyWeb.Endpoint.broadcast(live_socket_id, "disconnect", %{})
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
        token_resource = Info.authentication_tokens_token_resource!(User)

        case TokenResource.Actions.revoke(token_resource, token) do
          :ok ->
            :ok

          {:error, error} ->
            Logger.error("Failed to revoke the session token on sign-out: #{inspect(error)}")
        end

      _none ->
        :ok
    end
  end
end

defmodule ReactiveProxyWeb.AuthController do
  use ReactiveProxyWeb, :controller
  use AshAuthentication.Phoenix.Controller
  require Logger

  def success(conn, activity, user, _token) do
    return_to = get_session(conn, :return_to) || ~p"/monitor"

    # Record sign-in timestamp for password-based sign-ins
    user =
      case activity do
        {:password, :sign_in} ->
          case Ash.update(user, %{},
                 action: :record_sign_in,
                 actor: ReactiveProxy.SystemActor.new()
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

        _ ->
          "Incorrect email or password"
      end

    conn
    |> put_flash(:error, message)
    |> redirect(to: ~p"/sign-in")
  end

  def sign_out(conn, _params) do
    return_to = get_session(conn, :return_to) || ~p"/monitor"

    # Use Plug.Conn.clear_session/1 instead of AshAuthentication's clear_session/2
    # to avoid token revocation errors for Tenant resource which uses API key auth
    # without a token_resource configured
    conn
    |> Plug.Conn.clear_session()
    |> Plug.Conn.configure_session(renew: true)
    |> put_flash(:info, "You are now signed out")
    |> redirect(to: return_to)
  end
end

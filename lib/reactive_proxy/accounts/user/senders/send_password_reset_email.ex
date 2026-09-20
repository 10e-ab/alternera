defmodule ReactiveProxy.Accounts.User.Senders.SendPasswordResetEmail do
  @moduledoc """
  Sends a password reset email.
  Also used for invite emails - if user has never signed in, shows invite messaging.

  This sender should not normally be reached with email disabled —
  `ReactiveProxy.Accounts.Actions.GatedRequestPasswordReset` already ignores
  the request silently when `ReactiveProxy.SystemSettings.email_enabled?/0`
  is false, the same way it already does for Free-mode installations. The
  no-op branch below is a defensive backstop for any other path that might
  reach this sender directly (console/mix-task callers, tests), not the
  primary gate.
  """

  use AshAuthentication.Sender
  use ReactiveProxyWeb, :verified_routes

  import Swoosh.Email

  require Logger

  alias ReactiveProxy.Email

  @impl true
  def send(user, token, _) do
    if ReactiveProxy.SystemSettings.email_enabled?() do
      deliver(user, token)
    else
      Logger.debug(
        "Password reset email skipped for #{user.id}: email is disabled for this installation"
      )

      :ok
    end
  end

  # A disabled installation may have no sender address configured at all —
  # `Swoosh.Email.from/2` rejects a nil address outright, so the email is
  # only built once we know we are actually going to try to send it.
  defp deliver(user, token) do
    {sender_name, sender_address} = Email.sender()
    is_invite = is_nil(user.last_signed_in_at) && is_nil(user.confirmed_at)

    email =
      new()
      |> from({sender_name, sender_address})
      |> to(to_string(user.email))
      |> subject(
        if is_invite, do: "You've been invited to Reactive Proxy", else: "Reset your password"
      )
      |> html_body(body(token: token, is_invite: is_invite))

    case Email.deliver(email) do
      {:ok, result} ->
        result

      {:error, reason} ->
        Logger.error("Failed to send password reset email for #{user.id}: #{inspect(reason)}")
        raise "Failed to send password reset email: #{inspect(reason)}"
    end
  end

  defp body(params) do
    url = url(~p"/password-reset/#{params[:token]}")

    if params[:is_invite] do
      """
      <h2>Welcome to Reactive Proxy!</h2>
      <p>You've been invited to join an organization on Reactive Proxy.</p>
      <p>Click the link below to set up your password and activate your account:</p>
      <p><a href="#{url}" style="display: inline-block; padding: 10px 20px; background-color: #2563eb; color: white; text-decoration: none; border-radius: 5px;">Set Up Your Account</a></p>
      <p>Or copy this link: <a href="#{url}">#{url}</a></p>
      <p>This link will expire in 3 days.</p>
      """
    else
      """
      <p>Click this link to reset your password:</p>
      <p><a href="#{url}">#{url}</a></p>
      """
    end
  end
end

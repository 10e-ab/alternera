defmodule Alternera.Accounts.User.Senders.SendPasswordResetEmail do
  @moduledoc """
  Sends a password reset email.
  Also used for invite emails - if user has never signed in, shows invite messaging.

  This sender should not normally be reached with email disabled —
  `Alternera.Accounts.Actions.GatedRequestPasswordReset` already ignores
  the request silently when `Alternera.SystemSettings.email_enabled?/0`
  is false, the same way it already does for Free-mode installations. The
  no-op branch below is a defensive backstop for any other path that might
  reach this sender directly (console/mix-task callers, tests), not the
  primary gate.
  """

  use AshAuthentication.Sender

  import Swoosh.Email

  require Logger

  alias Alternera.Email
  alias Alternera.EndpointConfig

  @impl true
  def send(user, token, _) do
    # One settings read for the whole send (`SystemSettings.email/0` reads
    # the row and decrypts its secrets on every call).
    settings = Alternera.SystemSettings.email()

    if Alternera.SystemSettings.email_enabled?(settings) do
      deliver(user, token, settings)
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
  defp deliver(user, token, settings) do
    {sender_name, sender_address} = Email.sender(settings)
    is_invite = is_nil(user.last_signed_in_at) && is_nil(user.confirmed_at)

    email =
      new()
      |> from({sender_name, sender_address})
      |> to(to_string(user.email))
      |> subject(
        if is_invite, do: "You've been invited to Alternera", else: "Reset your password"
      )
      |> html_body(body(token: token, is_invite: is_invite))

    Email.deliver!(email, "the password reset email for #{user.id}", settings)
  end

  defp body(params) do
    url = EndpointConfig.url(["password-reset", params[:token]])

    if params[:is_invite] do
      """
      <h2>Welcome to Alternera!</h2>
      <p>You've been invited to join an organization on Alternera.</p>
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

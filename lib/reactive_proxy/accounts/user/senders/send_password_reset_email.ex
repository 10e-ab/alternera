defmodule ReactiveProxy.Accounts.User.Senders.SendPasswordResetEmail do
  @moduledoc """
  Sends a password reset email.
  Also used for invite emails - if user has never signed in, shows invite messaging.
  """

  use AshAuthentication.Sender
  use ReactiveProxyWeb, :verified_routes

  import Swoosh.Email

  alias ReactiveProxy.Mailer

  @impl true
  def send(user, token, _) do
    {sender_name, sender_address} = email_sender()
    is_invite = is_nil(user.last_signed_in_at) && is_nil(user.confirmed_at)

    new()
    |> from({sender_name, sender_address})
    |> to(to_string(user.email))
    |> subject(
      if is_invite, do: "You've been invited to Reactive Proxy", else: "Reset your password"
    )
    |> html_body(body(token: token, is_invite: is_invite))
    |> Mailer.deliver!()
  end

  defp email_sender do
    config = Application.get_env(:reactive_proxy, :email_sender, [])
    name = Keyword.get(config, :name, "Reactive Proxy")
    address = Keyword.get(config, :address, "noreply@example.com")
    {name, address}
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

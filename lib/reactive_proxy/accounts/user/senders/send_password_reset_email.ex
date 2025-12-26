defmodule ReactiveProxy.Accounts.User.Senders.SendPasswordResetEmail do
  @moduledoc """
  Sends a password reset email
  """

  use AshAuthentication.Sender
  use ReactiveProxyWeb, :verified_routes

  import Swoosh.Email

  alias ReactiveProxy.Mailer

  @impl true
  def send(user, token, _) do
    {sender_name, sender_address} = email_sender()

    new()
    |> from({sender_name, sender_address})
    |> to(to_string(user.email))
    |> subject("Reset your password")
    |> html_body(body(token: token))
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

    """
    <p>Click this link to reset your password:</p>
    <p><a href="#{url}">#{url}</a></p>
    """
  end
end

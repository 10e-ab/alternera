defmodule Alternera.Accounts.User.Senders.SendSignInLink do
  @moduledoc """
  Mails a guest a link that signs them in (the `:magic_link` strategy on
  `Alternera.Accounts.User`, plan 072 phase 9).

  Only a guest whose login signs in with a link is sent one
  (`Accounts.GuestLogins.link_allowed?/1`), as often as
  `Accounts.SignInThrottle.link_request/3` allows. Anyone
  else, an admin or an unknown address, is sent nothing, and the sign-in
  page says the same either way, so nobody can find out who has a login.
  """

  use AshAuthentication.Sender

  import Swoosh.Email

  require Logger

  alias Alternera.Accounts.GuestLogins
  alias Alternera.{Email, EndpointConfig, SystemSettings}

  @impl true
  def send(%{email: _} = user, token, _opts) do
    if GuestLogins.link_allowed?(user) do
      deliver(user, token)
    else
      Logger.info(
        "Sign-in link not sent to #{user.id}: not a guest who signs in with a link, or the licence or mail is off"
      )

      :ok
    end
  end

  # A request for an address nobody has comes with the address alone.
  def send(_identity, _token, _opts), do: :ok

  defp deliver(user, token) do
    settings = SystemSettings.email()
    {sender_name, sender_address} = Email.sender(settings)
    url = EndpointConfig.url(["sign-in", "link", token])

    mail =
      new()
      |> from({sender_name, sender_address})
      |> to(to_string(user.email))
      |> subject("Your link to sign in to Alternera")
      |> html_body("""
      <p>Here is your link to sign in:</p>
      <p><a href="#{url}" style="display:inline-block;padding:10px 20px;background-color:#2563eb;color:white;text-decoration:none;border-radius:5px">Sign in</a></p>
      <p style="color:#6b7280;font-size:13px">It works once, for 15 minutes, in this browser or another. If you did not ask for it, do nothing.</p>
      """)
      |> text_body("""
      Here is your link to sign in: #{url}

      It works once, for 15 minutes, in this browser or another. If you did not ask for it, do nothing.
      """)

    case Email.deliver(mail, settings) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error("Sign-in link to #{user.id} was not sent: #{inspect(error)}")
        :ok
    end
  end
end

defmodule ReactiveProxy.Accounts.User.Senders.SendNewUserConfirmationEmail do
  @moduledoc """
  Sends an email for a new user to confirm their email address.

  When email is disabled (`ReactiveProxy.SystemSettings.email_enabled?/0`
  false), this is a no-op: the user simply stays `confirmed_at: nil`
  indefinitely. That is safe because nothing on the sign-in path requires
  confirmation — `:sign_in_with_password` has no
  confirmation-required preparation — so an unconfirmed user can still sign
  in normally; only the "Confirmed"/"Pending" badge and the resend-
  confirmation affordance on the user detail page are affected.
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
        "New-user confirmation email skipped for #{user.id}: email is disabled for this installation"
      )

      :ok
    end
  end

  # A disabled installation may have no sender address configured at all —
  # `Swoosh.Email.from/2` rejects a nil address outright, so the email is
  # only built once we know we are actually going to try to send it.
  defp deliver(user, token) do
    {sender_name, sender_address} = Email.sender()

    email =
      new()
      |> from({sender_name, sender_address})
      |> to(to_string(user.email))
      |> subject("Confirm your email address")
      |> html_body(body(token: token))

    case Email.deliver(email) do
      {:ok, result} ->
        result

      {:error, reason} ->
        Logger.error(
          "Failed to send new-user confirmation email for #{user.id}: #{inspect(reason)}"
        )

        raise "Failed to send confirmation email: #{inspect(reason)}"
    end
  end

  defp body(params) do
    url = url(~p"/confirm_new_user/#{params[:token]}")

    """
    <p>Click this link to confirm your email:</p>
    <p><a href="#{url}">#{url}</a></p>
    """
  end
end

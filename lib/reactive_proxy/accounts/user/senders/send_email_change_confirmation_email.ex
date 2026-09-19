defmodule ReactiveProxy.Accounts.User.Senders.SendEmailChangeConfirmationEmail do
  @moduledoc """
  Sends a confirmation email for a self-service email change (`:change_email`
  on `ReactiveProxy.Accounts.User`).

  The `confirm_change` add-on has `inhibit_updates? true`: the new address is
  held in the confirmation token, not written to the `email` attribute, until
  the user follows this link. The confirmation therefore MUST go to the NEW
  address, not the stored one — mailing the old address would prove nothing
  about ownership of the new one. AshAuthentication hands the triggering
  changeset to the sender via `opts[:changeset]` (see
  `AshAuthentication.AddOn.Confirmation.ConfirmationHookChange`); the new
  address is read from there, not from `user.email`.
  """

  use AshAuthentication.Sender
  use ReactiveProxyWeb, :verified_routes

  import Swoosh.Email

  alias ReactiveProxy.Mailer

  require Logger

  @impl true
  def send(user, token, opts) do
    case Keyword.fetch(opts, :changeset) do
      {:ok, changeset} ->
        new_email = changeset |> Ash.Changeset.get_attribute(:email) |> to_string()
        {sender_name, sender_address} = email_sender()

        new()
        |> from({sender_name, sender_address})
        |> to(new_email)
        |> subject("Confirm your new email address")
        |> html_body(body(token: token))
        |> Mailer.deliver!()

      :error ->
        # No changeset means we cannot determine the new address at all —
        # sending to the OLD (stored) address would defeat the point of this
        # confirmation, so refuse to send rather than guess.
        Logger.error(
          "Email-change confirmation: no changeset in sender opts for user #{user.id} — cannot determine the new address, not sending"
        )

        :ok
    end
  end

  defp email_sender do
    config = Application.get_env(:reactive_proxy, :email_sender, [])
    name = Keyword.get(config, :name, "Reactive Proxy")
    address = Keyword.get(config, :address, "noreply@example.com")
    {name, address}
  end

  defp body(params) do
    url = url(~p"/confirm_change/#{params[:token]}")

    """
    <p>Click this link to confirm your new email address:</p>
    <p><a href="#{url}">#{url}</a></p>
    """
  end
end

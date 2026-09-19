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

  The address being REPLACED is also told, in a separate best-effort message,
  so that someone who has the account's password cannot move the login to an
  address they control without the real owner hearing about it. See
  `warn_previous_address/2` for why that send must never fail the
  confirmation.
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

        result =
          new()
          |> from({sender_name, sender_address})
          |> to(new_email)
          |> subject("Confirm your new email address")
          |> html_body(body(token: token))
          |> Mailer.deliver!()

        warn_previous_address(user, new_email)

        result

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

  # Tell the address being replaced that it is being replaced. :change_email
  # needs the account password, so this is not reachable with a stolen session
  # cookie — but it IS reachable by anyone who has the password (phishing,
  # credential stuffing, reuse from someone else's breach). Without this the
  # holder could move the login to an address they control and the real owner,
  # who still reads the old mailbox, would learn of it only when they could no
  # longer sign in. Sent at request time, not on confirmation, so the warning
  # arrives while the change can still be stopped.
  #
  # BEST EFFORT, deliberately: the commonest use of this feature is moving off
  # the seeded `admin@example.com`, which is nobody's mailbox, so this send is
  # expected to fail on exactly the installations that need the feature most.
  # It must never take the confirmation to the new address down with it — that
  # one is the critical path and has already been sent by the time we get here.
  defp warn_previous_address(user, new_email) do
    previous_email = to_string(user.email)

    if previous_email != "" and String.downcase(previous_email) != String.downcase(new_email) do
      {sender_name, sender_address} = email_sender()

      email =
        new()
        |> from({sender_name, sender_address})
        |> to(previous_email)
        |> subject("Your email address is being changed")
        |> html_body(previous_address_body(new_email))

      case Mailer.deliver(email) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "Email-change notice to the previous address failed for user #{user.id}: #{inspect(reason)}"
          )

          :ok
      end
    else
      :ok
    end
  rescue
    error ->
      Logger.warning(
        "Email-change notice to the previous address raised for user #{user.id}: #{inspect(error)}"
      )

      :ok
  end

  defp previous_address_body(new_email) do
    """
    <p>A request was made to change this account's email address to
    #{Phoenix.HTML.html_escape(new_email) |> Phoenix.HTML.safe_to_string()}.</p>
    <p>This address stays your login until the new one is confirmed from a
    link sent to it.</p>
    <p>If this was not you, someone knows your password: change it now, and
    tell an administrator.</p>
    """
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

defmodule Alternera.Accounts.User.Senders.SendEmailChangeConfirmationEmail do
  @moduledoc """
  Sends a confirmation email for a self-service email change (`:change_email`
  on `Alternera.Accounts.User`).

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
  `warn_previous_address/3` for why that send must never fail the
  confirmation.

  ## Email disabled

  When email is disabled (`Alternera.SystemSettings.email_enabled?/0`
  false) there is no way to click a confirmation link. `:change_email` then
  takes a super admin's change alone, and this sender
  applies the change immediately instead of mailing anything: it calls
  `AshAuthentication.AddOn.Confirmation.Actions.confirm/3` with the very
  token it was just handed, which performs the SAME update the confirmation
  link would have (it reads the pending `email` change back out of the
  token resource and applies it, exactly as `ConfirmChange.change/3` does
  for a real link click). No "warning to the old address" mail is sent
  either — there is nothing to send.

  This runs synchronously inside the OUTER `:change_email` changeset's
  `after_action` hook (`ConfirmationHookChange.maybe_perform_confirmation/4`),
  before that changeset's transaction commits, and the token-changes row this
  reads was inserted moments earlier in that same hook
  (`Confirmation.confirmation_token/4` → `Actions.store_changes/4`) — so the
  nested `Ash.update/2` this performs sees that row even though it has not
  committed yet, because it runs on the same connection inside the same
  transaction.

  IMPORTANT for callers of `:change_email`: `Ash.update(user, ..., action:
  :change_email, ...)` returns the user record as it stood BEFORE this
  confirmation — inhibit_updates? cleared `:email` from that changeset
  before it committed, so the returned struct always carries the OLD
  address, whether or not this sender just applied the new one. A caller
  that needs to know whether the address is already live (e.g. to display
  it) must reload the user after the call, not trust the returned struct.
  """

  use AshAuthentication.Sender

  import Swoosh.Email

  require Logger

  alias Alternera.Accounts.User
  alias Alternera.Email
  alias Alternera.EndpointConfig
  alias AshAuthentication.AddOn.Confirmation.Actions, as: ConfirmationActions
  alias AshAuthentication.Info, as: AuthInfo

  @impl true
  def send(user, token, opts) do
    # One settings read for the whole send, both mails included
    # (`SystemSettings.email/0` reads the row and decrypts its secrets on
    # every call).
    settings = Alternera.SystemSettings.email()

    if Alternera.SystemSettings.email_enabled?(settings) do
      mail_confirmation(user, token, opts, settings)
    else
      auto_confirm(user, token, opts)
    end
  end

  defp mail_confirmation(user, token, opts, settings) do
    case Keyword.fetch(opts, :changeset) do
      {:ok, changeset} ->
        new_email = changeset |> Ash.Changeset.get_attribute(:email) |> to_string()
        {sender_name, sender_address} = Email.sender(settings)

        email =
          new()
          |> from({sender_name, sender_address})
          |> to(new_email)
          |> subject("Confirm your new email address")
          |> html_body(body(token: token))

        result =
          Email.deliver!(email, "the email-change confirmation for user #{user.id}", settings)

        warn_previous_address(user, new_email, settings)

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

  # Applies the pending email change immediately instead of mailing a link
  # nobody could click. See the moduledoc's "Email disabled" section.
  defp auto_confirm(user, token, opts) do
    with {:ok, strategy} <- AuthInfo.strategy(User, :confirm_change),
         confirm_opts <- confirm_opts(opts),
         {:ok, confirmed} <-
           ConfirmationActions.confirm(strategy, %{"confirm" => token}, confirm_opts) do
      Logger.info(
        "Email disabled: applied email change for user #{user.id} immediately " <>
          "(new address #{inspect(to_string(confirmed.email))}) instead of mailing a confirmation link"
      )

      :ok
    else
      :error ->
        Logger.error(
          "Email disabled: could not find the :confirm_change authentication strategy for user #{user.id} — email change was NOT applied"
        )

        :ok

      {:error, reason} ->
        Logger.error(
          "Email disabled: failed to auto-apply the pending email change for user #{user.id}: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp confirm_opts(opts) do
    case Keyword.get(opts, :tenant) do
      nil -> []
      tenant -> [tenant: tenant]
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
  defp warn_previous_address(user, new_email, settings) do
    previous_email = to_string(user.email)

    if previous_email != "" and String.downcase(previous_email) != String.downcase(new_email) do
      {sender_name, sender_address} = Email.sender(settings)

      email =
        new()
        |> from({sender_name, sender_address})
        |> to(previous_email)
        |> subject("Your email address is being changed")
        |> html_body(previous_address_body(new_email))

      case Email.deliver(email, settings) do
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

  defp body(params) do
    url = EndpointConfig.url(["confirm_change", params[:token]])

    """
    <p>Click this link to confirm your new email address:</p>
    <p><a href="#{url}">#{url}</a></p>
    """
  end
end

defmodule AlterneraProxy.Accounts.Actions.GatedRequestPasswordReset do
  @moduledoc """
  Licensing gate around `AshAuthentication.Strategy.Password.RequestPasswordReset`.

  Free-mode (non-PRO) installations have no email-based password recovery —
  the only login is the `admin` username and recovery happens on the server
  console (`AlterneraProxy.Admin.reset_admin_password/0`, see
  `docs/FREE_MODE.md`). Without this gate the reset flow would mint an emailed
  token that signs the recipient in by email, bypassing the "admin is the only
  login" rule.

  Also ignored — same silent outcome — when email is disabled
  (`AlterneraProxy.SystemSettings.email_enabled?/0` false): minting a reset
  token nobody can retrieve (no email goes out, and there is no other way to
  present it to the requester) would be pointless, and refusing loudly would
  reveal whether the address exists.

  Also ignored when the address had a reset request inside the last
  `reset_cooldown_ms` (`AlterneraProxy.Accounts.SignInThrottle.reset_request/2`,
  60 s by default): the request is unauthenticated and mails the account, so
  without a limit anyone who knew an address could have the installation
  mail it as often as they liked.

  In every case the request succeeds silently — the same observable outcome
  the stock implementation gives for an unknown email, so the endpoint
  reveals nothing. A licensed installation with email enabled delegates to
  the stock implementation unchanged.
  """
  use Ash.Resource.Actions.Implementation

  require Logger

  alias AlterneraProxy.Accounts.SignInThrottle
  alias AshAuthentication.Strategy.Password.RequestPasswordReset

  @impl true
  def run(input, opts, context) do
    cond do
      not AlterneraProxy.Licensing.feature_enabled?(:multi_user) ->
        Logger.warning(
          "Free-mode: ignored password reset request (email-based reset is disabled; use the console reset command)"
        )

        :ok

      not AlterneraProxy.SystemSettings.email_enabled?() ->
        Logger.warning(
          "Email disabled: ignored password reset request (no way to deliver the reset link)"
        )

        :ok

      SignInThrottle.reset_request(requested_identity(input)) == :throttled ->
        Logger.warning(
          "Ignored a password reset request: the same address asked again inside the cooldown"
        )

        :ok

      true ->
        RequestPasswordReset.run(input, opts, context)
    end
  end

  defp requested_identity(input) do
    case Ash.ActionInput.get_argument(input, :email) do
      nil -> nil
      email -> to_string(email)
    end
  end
end

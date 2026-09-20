defmodule ReactiveProxy.Accounts.Actions.GatedRequestPasswordReset do
  @moduledoc """
  Licensing gate around `AshAuthentication.Strategy.Password.RequestPasswordReset`.

  Free-mode (non-PRO) installations have no email-based password recovery —
  the only login is the `admin` username and recovery happens on the server
  console (`ReactiveProxy.Admin.reset_admin_password/0`, see
  `docs/FREE_MODE.md`). Without this gate the reset flow would mint an emailed
  token that signs the recipient in by email, bypassing the "admin is the only
  login" rule.

  Also ignored — same silent outcome — when email is disabled
  (`ReactiveProxy.SystemSettings.email_enabled?/0` false): minting a reset
  token nobody can retrieve (no email goes out, and there is no other way to
  present it to the requester) would be pointless, and refusing loudly would
  reveal whether the address exists.

  In either case the request succeeds silently — the same observable outcome
  the stock implementation gives for an unknown email, so the endpoint
  reveals nothing. A licensed installation with email enabled delegates to
  the stock implementation unchanged.
  """
  use Ash.Resource.Actions.Implementation

  require Logger

  alias AshAuthentication.Strategy.Password.RequestPasswordReset

  @impl true
  def run(input, opts, context) do
    cond do
      not ReactiveProxy.Licensing.feature_enabled?(:multi_user) ->
        Logger.warning(
          "Free-mode: ignored password reset request (email-based reset is disabled; use the console reset command)"
        )

        :ok

      not ReactiveProxy.SystemSettings.email_enabled?() ->
        Logger.warning(
          "Email disabled: ignored password reset request (no way to deliver the reset link)"
        )

        :ok

      true ->
        RequestPasswordReset.run(input, opts, context)
    end
  end
end

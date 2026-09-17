defmodule ReactiveProxy.Accounts.Actions.GatedRequestPasswordReset do
  @moduledoc """
  Licensing gate around `AshAuthentication.Strategy.Password.RequestPasswordReset`.

  Free-mode (non-PRO) installations have no email-based password recovery —
  the only login is the `admin` username and recovery happens on the server
  console (`ReactiveProxy.Admin.reset_admin_password/0`, see
  `docs/FREE_MODE.md`). Without this gate the reset flow would mint an emailed
  token that signs the recipient in by email, bypassing the "admin is the only
  login" rule.

  In Free mode the request succeeds silently — the same observable outcome the
  stock implementation gives for an unknown email, so the endpoint reveals
  nothing. PRO installations delegate to the stock implementation unchanged.
  """
  use Ash.Resource.Actions.Implementation

  require Logger

  alias AshAuthentication.Strategy.Password.RequestPasswordReset

  @impl true
  def run(input, opts, context) do
    if ReactiveProxy.Licensing.feature_enabled?(:multi_user) do
      RequestPasswordReset.run(input, opts, context)
    else
      Logger.warning(
        "Free-mode: ignored password reset request (email-based reset is disabled; use the console reset command)"
      )

      :ok
    end
  end
end

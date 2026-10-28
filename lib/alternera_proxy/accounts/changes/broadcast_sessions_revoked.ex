defmodule AlterneraProxy.Accounts.Changes.BroadcastSessionsRevoked do
  @moduledoc """
  Tells a user's mounted LiveViews to die after a password change.

  The `log_out_everywhere` add-on revokes all stored tokens on password
  changes, which stops future requests and reconnects — but an
  already-connected LiveView keeps its `current_user` assigns until the
  socket happens to drop. `AlterneraProxyWeb.LiveUserAuth` subscribes
  connected LiveViews to `"user_status:<id>"` and force-redirects them to
  sign-in on this broadcast, mirroring what `LogOutEverywhereOnDisable`
  does for account disables.

  A broadcast failure is logged but never fails the action — the password
  HAS changed at that point, and the sessions are already token-revoked.
  """
  use Ash.Resource.Change

  require Logger

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, user ->
      broadcast_sessions_revoked(user)
      {:ok, user}
    end)
  end

  defp broadcast_sessions_revoked(user) do
    if Process.whereis(AlterneraProxy.PubSub) do
      case Phoenix.PubSub.broadcast(
             AlterneraProxy.PubSub,
             "user_status:#{user.id}",
             :sessions_revoked
           ) do
        :ok ->
          :ok

        {:error, error} ->
          Logger.error(
            "Failed to broadcast session revocation for user #{user.id}: #{inspect(error)}"
          )
      end
    else
      # Console contexts (mix alternera_proxy.reset_admin_password, releases'
      # eval) start only the repo — there are no connected LiveViews to kick
      # and the tokens are already revoked, so skipping is safe.
      Logger.warning(
        "PubSub not running; skipped session-revocation broadcast for user #{user.id}"
      )
    end
  rescue
    error ->
      Logger.error(
        "Failed to broadcast session revocation for user #{user.id}: #{inspect(error)}"
      )
  end

  @impl true
  def atomic(_changeset, _opts, _context) do
    {:not_atomic, "broadcasts after the password change commits"}
  end
end

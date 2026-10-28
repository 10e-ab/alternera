defmodule AlterneraProxy.Accounts.Changes.LogOutEverywhereOnDisable do
  @moduledoc """
  Revokes all of a user's stored tokens when their account is disabled.

  Attached to `:update_admin_status`. Combined with
  `require_token_presence_for_authentication?` and the
  `RejectDisabledUsers` filter on `:get_by_subject`, this makes disabling
  take effect on the user's next request AND guarantees that tokens issued
  before the disable can never be used again — even if the account is later
  re-enabled, old sessions stay dead and the user must sign in afresh.

  Also broadcasts `:user_disabled` on the `"user_status:<id>"` PubSub topic:
  already-connected LiveViews never re-run the session lookup, so
  `AlterneraProxyWeb.LiveUserAuth` subscribes and force-redirects them to the
  sign-in page immediately instead of waiting for a socket reconnect.

  Mirrors `AshAuthentication.AddOn.LogOutEverywhere.OnPasswordChange`, which
  does the same on password changes.
  """
  use Ash.Resource.Change

  require Logger

  @impl true
  def change(changeset, _opts, context) do
    if Ash.Changeset.changing_attribute?(changeset, :disabled) &&
         Ash.Changeset.get_attribute(changeset, :disabled) == true do
      Ash.Changeset.after_action(changeset, fn changeset, user ->
        strategy = AshAuthentication.Info.strategy!(changeset.resource, :log_out_everywhere)

        case AshAuthentication.Strategy.action(
               strategy,
               :log_out_everywhere,
               %{user: user},
               Ash.Context.to_opts(context)
             ) do
          :ok ->
            # Token revocation only bites on the next request; connected
            # LiveViews must be told to die now (LiveUserAuth subscribes).
            case Phoenix.PubSub.broadcast(
                   AlterneraProxy.PubSub,
                   "user_status:#{user.id}",
                   :user_disabled
                 ) do
              :ok ->
                :ok

              {:error, error} ->
                Logger.error("Failed to broadcast disable for user #{user.id}: #{inspect(error)}")
            end

            {:ok, user}

          {:error, error} ->
            Logger.error(
              "Failed to revoke tokens while disabling user #{user.id}: #{inspect(error)}"
            )

            {:error, error}
        end
      end)
    else
      changeset
    end
  end

  @impl true
  def atomic(_changeset, _opts, _context) do
    # In an atomic update the new `disabled` value lives in atomic
    # expressions, not attribute changes, so the transition check in
    # `change/2` would evaluate false and silently skip the revocation.
    # Refuse atomic execution instead — Ash falls back to the non-atomic
    # path (update_admin_status already sets require_atomic? false).
    {:not_atomic, "revoking tokens on disable requires inspecting the attribute transition"}
  end
end

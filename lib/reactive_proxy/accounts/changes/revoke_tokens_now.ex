defmodule ReactiveProxy.Accounts.Changes.RevokeTokensNow do
  @moduledoc """
  Unconditionally revokes the record's stored tokens via the
  `log_out_everywhere` strategy, in an `after_action` hook.

  This calls `AshAuthentication.Strategy.action/4` directly — the same call
  `AshAuthentication.AddOn.LogOutEverywhere.OnPasswordChange` and
  `ReactiveProxy.Accounts.Changes.LogOutEverywhereOnDisable` make — rather
  than relying on the `log_out_everywhere` add-on's own
  `apply_on_password_change?` automatic attachment
  (`on: [:update], where: [Changing(hashed_password_field, touching?: true)]`,
  added globally by its transformer to every `:update` action that changes
  the password). That automatic attachment did not fire in practice for
  `ReactiveProxy.Accounts.User`'s `:admin_set_password` OR its existing
  `:change_password` (verified directly: a token minted before a
  `:change_password` call still re-verified successfully with
  `AshAuthentication.Jwt.verify/2` afterward, where the same check on a
  token revoked by calling `log_out_everywhere` directly correctly returns
  `:error`) — almost certainly an ordering issue, since that global change
  is a RESOURCE-level entity and may run before the action's own
  `HashPasswordChange`, so its `where` clause's `Changing/2` check would see
  no password change yet. This is a pre-existing gap affecting more than
  just this new action; flagged separately rather than fixed resource-wide
  here. Use this change explicitly on any action where revocation is
  actually required, rather than trusting `apply_on_password_change?` alone.

  A revocation failure FAILS the action (unlike
  `ReactiveProxy.Accounts.Changes.BroadcastSessionsRevoked`, which is
  best-effort): the whole point of calling this is closing off access, so a
  silent failure here would be a false sense of security.
  """
  use Ash.Resource.Change

  require Logger

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.after_action(changeset, fn _changeset, user ->
      strategy = AshAuthentication.Info.strategy!(changeset.resource, :log_out_everywhere)

      case AshAuthentication.Strategy.action(
             strategy,
             :log_out_everywhere,
             %{user: user},
             Ash.Context.to_opts(context)
           ) do
        :ok ->
          {:ok, user}

        {:error, error} ->
          Logger.error(
            "[RevokeTokensNow] failed to revoke tokens for user #{user.id}: #{inspect(error)}"
          )

          {:error, error}
      end
    end)
  end

  @impl true
  def atomic(_changeset, _opts, _context) do
    {:not_atomic, "revokes tokens after commit, in an after_action hook"}
  end
end

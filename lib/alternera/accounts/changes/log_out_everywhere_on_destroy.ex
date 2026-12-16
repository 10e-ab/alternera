defmodule Alternera.Accounts.Changes.LogOutEverywhereOnDestroy do
  @moduledoc """
  Ends a deleted user's sessions: revokes their stored tokens and tells
  their connected LiveViews.

  Every other way of taking access away (disable, password change,
  membership and role changes) reaches the user's already-mounted
  LiveViews over `"user_status:<id>"`. Deleting did not: a mounted LiveView
  never re-runs the session lookup, so it kept the `current_user` struct it
  mounted with, `is_super_admin` included, which `Policies.SuperAdminCheck`
  reads from the actor, and its PubSub and StreamBuffer subscriptions, until
  the socket happened to reconnect. A deleted super admin's open admin page
  could still create users. The memberships go by the database's cascade,
  not through `UserTenantMembership`'s destroy, so `BroadcastAccessChanged`
  never ran either.

  Tokens are revoked in an `after_action`, inside the transaction, as
  `LogOutEverywhereOnDisable` does; a failure fails the delete. The
  `:user_disabled` broadcast, which `AlterneraWeb.LiveUserAuth` and
  `AlterneraWeb.WorkbenchLive` answer by redirecting to the sign-in page,
  goes out in an `after_transaction` once the delete has committed, so a
  delete that is rolled back (a paper-trail row still referring to the user,
  say) leaves the user's pages alone.
  """

  use Ash.Resource.Change

  require Logger

  @impl true
  def change(changeset, _opts, context) do
    changeset
    |> Ash.Changeset.after_action(fn changeset, user ->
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
            "Failed to revoke tokens while deleting user #{user.id}: #{inspect(error)}"
          )

          {:error, error}
      end
    end)
    |> Ash.Changeset.after_transaction(fn
      changeset, {:ok, _user} = result ->
        broadcast(changeset.data.id)
        result

      _changeset, result ->
        result
    end)
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  defp broadcast(user_id) do
    case Phoenix.PubSub.broadcast(Alternera.PubSub, "user_status:#{user_id}", :user_disabled) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Failed to broadcast the deletion of user #{user_id}: #{inspect(error)}")
    end
  end
end

defmodule AlterneraProxy.Accounts.Changes.CascadeTenantDeletion do
  @moduledoc """
  The cascade half of tenant deletion (see `AlterneraProxy.Accounts.TenantDeletion`).

    * `before_transaction`: flush the recording buffers so nothing still in
      flight lands after the purge. Deliberately OUTSIDE the transaction —
      each buffer's flush drains every tenant's rows through its own
      `TrafficRepo` connection under a 30s call timeout, and holding the
      destroy transaction (and its row locks) open for that is both useless
      and harmful. Equally deliberately it is GATED on the blocker check
      (`flush_buffers_if_deletable/2`): the authoritative check runs later,
      inside the transaction, so an ungated flush here would drain all four
      buffers for every destroy that is about to be refused. Rows that still
      arrive afterwards are swept from the global default partitions by
      `PartitionMaintenanceWorker`.
    * `before_action` (inside the transaction): remember the proxy-user ids
      (the FK cascade deletes the rows), and purge every row that neither a
      cascade nor a blocker covers. The blocker check itself runs as
      `TenantDeletable`'s own before_action hook, registered first, so it
      still guards the purge from inside the transaction.
    * The tenant row delete then fires the DB cascades.
    * `after_transaction` on success: drop the tenant's partitions, remove
      its files, evict caches, cancel pending jobs. Partition DDL is done
      AFTER commit on purpose — inside the transaction every `DROP` would
      hold ACCESS EXCLUSIVE on all twelve global traffic parents until commit
      (and risk `max_locks_per_transaction`); a failed post-commit drop only
      leaves an orphan partition that `Partition.Manager.drop_tenant_partitions/1`
      can remove by hand.
  """
  use Ash.Resource.Change

  alias AlterneraProxy.Accounts.TenantDeletion
  alias Ash.Error.Changes.InvalidChanges

  @impl true
  def change(changeset, _opts, context) do
    actor = context.actor

    changeset
    |> Ash.Changeset.before_transaction(fn changeset ->
      TenantDeletion.flush_buffers_if_deletable(changeset.data, actor)
      changeset
    end)
    |> Ash.Changeset.before_action(fn changeset ->
      tenant = changeset.data
      proxy_user_ids = TenantDeletion.proxy_user_ids(tenant.id)

      case TenantDeletion.purge_rows(tenant.id) do
        {:ok, purged} ->
          Ash.Changeset.put_context(changeset, :tenant_deletion, %{
            proxy_user_ids: proxy_user_ids,
            purged: purged
          })

        {:error, {table, reason}} ->
          # An error (never a raise): an exception here would propagate out of
          # `Ash.destroy/2` instead of being returned to the caller.
          Ash.Changeset.add_error(
            changeset,
            InvalidChanges.exception(
              message:
                "could not purge #{table} for this tenant (#{inspect(reason)}); nothing was deleted"
            )
          )
      end
    end)
    |> Ash.Changeset.after_transaction(fn changeset, result ->
      case result do
        {:ok, _} = ok ->
          info = Map.get(changeset.context, :tenant_deletion, %{})
          TenantDeletion.finalize(changeset.data.id, info, actor)
          ok

        other ->
          other
      end
    end)
  end
end

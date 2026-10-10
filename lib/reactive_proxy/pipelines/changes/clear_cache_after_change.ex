defmodule ReactiveProxy.Pipelines.Changes.ClearCacheAfterChange do
  @moduledoc """
  Clears the pipeline cache for a tenant after any pipeline change.
  This ensures that updates to pipelines take effect immediately.

  Runs in an `after_transaction` hook (not `after_action`) so the post-write
  side effect — a `PubSub` broadcast — happens *after* the write commits.
  Broadcasting inside the transaction risks a subscriber (or a concurrent
  reader) acting on the change before it is durable. This mirrors the
  `after_transaction` cache-invalidation pattern in
  `ReactiveProxy.Testing.Test`. The callback still runs before the Ash action
  returns, so callers observe the cleared cache immediately.
  """

  use Ash.Resource.Change
  require Logger

  alias ReactiveProxy.Pipelines
  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, record} = result ->
        clear_cache(changeset, record)
        result

      _changeset, {:error, _error} = result ->
        result
    end)
  end

  defp clear_cache(changeset, record) do
    tenant_id = record.tenant_id

    if tenant_id do
      Logger.info(
        "Clearing pipeline cache for tenant #{tenant_id} after #{changeset.action.name} (pipeline: #{record.name})"
      )

      event_type =
        case changeset.action.name do
          :destroy -> :pipelines_deleted
          _ -> :pipeline_changed
        end

      # The other nodes' caches first, so they are told whatever the local
      # clear below does: `Pipelines.Engine` on every node receives this and
      # clears its own cache, except on the node named here, which does it
      # itself next.
      Phoenix.PubSub.broadcast(
        ReactiveProxy.PubSub,
        "pipelines:changes",
        {event_type, tenant_id, node()}
      )

      # This node's cache, synchronously, so the caller observes the cleared
      # cache when the action returns. One clear: it used to run three
      # times per write (here, through an engine cast and again when the
      # engine received the broadcast above), each a scan of the whole
      # `:pipelines_cache` table under its write lock.
      try do
        Pipelines.Cache.clear(tenant_id, event_type)
      rescue
        ArgumentError ->
          # The table does not exist (a write before the application started
          # the cache); nothing to clear.
          Logger.debug("ETS table not found, skipping ETS cache clear")
          :ok
      end

      # The tenant's own topic carries the same event for the pipelines page. A
      # page subscribed to the global topic above received every write of every
      # tenant only to discard it, so a 1,000-pipeline import in one tenant reached
      # every open pipelines page in the installation 1,000 times.
      Phoenix.PubSub.broadcast(
        ReactiveProxy.PubSub,
        "pipelines:#{tenant_id}",
        {event_type, tenant_id}
      )
    end
  end
end

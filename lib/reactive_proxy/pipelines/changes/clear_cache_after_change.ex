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

      # Broadcast the change via PubSub for cache invalidation
      event_type =
        case changeset.action.name do
          :destroy -> :pipelines_deleted
          _ -> :pipeline_changed
        end

      Phoenix.PubSub.broadcast(
        ReactiveProxy.PubSub,
        "pipelines:changes",
        {event_type, tenant_id}
      )

      # The tenant's own topic carries the same event for the pipelines page. A
      # page subscribed to the global topic above received every write of every
      # tenant only to discard it, so a 1,000-pipeline import in one tenant reached
      # every open pipelines page in the installation 1,000 times.
      Phoenix.PubSub.broadcast(
        ReactiveProxy.PubSub,
        "pipelines:#{tenant_id}",
        {event_type, tenant_id}
      )

      # Clear the cache for this specific tenant
      # The Pipelines.Engine will handle this via the PubSub message,
      # but we also call it directly for backward compatibility
      Pipelines.Engine.clear_cache(tenant_id)

      # Also clear from the ETS cache if it exists
      # Clear all cache key formats used by Pipelines.Engine and Cache module
      try do
        :ets.delete(:pipelines_cache, {tenant_id, :pipelines})
        :ets.delete(:pipelines_cache, tenant_id)

        # Clear host pipelines cache entries for this tenant
        # Uses select_delete to clear all {tenant_id, :host_has_pipelines, host} keys
        match_spec = [
          {{{:"$1", :host_has_pipelines, :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
        ]

        :ets.select_delete(:pipelines_cache, match_spec)

        Logger.debug("Cleared ETS cache for tenant #{tenant_id}")
      rescue
        ArgumentError ->
          Logger.debug("ETS table not found, skipping ETS cache clear")
          # Table might not exist
          :ok
      end
    end
  end
end

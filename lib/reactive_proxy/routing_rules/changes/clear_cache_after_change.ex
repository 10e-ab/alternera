defmodule ReactiveProxy.RoutingRules.Changes.ClearCacheAfterChange do
  @moduledoc """
  Clears the routing rule cache for a tenant after any routing rule change.
  This ensures that updates to routing rules take effect immediately.

  Runs in an `after_transaction` hook (not `after_action`) so the post-write
  side effects — a `PubSub` broadcast and a `TenantFlags.refresh_for_tenant/1`
  recompute — happen *after* the write commits. Broadcasting or recomputing
  inside the transaction risks a subscriber (or a concurrent reader) acting on
  the change before it is durable, and refreshing flags mid-transaction reads
  uncommitted data. This mirrors the `after_transaction` cache-invalidation
  pattern in `ReactiveProxy.Testing.Test`. The callback still runs before the
  Ash action returns, so callers observe the cleared cache immediately.
  """

  use Ash.Resource.Change
  require Logger

  alias ReactiveProxy.Proxy.RoutingRuleEngine
  alias ReactiveProxy.Settings.TenantFlags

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
        "Clearing routing rule cache for tenant #{tenant_id} after #{changeset.action.name} (rule: #{record.name})"
      )

      # Broadcast the change via PubSub for cache invalidation
      event_type =
        case changeset.action.name do
          :destroy -> :rules_deleted
          _ -> :rule_changed
        end

      Phoenix.PubSub.broadcast(
        ReactiveProxy.PubSub,
        "routing_rules:changes",
        {event_type, tenant_id}
      )

      # The tenant's own topic carries the same event for the rules page. A
      # page subscribed to the global topic above received every write of every
      # tenant only to discard it, so a 1,000-rule import in one tenant reached
      # every open rules page in the installation 1,000 times.
      Phoenix.PubSub.broadcast(
        ReactiveProxy.PubSub,
        "routing_rules:#{tenant_id}",
        {event_type, tenant_id}
      )

      # Clear the cache for this specific tenant
      # The RoutingRuleEngine will handle this via the PubSub message,
      # but we also call it directly for backward compatibility
      RoutingRuleEngine.clear_cache(tenant_id)

      # Recompute body_inspection_required so PathSelector routes the
      # next request for this tenant correctly. Without this, adding a
      # body-inspecting rule wouldn't enable inspection buffering until
      # the next explicit `compile_rules` action.
      case TenantFlags.refresh_for_tenant(tenant_id) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "[TenantFlags] refresh failed after rule change for #{tenant_id}: #{inspect(reason)}"
          )
      end

      # Also clear from the ETS cache if it exists
      # Clear all cache key formats used by RoutingRuleEngine and Cache module
      try do
        :ets.delete(:routing_rules_cache, {tenant_id, :rules})
        :ets.delete(:routing_rules_cache, tenant_id)

        # Clear host rules cache entries for this tenant
        # Uses select_delete to clear all {tenant_id, :host_has_rules, host} keys
        match_spec = [
          {{{:"$1", :host_has_rules, :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
        ]

        :ets.select_delete(:routing_rules_cache, match_spec)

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

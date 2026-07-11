defmodule ReactiveProxy.RoutingRules.Cache do
  @moduledoc """
  ETS-based caching for routing rules.

  Provides high-performance caching of enabled routing rules per tenant,
  reducing database queries during request processing.
  """

  require Logger

  # ETS table for caching rules per tenant
  @rules_cache_table :routing_rules_cache

  @doc """
  Starts the ETS cache for routing rules.
  """
  def start do
    case :ets.whereis(@rules_cache_table) do
      :undefined ->
        :ets.new(@rules_cache_table, [:set, :public, :named_table, {:read_concurrency, true}])

      _ ->
        :ok
    end
  end

  @doc """
  Clears the rules cache for a specific tenant or all tenants.
  """
  def clear(tenant_id \\ :all) do
    case tenant_id do
      :all ->
        :ets.delete_all_objects(@rules_cache_table)

      tenant_id when is_binary(tenant_id) ->
        :ets.delete(@rules_cache_table, tenant_id)
    end

    :ok
  end

  @doc """
  Caches routing rules for a tenant.
  """
  def put(tenant_id, rules) do
    :ets.insert(@rules_cache_table, {tenant_id, rules, DateTime.utc_now()})
    :ok
  end

  @doc """
  Gets cached routing rules for a tenant.

  Returns `{:ok, rules}` if found, `:miss` if not cached.
  """
  def get(tenant_id) do
    case :ets.lookup(@rules_cache_table, tenant_id) do
      [{^tenant_id, rules, _cached_at}] ->
        {:ok, rules}

      [] ->
        :miss
    end
  end

  @doc """
  Gets cached rules or fetches and caches them using the provided function.

  `fetch_fn` must return `{:ok, rules}` (cached) or `{:error, reason}` (NOT
  cached — the call returns `[]` for this request and the next request retries
  the fetch, so a transient failure is never remembered as "tenant has no rules").
  """
  def get_or_fetch(tenant_id, fetch_fn, opts \\ []) do
    force_refresh = Keyword.get(opts, :force_refresh, false)

    if force_refresh do
      fetch_and_cache(tenant_id, fetch_fn)
    else
      case get(tenant_id) do
        {:ok, rules} -> rules
        :miss -> fetch_and_cache(tenant_id, fetch_fn)
      end
    end
  end

  defp fetch_and_cache(tenant_id, fetch_fn) do
    case fetch_fn.() do
      {:ok, rules} ->
        cached_at = System.system_time(:millisecond)
        :ets.insert(@rules_cache_table, {tenant_id, rules, cached_at})
        rules

      # Fetch failed (logged by the fetch_fn, which has the error context).
      {:error, _reason} ->
        []
    end
  end
end

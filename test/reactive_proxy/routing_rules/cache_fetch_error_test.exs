defmodule ReactiveProxy.RoutingRules.CacheFetchErrorTest do
  @moduledoc """
  A failed rules fetch must never be cached: caching `[]` on a transient DB
  error would make the tenant's rules silently stop applying until the cache
  is invalidated (audit 2026-07-10, routing_rules.ex:227).
  """

  # Uses unique tenant ids against the shared named ETS table, so async is safe.
  use ExUnit.Case, async: true

  alias ReactiveProxy.RoutingRules.Cache

  setup do
    Cache.start()
    {:ok, tenant_id: Ecto.UUID.generate()}
  end

  test "get_or_fetch does not cache a failed fetch and retries next call", %{
    tenant_id: tenant_id
  } do
    assert Cache.get_or_fetch(tenant_id, fn -> {:error, :db_down} end) == []

    # The failure was not cached — the tenant is still a miss...
    assert Cache.get(tenant_id) == :miss

    # ...so the next call re-runs the fetch and caches its success.
    assert Cache.get_or_fetch(tenant_id, fn -> {:ok, [:rule]} end) == [:rule]
    assert Cache.get(tenant_id) == {:ok, [:rule]}
  end

  test "get_or_fetch caches a successful fetch and skips refetching", %{tenant_id: tenant_id} do
    assert Cache.get_or_fetch(tenant_id, fn -> {:ok, [:rule]} end) == [:rule]

    # Cached: the fetch_fn must not run again (an error here would return []).
    assert Cache.get_or_fetch(tenant_id, fn -> {:error, :must_not_run} end) == [:rule]
  end

  test "force_refresh with a failing fetch does not clobber semantics into a cached failure",
       %{tenant_id: tenant_id} do
    assert Cache.get_or_fetch(tenant_id, fn -> {:ok, [:rule]} end) == [:rule]
    assert Cache.get_or_fetch(tenant_id, fn -> {:error, :db_down} end, force_refresh: true) == []

    # The failed refresh left no (empty) cache entry behind.
    refute Cache.get(tenant_id) == {:ok, []}
  end
end

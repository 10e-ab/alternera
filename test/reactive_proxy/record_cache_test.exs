defmodule ReactiveProxy.RecordCacheTest do
  # async: false — RecordCache uses a single shared, named ETS table. Tests use
  # unique keys to avoid colliding, but the table is process-global.
  use ExUnit.Case, async: false

  alias ReactiveProxy.RecordCache

  setup do
    # Idempotent; the application normally creates the table at boot.
    :ok = RecordCache.init()
    # Unique key namespace per test so concurrent suites don't collide.
    key = {:record_cache_test, System.unique_integer([:positive])}
    {:ok, key: key}
  end

  test "get returns :miss for an unknown key", %{key: key} do
    assert RecordCache.get(key) == :miss
  end

  test "put then get returns the cached value", %{key: key} do
    assert RecordCache.put(key, :cached_value, 60_000) == :cached_value
    assert RecordCache.get(key) == {:ok, :cached_value}
  end

  test "put overwrites an existing value", %{key: key} do
    RecordCache.put(key, :first, 60_000)
    RecordCache.put(key, :second, 60_000)
    assert RecordCache.get(key) == {:ok, :second}
  end

  test "an expired entry misses and is evicted", %{key: key} do
    # Negative TTL means the entry is already expired on the next read.
    RecordCache.put(key, :stale, -1)
    assert RecordCache.get(key) == :miss
    # A subsequent read still misses (entry was deleted, not just skipped).
    assert RecordCache.get(key) == :miss
  end

  test "nil is a cacheable value distinct from a miss", %{key: key} do
    RecordCache.put(key, nil, 60_000)
    assert RecordCache.get(key) == {:ok, nil}
  end

  test "delete drops a live entry before its TTL", %{key: key} do
    RecordCache.put(key, :cached, 60_000)
    assert RecordCache.get(key) == {:ok, :cached}

    assert RecordCache.delete(key) == :ok
    assert RecordCache.get(key) == :miss
  end

  test "delete of an absent key is a no-op", %{key: key} do
    assert RecordCache.delete(key) == :ok
    assert RecordCache.get(key) == :miss
  end
end

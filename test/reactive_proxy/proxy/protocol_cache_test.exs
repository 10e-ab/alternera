defmodule ReactiveProxy.Proxy.ProtocolCacheTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.ProtocolCache

  setup do
    # Clear cache before each test
    ProtocolCache.clear_cache()
    :ok
  end

  describe "get_protocol/3" do
    test "returns :http1 for HTTP scheme" do
      assert ProtocolCache.get_protocol(:http, "example.com", 80) == :http1
    end

    test "returns :http2 optimistically for HTTPS cache miss" do
      # No cache entry exists — should optimistically return :http2
      assert ProtocolCache.get_protocol(:https, "new-host.example.com", 443) == :http2
    end

    test "returns cached protocol on subsequent calls" do
      # Prime the cache via store_protocol
      ProtocolCache.store_protocol(
        "default",
        :https,
        "cached.example.com",
        443,
        :http1,
        :detected
      )

      stats_before = ProtocolCache.get_stats()
      assert ProtocolCache.get_protocol(:https, "cached.example.com", 443) == :http1
      stats_after = ProtocolCache.get_stats()
      assert stats_after.hits > stats_before.hits
    end

    test "respects blacklist" do
      # Blacklist a host first (before any detection)
      ProtocolCache.blacklist_http2("default", :https, "blacklisted.example.test", 443)

      # Should return :http1 for blacklisted host
      assert ProtocolCache.get_protocol(:https, "blacklisted.example.test", 443) == :http1

      # Check stats show blacklist
      stats = ProtocolCache.get_stats()
      assert stats.blacklists > 0
    end
  end

  describe "store_protocol/6" do
    test "stores protocol in cache for future lookups" do
      ProtocolCache.store_protocol("default", :https, "store-test.com", 443, :http2, :detected)
      assert ProtocolCache.get_protocol(:https, "store-test.com", 443) == :http2
    end

    test "overwrites existing cache entry" do
      ProtocolCache.store_protocol(
        "default",
        :https,
        "overwrite-test.com",
        443,
        :http2,
        :detected
      )

      ProtocolCache.store_protocol(
        "default",
        :https,
        "overwrite-test.com",
        443,
        :http1,
        :detected
      )

      assert ProtocolCache.get_protocol(:https, "overwrite-test.com", 443) == :http1
    end
  end

  describe "blacklist_http2/4" do
    test "forces HTTP/1.1 for blacklisted host" do
      # Blacklist the host
      ProtocolCache.blacklist_http2("default", :https, "test.example.com", 443)

      # Protocol should be :http1
      assert ProtocolCache.get_protocol(:https, "test.example.com", 443) == :http1
    end
  end

  describe "clear_cache" do
    test "clears all cache entries when no args" do
      # Add entries directly to ETS (avoids network calls) — using the new 4-tuple key shape.
      now = System.monotonic_time(:millisecond)
      expires = now + 86_400_000

      :ets.insert(
        :http_protocol_cache,
        {{"default", "test1.com", 443, :https}, {:http2, now, expires, :detected}}
      )

      :ets.insert(
        :http_protocol_cache,
        {{"default", "test2.com", 443, :https}, {:http2, now, expires, :detected}}
      )

      stats_before = ProtocolCache.get_stats()
      assert stats_before.cache_entries > 0

      # Clear all
      ProtocolCache.clear_cache()

      stats_after = ProtocolCache.get_stats()
      assert stats_after.cache_entries == 0
    end

    test "clears specific entry" do
      # Add entries directly to ETS (avoids network calls).
      now = System.monotonic_time(:millisecond)
      expires = now + 86_400_000

      :ets.insert(
        :http_protocol_cache,
        {{"default", "keep.com", 443, :https}, {:http2, now, expires, :detected}}
      )

      :ets.insert(
        :http_protocol_cache,
        {{"default", "remove.com", 443, :https}, {:http2, now, expires, :detected}}
      )

      # Clear specific entry
      ProtocolCache.clear_cache("default", :https, "remove.com", 443)

      # First should still be cached (hits counter increases)
      stats_before = ProtocolCache.get_stats()
      ProtocolCache.get_protocol(:https, "keep.com", 443)
      stats_after = ProtocolCache.get_stats()
      assert stats_after.hits > stats_before.hits

      # Second was cleared - verify it's gone from cache
      assert :ets.lookup(:http_protocol_cache, {"default", "remove.com", 443, :https}) == []
    end
  end

  describe "get_stats/0" do
    test "returns correct statistics" do
      stats = ProtocolCache.get_stats()

      assert is_map(stats)
      assert Map.has_key?(stats, :hits)
      assert Map.has_key?(stats, :blacklists)
      assert Map.has_key?(stats, :cache_entries)

      # All should be non-negative
      assert stats.hits >= 0
      assert stats.blacklists >= 0
      assert stats.cache_entries >= 0
    end
  end

  # Feature 024 T003 — Tenant-keyed cache per FR-009.
  # ETS key changes from {host, port} to {tenant_id, host, port, scheme}.
  # T006 lands the implementation; until then these tests FAIL by design.
  describe "tenant-keyed cache (FR-009)" do
    test "get_protocol looks up via {tenant_id, host, port, scheme} key" do
      now = System.monotonic_time(:millisecond)
      expires = now + 86_400_000

      :ets.insert(
        :http_protocol_cache,
        {{"tenant-A", "tk-lookup.test", 443, :https}, {:http1, now, expires, :detected}}
      )

      assert ProtocolCache.get_protocol(:https, "tk-lookup.test", 443, "tenant-A") == :http1
    end

    test "cross-tenant isolation: tenant A entry does not influence tenant B lookup" do
      now = System.monotonic_time(:millisecond)
      expires = now + 86_400_000

      :ets.insert(
        :http_protocol_cache,
        {{"tenant-A", "tk-iso.test", 443, :https}, {:http1, now, expires, :detected}}
      )

      # Tenant B has no entry — should still hit the cold-miss optimistic :http2,
      # NOT inherit tenant A's :http1.
      assert ProtocolCache.get_protocol(:https, "tk-iso.test", 443, "tenant-B") == :http2
    end

    test "legacy {host, port} two-tuple entries are ignored (FR-009 migration)" do
      now = System.monotonic_time(:millisecond)
      expires = now + 86_400_000

      # Pre-024 key shape — should be silently ignored under the new lookup.
      :ets.insert(
        :http_protocol_cache,
        {{"tk-legacy.test", 443}, {:http1, now, expires, :detected}}
      )

      # No 4-tuple entry exists → cold-miss optimistic :http2.
      assert ProtocolCache.get_protocol(:https, "tk-legacy.test", 443, "any-tenant") == :http2
    end

    test "store_protocol writes a 4-tuple key with tenant + scheme" do
      # Signature settled by T006: store_protocol(tenant_id, scheme, host, port, protocol, source)
      ProtocolCache.store_protocol("tenant-W", :https, "tk-store.test", 443, :http1, :detected)

      assert [
               {{"tenant-W", "tk-store.test", 443, :https}, {:http1, _, _, :detected}}
             ] =
               :ets.lookup(
                 :http_protocol_cache,
                 {"tenant-W", "tk-store.test", 443, :https}
               )
    end

    test "scheme distinguishes entries for same (tenant, host, port)" do
      # Same host:port reachable via :http and :https — entries must not collide.
      now = System.monotonic_time(:millisecond)
      expires = now + 86_400_000

      :ets.insert(
        :http_protocol_cache,
        {{"tenant-S", "tk-scheme.test", 8080, :http}, {:http1, now, expires, :detected}}
      )

      :ets.insert(
        :http_protocol_cache,
        {{"tenant-S", "tk-scheme.test", 8080, :https}, {:http2, now, expires, :detected}}
      )

      assert ProtocolCache.get_protocol(:http, "tk-scheme.test", 8080, "tenant-S") == :http1
      assert ProtocolCache.get_protocol(:https, "tk-scheme.test", 8080, "tenant-S") == :http2
    end
  end
end

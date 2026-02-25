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
      ProtocolCache.store_protocol("cached.example.com", 443, :http1, :detected)

      stats_before = ProtocolCache.get_stats()
      assert ProtocolCache.get_protocol(:https, "cached.example.com", 443) == :http1
      stats_after = ProtocolCache.get_stats()
      assert stats_after.hits > stats_before.hits
    end

    test "respects blacklist" do
      # Blacklist a host first (before any detection)
      ProtocolCache.blacklist_http2("blacklisted.example.test", 443)

      # Should return :http1 for blacklisted host
      assert ProtocolCache.get_protocol(:https, "blacklisted.example.test", 443) == :http1

      # Check stats show blacklist
      stats = ProtocolCache.get_stats()
      assert stats.blacklists > 0
    end
  end

  describe "store_protocol/4" do
    test "stores protocol in cache for future lookups" do
      ProtocolCache.store_protocol("store-test.com", 443, :http2, :detected)
      assert ProtocolCache.get_protocol(:https, "store-test.com", 443) == :http2
    end

    test "overwrites existing cache entry" do
      ProtocolCache.store_protocol("overwrite-test.com", 443, :http2, :detected)
      ProtocolCache.store_protocol("overwrite-test.com", 443, :http1, :detected)
      assert ProtocolCache.get_protocol(:https, "overwrite-test.com", 443) == :http1
    end
  end

  describe "blacklist_http2/2" do
    test "forces HTTP/1.1 for blacklisted host" do
      # Blacklist the host
      ProtocolCache.blacklist_http2("test.example.com", 443)

      # Protocol should be :http1
      assert ProtocolCache.get_protocol(:https, "test.example.com", 443) == :http1
    end
  end

  describe "clear_cache/2" do
    test "clears all cache entries when no args" do
      # Add entries directly to ETS (avoids network calls)
      now = System.monotonic_time(:millisecond)
      expires = now + 86_400_000
      :ets.insert(:http_protocol_cache, {{"test1.com", 443}, {:http2, now, expires, :detected}})
      :ets.insert(:http_protocol_cache, {{"test2.com", 443}, {:http2, now, expires, :detected}})

      stats_before = ProtocolCache.get_stats()
      assert stats_before.cache_entries > 0

      # Clear all
      ProtocolCache.clear_cache()

      stats_after = ProtocolCache.get_stats()
      assert stats_after.cache_entries == 0
    end

    test "clears specific host entry" do
      # Add entries directly to ETS (avoids network calls)
      now = System.monotonic_time(:millisecond)
      expires = now + 86_400_000
      :ets.insert(:http_protocol_cache, {{"keep.com", 443}, {:http2, now, expires, :detected}})
      :ets.insert(:http_protocol_cache, {{"remove.com", 443}, {:http2, now, expires, :detected}})

      # Clear specific host
      ProtocolCache.clear_cache("remove.com", 443)

      # First should still be cached (hits counter increases)
      stats_before = ProtocolCache.get_stats()
      ProtocolCache.get_protocol(:https, "keep.com", 443)
      stats_after = ProtocolCache.get_stats()
      assert stats_after.hits > stats_before.hits

      # Second was cleared - verify it's gone from cache
      assert :ets.lookup(:http_protocol_cache, {"remove.com", 443}) == []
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
end

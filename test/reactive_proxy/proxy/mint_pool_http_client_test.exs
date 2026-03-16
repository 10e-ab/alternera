defmodule ReactiveProxy.Proxy.MintPoolHttpClientTest do
  # async: false — two reasons make parallel execution unsafe:
  # 1. All tests share the fixed module-level @test_tenant_id "test-tenant-mint-pool".
  #    The "removes all pools for a tenant" test calls MintPoolHttpClient.remove_pools/1 with
  #    this tenant ID, which deletes ALL pools for that tenant — it would silently corrupt any
  #    concurrently running test that created pools under the same tenant ID.
  # 2. Tests make real outgoing TCP/TLS connections to httpbin.org and example.com; running
  #    multiple concurrent tests against the same external host is flaky by nature.
  # To make this async-safe, each test would need a unique tenant ID (e.g. via make_ref()) and
  # the tests would need cleanup in on_exit to remove that test's pools after the test finishes.
  use ExUnit.Case, async: false

  # These tests make real network calls to httpbin.org
  @moduletag :network

  alias ReactiveProxy.Proxy.MintPoolHttpClient

  @test_tenant_id "test-tenant-mint-pool"

  describe "request/5" do
    test "creates per-host pools for different hosts" do
      # Make requests to different hosts
      {:ok, _response1} =
        MintPoolHttpClient.request(
          :get,
          "https://httpbin.org/get",
          [],
          nil,
          tenant_id: @test_tenant_id,
          timeout: 10_000
        )

      {:ok, _response2} =
        MintPoolHttpClient.request(
          :get,
          "https://example.com",
          [],
          nil,
          tenant_id: @test_tenant_id,
          timeout: 10_000
        )

      # Check that separate pools were created for each host
      pools =
        :ets.tab2list(:mint_tenant_pool_registry)
        |> Enum.filter(fn
          # HTTP/2 pools have 5-tuple keys
          {{@test_tenant_id, _host, _port, :http2, _index}, _} -> true
          # HTTP/1 pools have 4-tuple keys
          {{@test_tenant_id, _host, _port, _protocol}, _} -> true
          _ -> false
        end)

      # Should have at least 2 pools (one for each host)
      assert length(pools) >= 2

      # Verify different hosts in pools
      hosts =
        Enum.map(pools, fn
          {{_, host, _, :http2, _}, _} -> host
          {{_, host, _, _}, _} -> host
        end)
        |> Enum.uniq()

      assert "httpbin.org" in hosts
      assert "example.com" in hosts
    end

    test "uses correct protocol for HTTP vs HTTPS" do
      # HTTP request
      {:ok, http_response} =
        MintPoolHttpClient.request(
          :get,
          "http://httpbin.org/get",
          [],
          nil,
          tenant_id: @test_tenant_id,
          timeout: 10_000
        )

      assert http_response.private[:protocol_version] == "HTTP/1.1"

      # HTTPS request (might be HTTP/2)
      {:ok, https_response} =
        MintPoolHttpClient.request(
          :get,
          "https://httpbin.org/get",
          [],
          nil,
          tenant_id: @test_tenant_id,
          timeout: 10_000
        )

      assert https_response.private[:protocol_version] in ["HTTP/1.1", "HTTP/2"]
    end

    test "respects protocol_preference option" do
      # Force HTTP/1.1
      {:ok, response} =
        MintPoolHttpClient.request(
          :get,
          "https://httpbin.org/get",
          [],
          nil,
          tenant_id: @test_tenant_id,
          protocol_preference: :http1,
          timeout: 10_000
        )

      assert response.private[:protocol_version] == "HTTP/1.1"
    end

    test "isolates pools by tenant" do
      tenant1 = "tenant-1"
      tenant2 = "tenant-2"

      # Make requests from different tenants
      {:ok, _} =
        MintPoolHttpClient.request(
          :get,
          "https://httpbin.org/get",
          [],
          nil,
          tenant_id: tenant1,
          timeout: 10_000
        )

      {:ok, _} =
        MintPoolHttpClient.request(
          :get,
          "https://httpbin.org/get",
          [],
          nil,
          tenant_id: tenant2,
          timeout: 10_000
        )

      # Check that separate pools exist for each tenant
      pools =
        :ets.tab2list(:mint_tenant_pool_registry)
        |> Enum.filter(fn
          # HTTP/2 pools have 5-tuple keys
          {{tenant_id, "httpbin.org", _, :http2, _}, _} when tenant_id in [tenant1, tenant2] ->
            true

          # HTTP/1 pools have 4-tuple keys
          {{tenant_id, "httpbin.org", _, _}, _} when tenant_id in [tenant1, tenant2] ->
            true

          _ ->
            false
        end)

      # Should have pools for both tenants
      tenant_ids =
        Enum.map(pools, fn
          {{tenant_id, _, _, :http2, _}, _} -> tenant_id
          {{tenant_id, _, _, _}, _} -> tenant_id
        end)
        |> Enum.uniq()

      assert tenant1 in tenant_ids
      assert tenant2 in tenant_ids
    end
  end

  describe "remove_pools/1" do
    test "removes all pools for a tenant" do
      # Create some pools
      {:ok, _} =
        MintPoolHttpClient.request(
          :get,
          "https://httpbin.org/get",
          [],
          nil,
          tenant_id: @test_tenant_id,
          timeout: 10_000
        )

      {:ok, _} =
        MintPoolHttpClient.request(
          :get,
          "https://example.com",
          [],
          nil,
          tenant_id: @test_tenant_id,
          timeout: 10_000
        )

      # Verify pools exist
      pools_before =
        :ets.tab2list(:mint_tenant_pool_registry)
        |> Enum.filter(fn
          # HTTP/2 pools have 5-tuple keys
          {{@test_tenant_id, _, _, :http2, _}, _} -> true
          # HTTP/1 pools have 4-tuple keys
          {{@test_tenant_id, _, _, _}, _} -> true
          _ -> false
        end)

      assert pools_before != []

      # Remove pools
      MintPoolHttpClient.remove_pools(@test_tenant_id)

      # Verify pools are gone
      pools_after =
        :ets.tab2list(:mint_tenant_pool_registry)
        |> Enum.filter(fn
          # HTTP/2 pools have 5-tuple keys
          {{@test_tenant_id, _, _, :http2, _}, _} -> true
          # HTTP/1 pools have 4-tuple keys
          {{@test_tenant_id, _, _, _}, _} -> true
          _ -> false
        end)

      assert pools_after == []
    end
  end

  describe "get_stats/0" do
    test "returns pool statistics" do
      # Create a pool
      {:ok, _} =
        MintPoolHttpClient.request(
          :get,
          "https://httpbin.org/get",
          [],
          nil,
          tenant_id: @test_tenant_id,
          timeout: 10_000
        )

      stats = MintPoolHttpClient.get_stats()

      assert is_map(stats)
      assert Map.has_key?(stats, :pool_count)
      assert Map.has_key?(stats, :pools)
      assert stats.pool_count >= 1
      assert is_list(stats.pools)
    end
  end
end

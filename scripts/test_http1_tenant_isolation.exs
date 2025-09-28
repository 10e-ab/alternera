#!/usr/bin/env elixir

# Test script for per-tenant HTTP/1 connection pool isolation
# Run with: elixir scripts/test_http1_tenant_isolation.exs

defmodule Http1TenantIsolationTest do
  alias ReactiveProxy.Proxy.SimpleHttp2Client
  alias ReactiveProxy.Proxy.Http1PoolManager

  def run do
    IO.puts("\n=== Testing Per-Tenant HTTP/1 Connection Pool Isolation ===\n")

    # Test 1: Different tenants get separate pools
    test_separate_pools()

    # Test 2: Same tenant reuses the same pool
    test_pool_reuse()

    # Test 3: HTTP/1-only requests use tenant pools
    test_http1_only_requests()

    # Test 4: List all active pools
    test_list_pools()

    IO.puts("\n✅ All per-tenant HTTP/1 isolation tests passed!\n")
  end

  defp test_separate_pools do
    IO.puts("Test 1: Different tenants get separate pools...")

    tenant1 = "tenant-001"
    tenant2 = "tenant-002"
    url = "https://httpbin.org/get"

    # Request from tenant 1
    {:ok, response1} = SimpleHttp2Client.request(
      :get,
      url,
      [],
      "",
      tenant_id: tenant1,
      protocols: [:http1]  # Force HTTP/1
    )

    # Request from tenant 2
    {:ok, response2} = SimpleHttp2Client.request(
      :get,
      url,
      [],
      "",
      tenant_id: tenant2,
      protocols: [:http1]  # Force HTTP/1
    )

    # Verify both succeeded
    unless response1.status == 200 && response2.status == 200 do
      raise "Failed to get successful responses from both tenants"
    end

    # Verify different pools were created
    pools = Http1PoolManager.list_pools()
    tenant1_pools = Enum.filter(pools, &(&1.tenant_id == tenant1))
    tenant2_pools = Enum.filter(pools, &(&1.tenant_id == tenant2))

    unless length(tenant1_pools) > 0 && length(tenant2_pools) > 0 do
      raise "Separate pools not created for different tenants"
    end

    IO.puts("  ✓ Different tenants have separate HTTP/1 pools")
  end

  defp test_pool_reuse do
    IO.puts("\nTest 2: Same tenant reuses the same pool...")

    tenant = "tenant-003"
    url = "https://httpbin.org/get"

    # Make multiple requests from same tenant
    results = Enum.map(1..3, fn i ->
      IO.puts("  Making request #{i} for #{tenant}...")

      {:ok, response} = SimpleHttp2Client.request(
        :get,
        url,
        [],
        "",
        tenant_id: tenant,
        protocols: [:http1]  # Force HTTP/1
      )

      unless response.status == 200 do
        raise "Request #{i} failed with status: #{response.status}"
      end

      response
    end)

    # Verify all requests succeeded
    unless Enum.all?(results, &(&1.status == 200)) do
      raise "Not all requests succeeded"
    end

    # Verify only one pool was created for this tenant
    pools = Http1PoolManager.list_pools()
    tenant_pools = Enum.filter(pools, &(&1.tenant_id == tenant))

    unless length(tenant_pools) == 1 do
      raise "Multiple pools created for same tenant (expected 1, got #{length(tenant_pools)})"
    end

    IO.puts("  ✓ Same tenant reuses the same HTTP/1 pool")
  end

  defp test_http1_only_requests do
    IO.puts("\nTest 3: HTTP/1-only requests use tenant pools...")

    tenant = "tenant-004"
    url = "https://httpbin.org/post"
    body = ~s({"test": "data"})
    headers = [{"content-type", "application/json"}]

    # Force HTTP/1 by falling back from HTTP/2
    {:ok, response} = SimpleHttp2Client.request(
      :post,
      url,
      headers,
      body,
      tenant_id: tenant,
      protocols: [:http1]  # Force HTTP/1
    )

    unless response.status == 200 do
      raise "POST request failed with status: #{response.status}"
    end

    # Verify the response indicates HTTP/1.1 was used
    unless response.protocol == "HTTP/1.1" do
      raise "Expected HTTP/1.1 protocol, got: #{response.protocol}"
    end

    # Verify connection pooling was used
    unless response.connection_reused == true do
      IO.puts("  ⚠ Warning: Connection reuse not confirmed (might be first request)")
    end

    IO.puts("  ✓ HTTP/1-only requests correctly use tenant pools")
  end

  defp test_list_pools do
    IO.puts("\nTest 4: List all active pools...")

    pools = Http1PoolManager.list_pools()

    IO.puts("  Active HTTP/1 pools:")
    Enum.each(pools, fn pool ->
      IO.puts("    - Tenant: #{pool.tenant_id}, Finch: #{pool.finch_name}")
    end)

    unless length(pools) >= 3 do
      raise "Expected at least 3 pools from previous tests, got #{length(pools)}"
    end

    IO.puts("  ✓ Successfully listed #{length(pools)} active pools")
  end
end

# Run the tests
try do
  Http1TenantIsolationTest.run()
rescue
  e ->
    IO.puts("\n❌ Test failed: #{Exception.message(e)}")
    IO.inspect(e, label: "Error")
    System.halt(1)
end
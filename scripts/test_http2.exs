#!/usr/bin/env elixir

# Test HTTP/2 support
#
# Usage: elixir scripts/test_http2.exs

defmodule Http2Test do
  @moduledoc """
  Test HTTP/2 connection reuse and multiplexing.
  """

  def run do
    IO.puts("\n=== HTTP/2 Connection Test ===\n")

    # Test URLs that support HTTP/2
    test_urls = [
      "https://http2.pro/api/v1",           # Known HTTP/2 test endpoint
      "https://www.google.com",              # Google supports HTTP/2
      "https://www.cloudflare.com",          # Cloudflare supports HTTP/2
      "https://httpbin.org/get"              # May or may not support HTTP/2
    ]

    # Test 1: Sequential requests to verify connection reuse
    IO.puts("Test 1: Sequential requests (connection reuse)")
    IO.puts("-" |> String.duplicate(40))

    for url <- test_urls do
      IO.puts("\nTesting: #{url}")

      # Make 3 requests to same host - should reuse connection
      for i <- 1..3 do
        start = System.monotonic_time(:millisecond)

        result = ReactiveProxy.Proxy.TenantPoolHttpClient.request(
          :get,
          url,
          [],
          "",
          [tenant_id: "test_tenant", timeout: 10_000]
        )

        duration = System.monotonic_time(:millisecond) - start

        case result do
          {:ok, response} ->
            protocol = get_in(response.private, [:protocol_version]) || "Unknown"
            reused = get_in(response.private, [:connection_reused]) || false
            multiplexed = get_in(response.private, [:multiplexed]) || false

            IO.puts("  Request #{i}: #{protocol} - #{duration}ms (reused: #{reused}, multiplexed: #{multiplexed})")

          {:error, reason} ->
            IO.puts("  Request #{i}: ERROR - #{inspect(reason)}")
        end
      end
    end

    # Test 2: Concurrent requests to test multiplexing
    IO.puts("\n\nTest 2: Concurrent requests (multiplexing)")
    IO.puts("-" |> String.duplicate(40))

    url = "https://http2.pro/api/v1"
    IO.puts("Testing concurrent requests to: #{url}")

    # Make 10 concurrent requests
    tasks = for i <- 1..10 do
      Task.async(fn ->
        start = System.monotonic_time(:millisecond)

        result = ReactiveProxy.Proxy.TenantPoolHttpClient.request(
          :get,
          url,
          [],
          "",
          [tenant_id: "test_tenant", timeout: 10_000]
        )

        duration = System.monotonic_time(:millisecond) - start
        {i, result, duration}
      end)
    end

    results = Task.await_many(tasks, 15_000)

    successful = Enum.filter(results, fn {_, result, _} ->
      match?({:ok, _}, result)
    end)

    IO.puts("Successful: #{length(successful)}/10")

    # Check if they were multiplexed
    protocols = Enum.map(successful, fn {i, {:ok, response}, duration} ->
      protocol = get_in(response.private, [:protocol_version]) || "Unknown"
      multiplexed = get_in(response.private, [:multiplexed]) || false
      IO.puts("  Request #{i}: #{protocol} - #{duration}ms (multiplexed: #{multiplexed})")
      protocol
    end)

    http2_count = Enum.count(protocols, &(&1 == "HTTP/2"))
    IO.puts("\nHTTP/2 requests: #{http2_count}/#{length(successful)}")

    # Test 3: Multi-tenant isolation
    IO.puts("\n\nTest 3: Multi-tenant isolation")
    IO.puts("-" |> String.duplicate(40))

    tenants = ["tenant_a", "tenant_b", "tenant_c"]
    url = "https://http2.pro/api/v1"

    for tenant <- tenants do
      IO.puts("\nTenant: #{tenant}")

      # Each tenant should get their own connection
      for i <- 1..2 do
        start = System.monotonic_time(:millisecond)

        result = ReactiveProxy.Proxy.TenantPoolHttpClient.request(
          :get,
          url,
          [],
          "",
          [tenant_id: tenant, timeout: 10_000]
        )

        duration = System.monotonic_time(:millisecond) - start

        case result do
          {:ok, response} ->
            protocol = get_in(response.private, [:protocol_version]) || "Unknown"
            IO.puts("  Request #{i}: #{protocol} - #{duration}ms")

          {:error, reason} ->
            IO.puts("  Request #{i}: ERROR - #{inspect(reason)}")
        end
      end
    end

    # Test 4: Get connection statistics
    IO.puts("\n\nTest 4: Connection Statistics")
    IO.puts("-" |> String.duplicate(40))

    if Code.ensure_loaded?(ReactiveProxy.Proxy.TenantHttp2Client) do
      stats = ReactiveProxy.Proxy.TenantHttp2Client.get_stats()
      IO.puts("HTTP/2 Connections: #{stats.total_connections}")

      Enum.each(stats.connections, fn conn ->
        IO.puts("\n  Tenant: #{conn.tenant_id}")
        IO.puts("  Host: #{conn.host}")
        IO.puts("  Stats: #{inspect(conn.stats)}")
      end)
    else
      IO.puts("TenantHttp2Client not available")
    end

    IO.puts("\n=== Test Complete ===")
  end
end

# Run the test
Http2Test.run()
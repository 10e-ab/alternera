#!/usr/bin/env elixir

# Test script for HTTP/2 connection reuse
# Verifies that connections are properly reused across multiple requests

defmodule Http2ConnectionReuseTest do
  require Logger

  @test_hosts [
    {"https://www.google.com", "/"},
    {"https://api.github.com", "/"},
    {"https://httpbin.org", "/status/200"}
  ]

  def run_tests do
    Logger.info("Starting HTTP/2 connection reuse tests...")

    # Test 1: Multiple requests to the same host should reuse connections
    test_connection_reuse()

    # Test 2: Different tenants should have separate connections
    test_tenant_isolation()

    # Test 3: Connection stats should show reuse
    test_connection_stats()

    Logger.info("HTTP/2 connection reuse tests completed!")
  end

  defp test_connection_reuse do
    Logger.info("\n=== Test 1: Connection Reuse ===")

    {url, path} = Enum.at(@test_hosts, 0)
    uri = URI.parse(url)

    # Make 5 requests to the same host
    results = Enum.map(1..5, fn i ->
      Logger.info("Request #{i} to #{uri.host}...")

      case ReactiveProxy.Proxy.SimpleHttp2Client.request(
        :get,
        "#{url}#{path}",
        [{"user-agent", "HTTP2-Test"}],
        nil,
        [tenant_id: "test-tenant", timeout: 10_000]
      ) do
        {:ok, response} ->
          Logger.info("  Status: #{response.status}, Protocol: #{response.protocol}, Reused: #{response[:connection_reused] || false}")
          response

        {:error, reason} ->
          Logger.error("  Failed: #{inspect(reason)}")
          nil
      end
    end)

    # Check that connections were reused (after the first request)
    reused_count = results
      |> Enum.filter(&(&1 && &1[:connection_reused] == true))
      |> Enum.count()

    Logger.info("Connection reuse summary: #{reused_count}/4 requests reused connections")

    if reused_count >= 3 do
      Logger.info("✓ Connection reuse test PASSED")
    else
      Logger.warning("✗ Connection reuse test FAILED - Expected at least 3 reused connections, got #{reused_count}")
    end
  end

  defp test_tenant_isolation do
    Logger.info("\n=== Test 2: Tenant Isolation ===")

    {url, path} = Enum.at(@test_hosts, 0)

    # Make requests from different tenants
    tenants = ["tenant-a", "tenant-b", "tenant-c"]

    Enum.each(tenants, fn tenant ->
      Logger.info("Request from #{tenant}...")

      case ReactiveProxy.Proxy.SimpleHttp2Client.request(
        :get,
        "#{url}#{path}",
        [{"user-agent", "Tenant-Test"}],
        nil,
        [tenant_id: tenant, timeout: 10_000]
      ) do
        {:ok, response} ->
          Logger.info("  Status: #{response.status}, Reused: #{response[:connection_reused] || false}")

        {:error, reason} ->
          Logger.error("  Failed: #{inspect(reason)}")
      end
    end)

    # Make another request from first tenant - should reuse
    Logger.info("Second request from tenant-a (should reuse)...")

    case ReactiveProxy.Proxy.SimpleHttp2Client.request(
      :get,
      "#{url}#{path}",
      [{"user-agent", "Tenant-Test"}],
      nil,
      [tenant_id: "tenant-a", timeout: 10_000]
    ) do
      {:ok, response} ->
        if response[:connection_reused] == true do
          Logger.info("✓ Tenant isolation test PASSED - Connection reused for same tenant")
        else
          Logger.warning("✗ Tenant isolation test FAILED - Connection not reused for same tenant")
        end

      {:error, _reason} ->
        Logger.error("✗ Tenant isolation test FAILED - Request failed")
    end
  end

  defp test_connection_stats do
    Logger.info("\n=== Test 3: Connection Statistics ===")

    # Get connection manager stats
    stats = ReactiveProxy.Proxy.Http2ConnectionManager.get_stats()

    Logger.info("Connection Manager Statistics:")
    Logger.info("  Connections created: #{stats.connections_created}")
    Logger.info("  Connections reused: #{stats.connections_reused}")
    Logger.info("  Connections closed: #{stats.connections_closed}")
    Logger.info("  Connections failed: #{stats.connections_failed}")

    if Map.has_key?(stats, :connections) do
      Logger.info("  Active connections: #{length(stats.connections)}")

      Enum.each(stats.connections, fn conn ->
        Logger.info("    - #{conn.tenant_id} -> #{conn.host}: #{conn.request_count} requests, open: #{conn.open}")
      end)
    end

    if stats.connections_reused > 0 do
      Logger.info("✓ Connection stats test PASSED - Connections were reused")
    else
      Logger.warning("✗ Connection stats test FAILED - No connections were reused")
    end
  end
end

# Wait a moment for application to fully start
Process.sleep(1000)

# Run the tests
Http2ConnectionReuseTest.run_tests()
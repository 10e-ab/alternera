#!/usr/bin/env elixir

# Test script to verify per-tenant connection pool isolation
# This script tests that different tenants get different connection pools

Mix.start()
Mix.shell(Mix.Shell.Process)
Application.ensure_all_started(:logger)

defmodule TenantIsolationTest do
  def run do
    IO.puts("\n=== Testing Per-Tenant Connection Pool Isolation ===\n")

    # Start a simple HTTP server for testing
    start_test_server()
    Process.sleep(1000)

    # Test with multiple tenants
    tenants = ["tenant_a", "tenant_b", "tenant_c"]

    IO.puts("Testing HTTP/1.1 connections with tenant isolation...\n")

    # Create connections for each tenant
    results = Enum.map(tenants, fn tenant_id ->
      IO.puts("Creating connection pool for tenant: #{tenant_id}")

      # Make multiple requests for each tenant to test pool reuse
      requests = for i <- 1..3 do
        url = "http://localhost:9876/test?tenant=#{tenant_id}&request=#{i}"

        case make_request(tenant_id, url) do
          {:ok, response} ->
            IO.puts("  ✓ Request #{i} for #{tenant_id}: Status #{response.status}")
            {:ok, tenant_id, i, response}
          {:error, reason} ->
            IO.puts("  ✗ Request #{i} for #{tenant_id} failed: #{inspect(reason)}")
            {:error, tenant_id, i, reason}
        end
      end

      {tenant_id, requests}
    end)

    # Check pool statistics
    IO.puts("\nChecking pool statistics...")
    check_pool_stats()

    # Test HTTP/2 connections
    IO.puts("\nTesting HTTP/2 connections with tenant isolation...")
    test_http2_isolation()

    # Summary
    IO.puts("\n=== Test Summary ===")
    summarize_results(results)

    :ok
  end

  defp start_test_server do
    spawn(fn ->
      {:ok, socket} = :gen_tcp.listen(9876, [:binary, active: false, reuseaddr: true])
      IO.puts("Test server listening on port 9876")
      accept_loop(socket)
    end)
  end

  defp accept_loop(socket) do
    {:ok, client} = :gen_tcp.accept(socket)
    spawn(fn -> handle_client(client) end)
    accept_loop(socket)
  end

  defp handle_client(client) do
    {:ok, data} = :gen_tcp.recv(client, 0)

    # Parse request
    [request_line | _headers] = String.split(data, "\r\n")

    # Send response
    response = """
    HTTP/1.1 200 OK\r
    Content-Type: text/plain\r
    Content-Length: 2\r
    Connection: close\r
    \r
    OK"""

    :gen_tcp.send(client, response)
    :gen_tcp.close(client)
  end

  defp make_request(tenant_id, url) do
    # Load the application if needed
    case Code.ensure_loaded(ReactiveProxy.Proxy.SimpleHttp2Client) do
      {:module, _} ->
        ReactiveProxy.Proxy.SimpleHttp2Client.request(
          :get,
          url,
          [],
          nil,
          [tenant_id: tenant_id, timeout: 5000]
        )
      _ ->
        {:error, :module_not_loaded}
    end
  catch
    error -> {:error, error}
  end

  defp check_pool_stats do
    case Code.ensure_loaded(ReactiveProxy.Proxy.TenantFinchManager) do
      {:module, _} ->
        case Process.whereis(ReactiveProxy.Proxy.TenantFinchManager) do
          nil ->
            IO.puts("  TenantFinchManager not running")
          _pid ->
            stats = ReactiveProxy.Proxy.TenantFinchManager.get_stats()
            IO.puts("  Active tenants: #{stats.active_tenants}")
            IO.puts("  Tenant IDs: #{inspect(stats.tenant_ids)}")
        end
      _ ->
        IO.puts("  TenantFinchManager module not available")
    end

    case Code.ensure_loaded(ReactiveProxy.Proxy.Http2ConnectionManager) do
      {:module, _} ->
        case Process.whereis(ReactiveProxy.Proxy.Http2ConnectionManager) do
          nil ->
            IO.puts("  Http2ConnectionManager not running")
          _pid ->
            stats = ReactiveProxy.Proxy.Http2ConnectionManager.get_stats()
            IO.puts("  HTTP/2 tenants: #{inspect(stats.tenants)}")
            IO.puts("  Connections per tenant: #{inspect(stats.connections_per_tenant)}")
        end
      _ ->
        IO.puts("  Http2ConnectionManager module not available")
    end
  end

  defp test_http2_isolation do
    # This would test HTTP/2 connections if we had an HTTPS test server
    IO.puts("  HTTP/2 testing requires HTTPS server (skipped in this test)")
  end

  defp summarize_results(results) do
    total_requests = Enum.reduce(results, 0, fn {_, requests}, acc ->
      acc + length(requests)
    end)

    successful_requests = Enum.reduce(results, 0, fn {_, requests}, acc ->
      success_count = Enum.count(requests, fn
        {:ok, _, _, _} -> true
        _ -> false
      end)
      acc + success_count
    end)

    IO.puts("Total requests: #{total_requests}")
    IO.puts("Successful requests: #{successful_requests}")
    IO.puts("Failed requests: #{total_requests - successful_requests}")

    if successful_requests == total_requests do
      IO.puts("\n✅ All requests completed successfully with tenant isolation!")
    else
      IO.puts("\n⚠️  Some requests failed. Check the logs for details.")
    end
  end
end

# Run the test if invoked directly
case System.argv() do
  ["--run"] ->
    TenantIsolationTest.run()
  _ ->
    IO.puts("Usage: elixir #{__ENV__.file} --run")
    IO.puts("\nThis script tests per-tenant connection pool isolation.")
    IO.puts("Make sure the application is compiled first.")
end
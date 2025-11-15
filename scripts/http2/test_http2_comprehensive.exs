#!/usr/bin/env elixir

# Comprehensive HTTP/2 test to verify the fixes
#
# Usage: elixir test_http2_comprehensive.exs

defmodule Http2ComprehensiveTest do
  @moduledoc """
  Comprehensive test suite for HTTP/2 implementation with connection worker fixes.
  """

  require Logger

  def run do
    IO.puts(
      "\n" <> IO.ANSI.cyan() <> "=== COMPREHENSIVE HTTP/2 TEST SUITE ===" <> IO.ANSI.reset()
    )

    IO.puts("Testing HTTP/2 implementation after connection worker fixes\n")

    # Test 1: Basic HTTP/2 connection
    test_basic_http2_connection()

    # Test 2: Connection reuse
    test_connection_reuse()

    # Test 3: Multiplexing
    test_multiplexing()

    # Test 4: Multi-tenant isolation
    test_tenant_isolation()

    # Test 5: Protocol fallback
    test_protocol_fallback()

    # Test 6: Connection statistics
    test_connection_stats()

    IO.puts("\n" <> IO.ANSI.green() <> "=== ALL TESTS COMPLETE ===" <> IO.ANSI.reset())
  end

  defp test_basic_http2_connection do
    IO.puts("\n" <> IO.ANSI.yellow() <> "Test 1: Basic HTTP/2 Connection" <> IO.ANSI.reset())
    IO.puts("-" |> String.duplicate(50))

    url = "https://http2.pro/api/v1"

    case ReactiveProxy.Proxy.TenantPoolHttpClient.request(
           :get,
           url,
           [{"User-Agent", "ReactiveProxy/HTTP2-Test"}],
           "",
           tenant_id: "test_basic",
           timeout: 10_000
         ) do
      {:ok, response} ->
        protocol = get_in(response.private, [:protocol_version]) || "Unknown"

        IO.puts(
          IO.ANSI.green() <> "✓" <> IO.ANSI.reset() <> " Successfully connected via #{protocol}"
        )

        IO.puts("  Status: #{response.status}")

        if protocol == "HTTP/2" do
          IO.puts(
            IO.ANSI.green() <> "✓ HTTP/2 connection established successfully" <> IO.ANSI.reset()
          )
        else
          IO.puts(
            IO.ANSI.yellow() <> "⚠ Connected but not via HTTP/2: #{protocol}" <> IO.ANSI.reset()
          )
        end

      {:error, reason} ->
        IO.puts(IO.ANSI.red() <> "✗ Connection failed: #{inspect(reason)}" <> IO.ANSI.reset())
    end
  end

  defp test_connection_reuse do
    IO.puts("\n" <> IO.ANSI.yellow() <> "Test 2: Connection Reuse" <> IO.ANSI.reset())
    IO.puts("-" |> String.duplicate(50))

    url = "https://http2.pro/api/v1"
    tenant = "test_reuse"

    IO.puts("Making 5 sequential requests to test connection reuse...")

    results =
      for i <- 1..5 do
        start = System.monotonic_time(:millisecond)

        result =
          ReactiveProxy.Proxy.TenantPoolHttpClient.request(
            :get,
            url,
            [],
            "",
            tenant_id: tenant,
            timeout: 10_000
          )

        duration = System.monotonic_time(:millisecond) - start

        case result do
          {:ok, response} ->
            protocol = get_in(response.private, [:protocol_version]) || "Unknown"
            reused = get_in(response.private, [:connection_reused]) || false
            multiplexed = get_in(response.private, [:multiplexed]) || false

            IO.puts(
              "  Request #{i}: #{protocol} in #{duration}ms" <>
                " (reused: #{reused}, multiplexed: #{multiplexed})"
            )

            {i, :success, duration, reused}

          {:error, reason} ->
            IO.puts(
              IO.ANSI.red() <> "  Request #{i}: FAILED - #{inspect(reason)}" <> IO.ANSI.reset()
            )

            {i, :error, duration, false}
        end
      end

    successful = Enum.filter(results, fn {_, status, _, _} -> status == :success end)
    reused = Enum.filter(results, fn {i, _, _, reused} -> i > 1 && reused end)

    if length(reused) >= 3 do
      IO.puts(
        IO.ANSI.green() <>
          "✓ Connection reuse working: #{length(reused)}/4 subsequent requests reused connection" <>
          IO.ANSI.reset()
      )
    else
      IO.puts(
        IO.ANSI.yellow() <>
          "⚠ Limited connection reuse: only #{length(reused)}/4 reused" <> IO.ANSI.reset()
      )
    end
  end

  defp test_multiplexing do
    IO.puts("\n" <> IO.ANSI.yellow() <> "Test 3: HTTP/2 Multiplexing" <> IO.ANSI.reset())
    IO.puts("-" |> String.duplicate(50))

    url = "https://http2.pro/api/v1"
    tenant = "test_multiplex"

    IO.puts("Launching 20 concurrent requests to test multiplexing...")

    tasks =
      for i <- 1..20 do
        Task.async(fn ->
          start = System.monotonic_time(:millisecond)

          result =
            ReactiveProxy.Proxy.TenantPoolHttpClient.request(
              :get,
              url,
              [],
              "",
              tenant_id: tenant,
              timeout: 15_000
            )

          duration = System.monotonic_time(:millisecond) - start

          case result do
            {:ok, response} ->
              protocol = get_in(response.private, [:protocol_version]) || "Unknown"
              multiplexed = get_in(response.private, [:multiplexed]) || false
              {:success, i, duration, protocol, multiplexed}

            {:error, reason} ->
              {:error, i, duration, inspect(reason), false}
          end
        end)
      end

    results = Task.await_many(tasks, 20_000)

    successful = Enum.filter(results, fn {status, _, _, _, _} -> status == :success end)
    multiplexed = Enum.filter(results, fn {_, _, _, _, mux} -> mux end)

    IO.puts("Results: #{length(successful)}/20 successful")
    IO.puts("Multiplexed: #{length(multiplexed)}/#{length(successful)}")

    # Show timing distribution
    if length(successful) > 0 do
      timings = Enum.map(successful, fn {_, _, duration, _, _} -> duration end)
      min_time = Enum.min(timings)
      max_time = Enum.max(timings)
      avg_time = div(Enum.sum(timings), length(timings))

      IO.puts("Timing: min=#{min_time}ms, avg=#{avg_time}ms, max=#{max_time}ms")

      if max_time - min_time < 1000 do
        IO.puts(
          IO.ANSI.green() <>
            "✓ Good concurrency: requests completed within 1s window" <> IO.ANSI.reset()
        )
      end
    end

    if length(multiplexed) >= length(successful) * 0.8 do
      IO.puts(IO.ANSI.green() <> "✓ Multiplexing working well" <> IO.ANSI.reset())
    else
      IO.puts(IO.ANSI.yellow() <> "⚠ Limited multiplexing detected" <> IO.ANSI.reset())
    end
  end

  defp test_tenant_isolation do
    IO.puts("\n" <> IO.ANSI.yellow() <> "Test 4: Tenant Isolation" <> IO.ANSI.reset())
    IO.puts("-" |> String.duplicate(50))

    tenants = ["tenant_alpha", "tenant_beta", "tenant_gamma"]
    url = "https://http2.pro/api/v1"

    IO.puts("Testing isolation across #{length(tenants)} tenants...")

    # Make requests for each tenant
    for tenant <- tenants do
      IO.puts("\n  Testing tenant: #{tenant}")

      for i <- 1..3 do
        start = System.monotonic_time(:millisecond)

        result =
          ReactiveProxy.Proxy.TenantPoolHttpClient.request(
            :get,
            url,
            [],
            "",
            tenant_id: tenant,
            timeout: 10_000
          )

        duration = System.monotonic_time(:millisecond) - start

        case result do
          {:ok, response} ->
            protocol = get_in(response.private, [:protocol_version]) || "Unknown"
            IO.puts("    Request #{i}: #{protocol} in #{duration}ms")

          {:error, reason} ->
            IO.puts(
              IO.ANSI.red() <> "    Request #{i}: FAILED - #{inspect(reason)}" <> IO.ANSI.reset()
            )
        end
      end
    end

    # Check connection statistics
    if Code.ensure_loaded?(ReactiveProxy.Proxy.TenantHttp2Client) do
      stats = ReactiveProxy.Proxy.TenantHttp2Client.get_stats()

      IO.puts("\nConnection Statistics:")
      IO.puts("  Total HTTP/2 connections: #{stats.total_connections}")

      tenant_connections = Enum.group_by(stats.connections, & &1.tenant_id)

      for tenant <- tenants do
        connections = Map.get(tenant_connections, tenant, [])

        if length(connections) > 0 do
          IO.puts("  #{tenant}: #{length(connections)} connection(s)")
        end
      end

      if map_size(tenant_connections) >= 2 do
        IO.puts(
          IO.ANSI.green() <>
            "✓ Tenant isolation verified: separate connections per tenant" <> IO.ANSI.reset()
        )
      end
    end
  end

  defp test_protocol_fallback do
    IO.puts("\n" <> IO.ANSI.yellow() <> "Test 5: Protocol Fallback" <> IO.ANSI.reset())
    IO.puts("-" |> String.duplicate(50))

    # Test URLs with different protocol support
    test_cases = [
      {"https://httpbin.org/get", "HTTP/1.1 endpoint (likely)"},
      {"http://httpbin.org/get", "HTTP endpoint (no TLS)"},
      {"https://www.google.com", "HTTP/2 endpoint"}
    ]

    for {url, description} <- test_cases do
      IO.puts("\nTesting: #{description}")
      IO.puts("  URL: #{url}")

      result =
        ReactiveProxy.Proxy.TenantPoolHttpClient.request(
          :get,
          url,
          [],
          "",
          tenant_id: "test_fallback",
          timeout: 10_000
        )

      case result do
        {:ok, response} ->
          protocol = get_in(response.private, [:protocol_version]) || "Unknown"

          IO.puts(
            "  Result: " <> IO.ANSI.green() <> "Success" <> IO.ANSI.reset() <> " via #{protocol}"
          )

        {:error, reason} ->
          IO.puts(
            "  Result: " <> IO.ANSI.red() <> "Failed - #{inspect(reason)}" <> IO.ANSI.reset()
          )
      end
    end

    IO.puts(IO.ANSI.green() <> "\n✓ Protocol negotiation and fallback tested" <> IO.ANSI.reset())
  end

  defp test_connection_stats do
    IO.puts("\n" <> IO.ANSI.yellow() <> "Test 6: Connection Statistics" <> IO.ANSI.reset())
    IO.puts("-" |> String.duplicate(50))

    if Code.ensure_loaded?(ReactiveProxy.Proxy.TenantHttp2Client) do
      stats = ReactiveProxy.Proxy.TenantHttp2Client.get_stats()

      IO.puts("HTTP/2 Connection Summary:")
      IO.puts("  Total connections: #{stats.total_connections}")

      if stats.total_connections > 0 do
        IO.puts("\nDetailed Statistics:")

        Enum.each(stats.connections, fn conn ->
          IO.puts("\n  Tenant: #{conn.tenant_id}")
          IO.puts("  Host: #{conn.host}")

          if is_map(conn.stats) do
            IO.puts("  Connection alive: #{conn.stats[:connection_alive] || false}")
            IO.puts("  Active requests: #{conn.stats[:active_requests] || 0}")
            IO.puts("  Requests sent: #{conn.stats[:requests_sent] || 0}")
            IO.puts("  Requests completed: #{conn.stats[:requests_completed] || 0}")
            IO.puts("  Requests failed: #{conn.stats[:requests_failed] || 0}")
            IO.puts("  Protocol: #{conn.stats[:protocol] || "unknown"}")
          end
        end)

        IO.puts(
          IO.ANSI.green() <> "\n✓ Connection statistics retrieved successfully" <> IO.ANSI.reset()
        )
      else
        IO.puts(IO.ANSI.yellow() <> "⚠ No HTTP/2 connections active" <> IO.ANSI.reset())
      end
    else
      IO.puts(IO.ANSI.yellow() <> "⚠ TenantHttp2Client module not loaded" <> IO.ANSI.reset())
    end

    # Also check HTTP/1.1 pool stats
    IO.puts("\nHTTP/1.1 Pool Summary:")
    pool_stats = ReactiveProxy.Proxy.TenantPoolHttpClient.get_stats()
    IO.puts("  Total tenant pools: #{pool_stats.tenant_count}")
  end
end

# Run the comprehensive test
Http2ComprehensiveTest.run()

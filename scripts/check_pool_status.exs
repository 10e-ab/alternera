#!/usr/bin/env elixir

# Script to check connection pool sizes and status
# Run with: elixir scripts/check_pool_status.exs

defmodule PoolStatus do
  def check_all do
    IO.puts("\n=== Connection Pool Status ===\n")

    check_tenant_finch_pools()
    IO.puts("")
    check_http2_connections()
    IO.puts("")
    check_default_finch_pool()
    IO.puts("")
    check_system_processes()
  end

  defp check_tenant_finch_pools do
    IO.puts("📊 Tenant-Specific HTTP/1.1 Pools (TenantFinchManager):")
    IO.puts("─" <> String.duplicate("─", 50))

    case Process.whereis(ReactiveProxy.Proxy.TenantFinchManager) do
      nil ->
        IO.puts("  ❌ TenantFinchManager is not running")

      pid ->
        stats = ReactiveProxy.Proxy.TenantFinchManager.get_stats()
        IO.puts("  ✅ TenantFinchManager is running (PID: #{inspect(pid)})")
        IO.puts("  • Active tenants: #{stats.active_tenants}")
        IO.puts("  • Pool size per tenant: 10 connections")
        IO.puts("  • Total potential connections: #{stats.active_tenants * 10}")

        if stats.active_tenants > 0 do
          IO.puts("  • Tenant IDs with active pools:")
          Enum.each(stats.tenant_ids, fn tenant_id ->
            IO.puts("    - #{tenant_id}")
          end)
        end
    end
  end

  defp check_http2_connections do
    IO.puts("📊 HTTP/2 Connections (Http2ConnectionManager):")
    IO.puts("─" <> String.duplicate("─", 50))

    case Process.whereis(ReactiveProxy.Proxy.Http2ConnectionManager) do
      nil ->
        IO.puts("  ❌ Http2ConnectionManager is not running")

      pid ->
        stats = ReactiveProxy.Proxy.Http2ConnectionManager.get_stats()
        IO.puts("  ✅ Http2ConnectionManager is running (PID: #{inspect(pid)})")
        IO.puts("  • Total active connections: #{stats.total_connections}")
        IO.puts("  • Connections created: #{stats.connections_created}")
        IO.puts("  • Connections reused: #{stats.connections_reused}")
        IO.puts("  • Connections closed: #{stats.connections_closed}")
        IO.puts("  • Connections failed: #{stats.connections_failed}")

        if map_size(stats.connections_per_tenant) > 0 do
          IO.puts("  • Connections per tenant:")
          Enum.each(stats.connections_per_tenant, fn {tenant_id, count} ->
            IO.puts("    - #{tenant_id}: #{count} connection(s)")
          end)
        end
    end
  end

  defp check_default_finch_pool do
    IO.puts("📊 Default Finch Pool (Shared/Fallback):")
    IO.puts("─" <> String.duplicate("─", 50))

    case Process.whereis(ReactiveProxy.Finch) do
      nil ->
        IO.puts("  ❌ Default Finch pool is not running")

      pid ->
        IO.puts("  ✅ Default Finch pool is running (PID: #{inspect(pid)})")
        IO.puts("  • Pool size: 10 connections (reduced from 50)")
        IO.puts("  • Note: This pool is now primarily used as fallback")
        IO.puts("  • Most traffic should use tenant-specific pools")
    end
  end

  defp check_system_processes do
    IO.puts("📊 System Process Count:")
    IO.puts("─" <> String.duplicate("─", 50))

    # Count Finch-related processes
    finch_processes = Process.list()
    |> Enum.filter(fn pid ->
      case Process.info(pid, :registered_name) do
        {:registered_name, name} when is_atom(name) ->
          name_str = Atom.to_string(name)
          String.contains?(name_str, "finch") or String.contains?(name_str, "Finch")
        _ -> false
      end
    end)
    |> length()

    IO.puts("  • Total Finch-related processes: #{finch_processes}")
    IO.puts("  • Total system processes: #{length(Process.list())}")
  end
end

# Run the check
PoolStatus.check_all()

IO.puts("\n💡 Tips:")
IO.puts("  • Each tenant gets its own pool of 10 connections")
IO.puts("  • HTTP/2 connections support multiplexing (many requests per connection)")
IO.puts("  • Idle tenant pools are cleaned up after 10 minutes")
IO.puts("  • To see real-time stats, run this script after making some proxy requests")
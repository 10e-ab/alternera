#!/usr/bin/env elixir
# Script to delete test tenants and their partition tables
#
# Usage:
#   elixir --name cleanup@127.0.0.1 --cookie alternera_proxy_secret scripts/cleanup_test_tenants.exs [--dry-run]
#
# Or connect to running node:
#   This script connects to the running Phoenix server via RPC
#
# Options:
#   --dry-run    Show what would be deleted without actually deleting

require Logger

# Connect to running node
node = :"alternera_proxy@127.0.0.1"

unless Node.connect(node) do
  IO.puts("ERROR: Cannot connect to #{node}")
  IO.puts("Make sure the Phoenix server is running with:")
  IO.puts("  iex --name alternera_proxy@127.0.0.1 --cookie alternera_proxy_secret -S mix phx.server")
  System.halt(1)
end

IO.puts("Connected to #{node}")

defmodule TestTenantCleanup do
  @partition_prefixes [
    "http_exchanges_tenant_",
    "ws_sessions_tenant_",
    "ws_messages_tenant_",
    "pipeline_exec_tenant_",
    "test_exec_tenant_",
    "cert_errors_tenant_",
    "pass_stats_tenant_",
    "perf_metrics_tenant_"
  ]

  def run(dry_run \\ false) do
    Logger.info("Starting test tenant cleanup (dry_run: #{dry_run})")

    # Get all test tenants
    tenants = get_test_tenants()
    Logger.info("Found #{length(tenants)} test tenants to delete")

    if dry_run do
      show_dry_run_summary(tenants)
    else
      delete_tenants(tenants)
    end
  end

  defp get_test_tenants do
    query = from t in "tenants",
      where: like(t.name, "test_%_exchange_recording%"),
      select: %{id: t.id, name: t.name}

    Repo.all(query)
  end

  defp show_dry_run_summary(tenants) do
    Logger.info("\n=== DRY RUN - No changes will be made ===\n")

    total_tables = 0

    tenants
    |> Enum.take(5)
    |> Enum.each(fn tenant ->
      short_id = short_tenant_id(tenant.id)
      Logger.info("Would delete tenant: #{tenant.name} (#{short_id})")

      @partition_prefixes
      |> Enum.each(fn prefix ->
        Logger.info("  - DROP TABLE IF EXISTS #{prefix}#{short_id} CASCADE")
      end)
    end)

    if length(tenants) > 5 do
      Logger.info("... and #{length(tenants) - 5} more tenants")
    end

    estimated_tables = length(tenants) * length(@partition_prefixes)
    Logger.info("\nSummary:")
    Logger.info("  - Tenants to delete: #{length(tenants)}")
    Logger.info("  - Parent partition tables to drop: #{estimated_tables}")
    Logger.info("  - Child partitions will be dropped via CASCADE")
    Logger.info("\nRun without --dry-run to execute cleanup")
  end

  defp delete_tenants(tenants) do
    total = length(tenants)
    Logger.info("Deleting #{total} tenants...")

    {success, failed} =
      tenants
      |> Enum.with_index(1)
      |> Enum.reduce({0, 0}, fn {tenant, index}, {success, failed} ->
        case delete_tenant(tenant, index, total) do
          :ok -> {success + 1, failed}
          :error -> {success, failed + 1}
        end
      end)

    Logger.info("\n=== Cleanup Complete ===")
    Logger.info("  Successfully deleted: #{success}")
    Logger.info("  Failed: #{failed}")

    # Show updated counts
    show_final_counts()
  end

  defp delete_tenant(tenant, index, total) do
    short_id = short_tenant_id(tenant.id)

    Logger.info("[#{index}/#{total}] Deleting tenant: #{tenant.name} (#{short_id})")

    Repo.transaction(fn ->
      # Drop all partition tables for this tenant
      @partition_prefixes
      |> Enum.each(fn prefix ->
        table_name = "#{prefix}#{short_id}"
        drop_sql = "DROP TABLE IF EXISTS #{table_name} CASCADE"

        case Repo.query(drop_sql) do
          {:ok, _} ->
            Logger.debug("  Dropped #{table_name}")
          {:error, error} ->
            Logger.warning("  Failed to drop #{table_name}: #{inspect(error)}")
        end
      end)

      # Delete tenant record
      delete_query = from t in "tenants", where: t.id == ^tenant.id
      case Repo.delete_all(delete_query) do
        {1, _} ->
          Logger.debug("  Deleted tenant record")
        {0, _} ->
          Logger.warning("  Tenant record not found")
      end
    end)
    |> case do
      {:ok, _} -> :ok
      {:error, reason} ->
        Logger.error("  Transaction failed: #{inspect(reason)}")
        :error
    end
  end

  defp short_tenant_id(uuid) when is_binary(uuid) do
    uuid
    |> Base.encode16(case: :lower)
    |> binary_part(0, 8)
  end

  defp show_final_counts do
    tenant_count = Repo.one(from t in "tenants", select: count(t.id))
    Logger.info("\nRemaining tenants: #{tenant_count}")

    # Count remaining partition tables
    {:ok, %{rows: [[table_count]]}} = Repo.query("""
      SELECT COUNT(*) FROM pg_class
      WHERE relkind IN ('r', 'p')
      AND relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'public')
    """)
    Logger.info("Remaining tables in public schema: #{table_count}")
  end
end

# Parse arguments
dry_run = "--dry-run" in System.argv()

# Run cleanup
TestTenantCleanup.run(dry_run)

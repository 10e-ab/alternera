# ==============================================================================
# Delete Tenant Script
# ==============================================================================
# Deletes a tenant and ALL associated data including:
# - All foreign key referenced records (users, rules, tests, etc.)
# - All partition tables (http_exchanges, websocket_messages, etc.)
# - The tenant record itself
#
# ==============================================================================
# USAGE (from iex on running server)
# ==============================================================================
#
# 1. Load the script:
#    Code.eval_file("scripts/delete_tenant.exs")
#
# 2. List all tenants:
#    TenantDeleter.run(["--list"])
#
# 3. Delete by name:
#    TenantDeleter.run(["Test Tenant"])
#
# 4. Delete by UUID:
#    TenantDeleter.run(["--id", "58286234-529a-448a-bc1d-28313e5c80bd"])
#
# 5. Delete by pattern (with confirmation prompt):
#    TenantDeleter.run(["--pattern", "test_%"])
#
# 6. Delete by pattern (skip confirmation):
#    TenantDeleter.run(["--pattern", "test_%", "--force"])
#
# 7. Dry run (show what would be deleted without deleting):
#    TenantDeleter.run(["--pattern", "test_%", "--dry-run"])
#
# ==============================================================================
# OPTIONS
# ==============================================================================
#   --id UUID        Delete tenant by UUID
#   --pattern LIKE   Delete tenants matching SQL LIKE pattern
#   --list           List all tenants
#   --force, -f      Skip confirmation prompt
#   --dry-run, -n    Show what would be deleted without deleting
#
# ==============================================================================

alias ReactiveProxy.Repo
import Ecto.Query
require Logger

defmodule TenantDeleter do
  @partition_prefixes [
    "http_exchanges_tenant_",
    "ws_sessions_tenant_",
    "ws_messages_tenant_",
    "rule_exec_tenant_",
    "test_exec_tenant_",
    "cert_errors_tenant_",
    "pass_stats_tenant_",
    "perf_metrics_tenant_"
  ]

  # Tables with foreign key references to tenants
  @fk_tables [
    "api_keys",
    "ca_certificates",
    "certificate_errors_legacy",
    "cleanup_stats",
    "compiled_rule_modules",
    "compiled_test_modules",
    "environments",
    "http_exchanges_legacy",
    "proxy_ip_addresses",
    "proxy_users",
    "rate_limit_counters",
    "rate_limit_events",
    "routing_rules",
    "rule_compilation_status",
    "saved_searches",
    "scenario_executions",
    "scenarios",
    "tenant_certificates",
    "test_compilation_status",
    "test_executions_legacy",
    "test_update_candidates",
    "tests",
    "upstream_ca_certificates",
    "user_tenant_memberships",
    "variables",
    "websocket_sessions_legacy"
  ]

  def run(args) do
    case parse_args(args) do
      {:list, _opts} ->
        list_tenants()

      {:delete_by_name, name, opts} ->
        delete_by_name(name, opts)

      {:delete_by_id, id, opts} ->
        delete_by_id(id, opts)

      {:delete_by_pattern, pattern, opts} ->
        delete_by_pattern(pattern, opts)

      {:error, message} ->
        IO.puts("Error: #{message}")
        print_usage()
        System.halt(1)
    end
  end

  defp parse_args([]), do: {:error, "No arguments provided"}
  defp parse_args(["--list" | _]), do: {:list, %{}}
  defp parse_args(["--help" | _]), do: {:error, "Help requested"}
  defp parse_args(["-h" | _]), do: {:error, "Help requested"}

  defp parse_args(args) do
    {opts, rest, _} = OptionParser.parse(args,
      switches: [id: :string, pattern: :string, force: :boolean, dry_run: :boolean],
      aliases: [f: :force, n: :dry_run]
    )

    opts_map = %{
      force: Keyword.get(opts, :force, false),
      dry_run: Keyword.get(opts, :dry_run, false)
    }

    cond do
      Keyword.has_key?(opts, :id) ->
        {:delete_by_id, Keyword.get(opts, :id), opts_map}

      Keyword.has_key?(opts, :pattern) ->
        {:delete_by_pattern, Keyword.get(opts, :pattern), opts_map}

      length(rest) > 0 ->
        {:delete_by_name, Enum.join(rest, " "), opts_map}

      true ->
        {:error, "No tenant specified"}
    end
  end

  defp list_tenants do
    tenants = Repo.all(
      from t in "tenants",
      select: %{id: type(t.id, :string), name: t.name, inserted_at: t.inserted_at},
      order_by: t.name
    )

    IO.puts("\nTenants (#{length(tenants)} total):\n")
    IO.puts(String.pad_trailing("Name", 40) <> "ID")
    IO.puts(String.duplicate("-", 80))

    Enum.each(tenants, fn t ->
      IO.puts(String.pad_trailing(t.name, 40) <> t.id)
    end)

    IO.puts("")
  end

  defp delete_by_name(name, opts) do
    case find_tenant_by_name(name) do
      nil ->
        IO.puts("Error: Tenant '#{name}' not found")
        System.halt(1)

      tenant ->
        delete_tenants([tenant], opts)
    end
  end

  defp delete_by_id(id, opts) do
    case find_tenant_by_id(id) do
      nil ->
        IO.puts("Error: Tenant with ID '#{id}' not found")
        System.halt(1)

      tenant ->
        delete_tenants([tenant], opts)
    end
  end

  defp delete_by_pattern(pattern, opts) do
    tenants = find_tenants_by_pattern(pattern)

    if tenants == [] do
      IO.puts("No tenants found matching pattern '#{pattern}'")
      System.halt(0)
    end

    delete_tenants(tenants, opts)
  end

  defp find_tenant_by_name(name) do
    Repo.one(
      from t in "tenants",
      where: t.name == ^name,
      select: %{id: t.id, name: t.name}
    )
  end

  defp find_tenant_by_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        Repo.one(
          from t in "tenants",
          where: t.id == ^uuid,
          select: %{id: t.id, name: t.name}
        )

      :error ->
        nil
    end
  end

  defp find_tenants_by_pattern(pattern) do
    Repo.all(
      from t in "tenants",
      where: like(t.name, ^pattern),
      select: %{id: t.id, name: t.name},
      order_by: t.name
    )
  end

  defp delete_tenants(tenants, opts) do
    count = length(tenants)

    IO.puts("\nTenants to delete (#{count}):")
    Enum.each(tenants, fn t ->
      short_id = t.id |> Base.encode16(case: :lower) |> binary_part(0, 8)
      IO.puts("  - #{t.name} (#{short_id})")
    end)
    IO.puts("")

    if opts.dry_run do
      IO.puts("[DRY RUN] Would delete #{count} tenant(s) and their partitions")
      IO.puts("[DRY RUN] No changes made")
      System.halt(0)
    end

    unless opts.force do
      IO.write("Delete #{count} tenant(s)? [y/N] ")
      case IO.gets("") |> String.trim() |> String.downcase() do
        "y" -> :ok
        "yes" -> :ok
        _ ->
          IO.puts("Aborted")
          System.halt(0)
      end
    end

    IO.puts("\nDeleting #{count} tenant(s)...")

    results = Enum.map(tenants, fn tenant ->
      case delete_single_tenant(tenant) do
        :ok ->
          IO.puts("  Deleted: #{tenant.name}")
          :ok

        {:error, reason} ->
          IO.puts("  FAILED: #{tenant.name} - #{inspect(reason)}")
          :error
      end
    end)

    success = Enum.count(results, &(&1 == :ok))
    failed = Enum.count(results, &(&1 == :error))
    remaining = Repo.one(from t in "tenants", select: count(t.id))

    IO.puts("\nComplete: #{success} deleted, #{failed} failed")
    IO.puts("Remaining tenants: #{remaining}")
  end

  defp delete_single_tenant(tenant) do
    short_id = tenant.id |> Base.encode16(case: :lower) |> binary_part(0, 8)

    Repo.transaction(fn ->
      # Clear user's current_tenant_id reference
      Repo.query!("UPDATE users SET current_tenant_id = NULL WHERE current_tenant_id = $1", [tenant.id])

      # Delete from all FK tables
      Enum.each(@fk_tables, fn table ->
        Repo.query!("DELETE FROM #{table} WHERE tenant_id = $1", [tenant.id])
      end)

      # Drop partition tables
      Enum.each(@partition_prefixes, fn prefix ->
        Repo.query!("DROP TABLE IF EXISTS #{prefix}#{short_id} CASCADE")
      end)

      # Delete tenant record
      Repo.delete_all(from t in "tenants", where: t.id == ^tenant.id)
    end)
    |> case do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp print_usage do
    IO.puts("""

    Usage:
      mix run scripts/delete_tenant.exs "Tenant Name"
      mix run scripts/delete_tenant.exs --id "tenant-uuid"
      mix run scripts/delete_tenant.exs --pattern "test_%"
      mix run scripts/delete_tenant.exs --list

    Options:
      --id UUID        Delete tenant by UUID
      --pattern LIKE   Delete tenants matching SQL LIKE pattern
      --list           List all tenants
      --force, -f      Skip confirmation prompt
      --dry-run, -n    Show what would be deleted without deleting

    Examples:
      mix run scripts/delete_tenant.exs "My Test Tenant"
      mix run scripts/delete_tenant.exs --pattern "test_%" --force
      mix run scripts/delete_tenant.exs --pattern "test_%_ssl_test" --dry-run
    """)
  end
end

# Only auto-run if called with arguments (not when loaded in iex)
if System.argv() != [] do
  TenantDeleter.run(System.argv())
end

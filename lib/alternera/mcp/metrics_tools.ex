defmodule Alternera.Mcp.MetricsTools do
  @moduledoc """
  MCP tools for proxy pool metrics, memory stats, stream budgets, and storage management.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Partition.Manager, as: PartitionManager
  alias Alternera.Proxy.{HeldBytesBudget, MemoryPressure, StreamBudget}
  alias Alternera.Proxy.Streaming.PoolStats
  alias Alternera.Workers.DataCleanupWorker
  require Logger

  json_api do
    type "metrics-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/metrics/memory", :get_system_memory
      route :get, "/metrics/stream-budget", :get_stream_budget
      route :get, "/metrics/pools", :get_pool_stats
      route :get, "/metrics/partitions", :get_partition_stats
      route :post, "/metrics/cleanup", :trigger_data_cleanup
    end
  end

  actions do
    # ── Pool Metrics ──────────────────────────────────────────────────

    action :get_pool_stats, :map do
      description """
      Get HTTP connection pool statistics.

      Returns HTTP/1 and HTTP/2 pool counts, per-host connection details,
      and capacity information. Useful for monitoring proxy health.
      """

      # Every entry names its tenant and upstream host, so the lists are cut
      # to the caller's tenant, as `SystemController.pool_stats/2` cuts them.
      # Only a super admin's effective role sees every tenant's.
      run fn _input, context ->
        try do
          visible = visible_tenants(context)
          pools = visible_only(PoolStats.get_stats().pools, visible)
          h2_stats = visible_h2_stats(PoolStats.get_http2_connection_stats(), visible)

          pools_by_protocol =
            pools
            |> Enum.group_by(fn p -> to_string(p.protocol) end)
            |> Enum.map(fn {protocol, pools} ->
              %{
                protocol: protocol,
                count: length(pools),
                hosts:
                  pools
                  |> Enum.map(fn p ->
                    %{
                      tenant_id: p.tenant_id,
                      host: p.host,
                      port: p.port,
                      pool_name: inspect(p.pool_name)
                    }
                  end)
                  |> Enum.uniq_by(fn p -> {p.host, p.port, p.tenant_id} end)
              }
            end)

          {:ok,
           %{
             total_pools: length(pools),
             pools_by_protocol: pools_by_protocol,
             http2_connections: format_h2_stats(h2_stats)
           }}
        rescue
          error ->
            Logger.error("Error in get_pool_stats: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :get_system_memory, :map do
      description """
      Get system memory statistics.

      Returns free and total memory in bytes and as human-readable strings.
      Used for monitoring memory pressure on the proxy server.
      """

      run fn _input, _context ->
        try do
          {free_bytes, total_bytes} = MemoryPressure.read_system_memory()
          used_bytes = total_bytes - free_bytes

          usage_pct =
            if total_bytes > 0,
              do: Float.round(used_bytes / total_bytes * 100, 1),
              else: 0.0

          {:ok,
           %{
             free_bytes: free_bytes,
             total_bytes: total_bytes,
             used_bytes: used_bytes,
             usage_percent: usage_pct,
             free_human: format_bytes(free_bytes),
             total_human: format_bytes(total_bytes),
             used_human: format_bytes(used_bytes)
           }}
        rescue
          error ->
            Logger.error("Error in get_system_memory: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :get_stream_budget, :map do
      description """
      Get stream budget configuration and current utilization.

      The stream budget limits concurrent HTTP/2 streams per tenant to prevent
      resource exhaustion. Returns the configuration and current usage, and
      the instance's held-bytes budget (held_bytes): the bytes of request and
      response bodies held in memory for pipelines' body steps, the limit on
      their sum (0 = off) and the number of open holds. A hold past the limit
      is not taken; the body goes through untouched. Pipeline steps and
      HTTP/1.1 holds wait in line for room, in order (a smaller claim may
      pass a larger one during its first second of waiting):
      waiting is the line now; since the instance started, waited claims
      got their room after a wait (wait_ms_total over them, wait_ms_max the
      longest wait), and timed_out, line_full and refused count the claims
      turned away (wait ran out, line full, refused at once).
      """

      run fn _input, _context ->
        try do
          config = StreamBudget.get_config()
          {:ok, %{config: config, held_bytes: HeldBytesBudget.stats()}}
        rescue
          error ->
            Logger.error("Error in get_stream_budget: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    # ── Storage Management ────────────────────────────────────────────

    action :get_partition_stats, :map do
      description """
      Count the rows sitting in the current tenant's default (catch-all) partitions.

      Returns estimated row counts per table type (http_exchanges, websocket_sessions,
      pipeline_executions, etc.) for the tenant's default partitions only, using fast
      pg_class statistics. Rows there are never expired by retention, so a non-zero
      count is worth a look; the whole-table figures are on the Storage tab.
      """

      run fn _input, context ->
        try do
          tenant_id = context.tenant

          unless tenant_id do
            throw({:error, "Tenant context required"})
          end

          counts = PartitionManager.count_default_partition_rows(tenant_id)

          formatted =
            counts
            |> Enum.map(fn {table, count} -> %{table: to_string(table), row_count: count} end)
            |> Enum.sort_by(& &1.row_count, :desc)

          total = Enum.reduce(counts, 0, fn {_table, count}, acc -> acc + count end)

          {:ok, %{tables: formatted, total_rows: total, tenant_id: tenant_id}}
        rescue
          error ->
            Logger.error("Error in get_partition_stats: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end

    action :trigger_data_cleanup, :map do
      description """
      Trigger a manual data cleanup job for the current tenant.

      Queues an Oban job that applies the retention periods now: drops the
      partitions they have expired (with their stored bodies) and removes old
      notifications and compiled versions. While a cleanup of the tenant is
      still waiting or running, another request returns status
      "already_running" instead of queuing a second one.
      """

      run fn _input, context ->
        try do
          tenant_id = context.tenant

          unless tenant_id do
            throw({:error, "Tenant context required"})
          end

          case tenant_id |> DataCleanupWorker.manual_job() |> Oban.insert() do
            {:ok, %Oban.Job{conflict?: true} = job} ->
              Logger.info("MCP: cleanup for tenant #{tenant_id} is already waiting or running")
              {:ok, %{status: "already_running", job_id: job.id, tenant_id: tenant_id}}

            {:ok, job} ->
              Logger.info("MCP: manually triggered cleanup job #{job.id} for tenant #{tenant_id}")
              {:ok, %{status: "queued", job_id: job.id, tenant_id: tenant_id}}

            {:error, reason} ->
              Logger.error("MCP: failed to enqueue cleanup for #{tenant_id}: #{inspect(reason)}")
              {:error, "Failed to enqueue cleanup: #{inspect(reason)}"}
          end
        rescue
          error ->
            Logger.error("Error in trigger_data_cleanup: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Read-only metrics: any authenticated role
    policy action([:get_pool_stats, :get_system_memory, :get_stream_budget, :get_partition_stats]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    # Destructive operations: tenant_admin only
    policy action(:trigger_data_cleanup) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end
  end

  # ── Private Helpers ───────────────────────────────────────────────

  # The system actor is the node itself (the policy's bypass admits it) and
  # has no tenant of its own to be cut to.
  defp visible_tenants(%{actor: %{system: true}}), do: :all

  defp visible_tenants(context) do
    case EffectiveRole.fetch(context.actor, context.tenant) do
      {:ok, :super_admin} -> :all
      # A membership that could not be read is logged by `EffectiveRole`;
      # either way the caller sees its own tenant's entries and no more.
      _other -> [context.tenant]
    end
  end

  defp visible_only(entries, :all), do: entries
  defp visible_only(entries, tenant_ids), do: Enum.filter(entries, &(&1.tenant_id in tenant_ids))

  defp visible_h2_stats(%{hosts: hosts} = stats, visible),
    do: %{stats | hosts: visible_only(hosts, visible)}

  defp format_bytes(bytes) when bytes >= 1_073_741_824,
    do: "#{Float.round(bytes / 1_073_741_824, 1)} GB"

  defp format_bytes(bytes) when bytes >= 1_048_576,
    do: "#{Float.round(bytes / 1_048_576, 1)} MB"

  defp format_bytes(bytes) when bytes >= 1_024,
    do: "#{Float.round(bytes / 1_024, 1)} KB"

  defp format_bytes(bytes), do: "#{bytes} B"

  defp format_h2_stats(h2_stats) do
    case h2_stats do
      # One entry per host, or per reverse site for a site's own holders,
      # with the limit that caps the group.
      %{hosts: hosts} ->
        Enum.map(hosts, fn h ->
          Map.take(h, [
            :tenant_id,
            :host,
            :port,
            :site_id,
            :connection_count,
            :max_connections,
            :total_open_streams,
            :total_max_streams
          ])
        end)

      list when is_list(list) ->
        list

      _ ->
        []
    end
  end
end

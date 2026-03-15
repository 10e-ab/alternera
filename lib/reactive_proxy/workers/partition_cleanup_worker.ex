defmodule ReactiveProxy.Workers.PartitionCleanupWorker do
  @moduledoc """
  Oban worker for cleaning up expired partitions.

  Runs hourly per tenant to:
  1. Find partitions older than the tenant's retention settings for each table type
  2. Drop each expired partition (instant database cleanup)
  3. Delete the week's file directory (instant file cleanup)

  Supports multiple table types:
  - :http_exchanges - uses http_exchanges_retention_weeks
  - :websocket_sessions - uses websocket_sessions_retention_weeks
  - :websocket_messages - uses websocket_sessions_retention_weeks (linked to sessions)
  - :rule_executions - uses rule_executions_retention_weeks
  - :test_executions - uses test_executions_retention_weeks
  - :passthrough_stats - uses passthrough_stats_retention_weeks
  - :certificate_errors - uses certificate_errors_retention_weeks
  - :performance_metrics - uses performance_metrics_retention_weeks

  ## Usage

  Enqueue a cleanup job for a specific tenant:

      %{tenant_id: "88db662f-..."}
      |> PartitionCleanupWorker.new()
      |> Oban.insert()

  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: 300, fields: [:args, :queue]]

  require Logger

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Partition.FileCleanup
  alias ReactiveProxy.Partition.Manager
  alias ReactiveProxy.Repo
  alias ReactiveProxy.Settings.Defaults

  # All partitioned table types
  @table_types [
    :http_exchanges,
    :websocket_sessions,
    :websocket_messages,
    :rule_executions,
    :test_executions,
    :passthrough_stats,
    :certificate_errors,
    :performance_metrics,
    :inbound_connections,
    :outbound_connections
  ]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"tenant_id" => tenant_id} = args}) do
    is_manual = Map.get(args, "manual", false)
    start_time = System.monotonic_time(:millisecond)

    with {:ok, tenant} <- get_tenant(tenant_id),
         :ok <- check_cleanup_interval(tenant, is_manual) do
      # Cleanup partitions for each table type
      results =
        for table_type <- @table_types do
          cleanup_table_type(table_type, tenant)
        end

      total_dropped = Enum.sum(results)
      elapsed = System.monotonic_time(:millisecond) - start_time

      Logger.info(
        "Partition cleanup complete",
        tenant_id: tenant_id,
        dropped_partitions: total_dropped,
        elapsed_ms: elapsed
      )

      :ok
    else
      {:error, :tenant_not_found} ->
        Logger.warning("Tenant not found for cleanup", tenant_id: tenant_id)
        :ok

      {:skipped, reason} ->
        Logger.debug("Partition cleanup skipped", tenant_id: tenant_id, reason: reason)
        :ok

      {:error, reason} = error ->
        Logger.error("Partition cleanup failed", tenant_id: tenant_id, error: inspect(reason))
        error
    end
  end

  # Catch-all for cron jobs (no tenant_id) - schedules cleanup for all tenants
  def perform(%Oban.Job{args: _args}) do
    Logger.info("Scheduling partition cleanup for all tenants")
    schedule_all_tenants()
  end

  defp get_tenant(tenant_id) do
    case Repo.get(Tenant, tenant_id) do
      nil -> {:error, :tenant_not_found}
      tenant -> {:ok, tenant}
    end
  rescue
    _ -> {:error, :tenant_lookup_failed}
  end

  # Cleanup partitions for a specific table type
  defp cleanup_table_type(table_type, tenant) do
    # Only process if the parent table exists
    if Manager.parent_table_exists?(table_type) do
      retention_weeks = get_retention_weeks(table_type, tenant)

      case Manager.get_expired_partitions(table_type, tenant.id, retention_weeks) do
        {:ok, expired} ->
          cleanup_partitions(table_type, tenant.id, expired)

        {:error, reason} ->
          Logger.warning("Failed to get expired partitions",
            table_type: table_type,
            tenant_id: tenant.id,
            error: inspect(reason)
          )

          0
      end
    else
      0
    end
  end

  # Get retention weeks for a table type from tenant settings
  defp get_retention_weeks(:http_exchanges, tenant) do
    tenant.http_exchanges_retention_weeks
  end

  defp get_retention_weeks(:websocket_sessions, tenant) do
    tenant.websocket_sessions_retention_weeks
  end

  defp get_retention_weeks(:websocket_messages, tenant) do
    # Use same retention as sessions (messages are linked to sessions)
    tenant.websocket_sessions_retention_weeks
  end

  defp get_retention_weeks(:rule_executions, tenant) do
    tenant.rule_executions_retention_weeks
  end

  defp get_retention_weeks(:test_executions, tenant) do
    tenant.test_executions_retention_weeks
  end

  defp get_retention_weeks(:passthrough_stats, tenant) do
    tenant.passthrough_stats_retention_weeks
  end

  defp get_retention_weeks(:certificate_errors, tenant) do
    tenant.certificate_errors_retention_weeks
  end

  defp get_retention_weeks(:performance_metrics, tenant) do
    tenant.performance_metrics_retention_weeks
  end

  defp get_retention_weeks(:inbound_connections, tenant) do
    tenant.inbound_connections_retention_weeks
  end

  defp get_retention_weeks(:outbound_connections, tenant) do
    tenant.outbound_connections_retention_weeks
  end

  defp cleanup_partitions(table_type, tenant_id, expired_partitions) do
    expired_partitions
    |> Enum.reduce(0, fn %{year: year, week: week}, count ->
      # Drop database partition first
      case Manager.drop_partition(table_type, tenant_id, year, week) do
        :ok ->
          # Then delete files (for table types that have file storage)
          FileCleanup.delete_week_files(table_type, tenant_id, year, week)
          count + 1

        {:error, reason} ->
          Logger.error("Failed to drop partition",
            table_type: table_type,
            tenant_id: tenant_id,
            year: year,
            week: week,
            error: inspect(reason)
          )

          count
      end
    end)
  end

  # Skip interval check for manual cleanup
  defp check_cleanup_interval(_tenant, true = _is_manual), do: :ok

  defp check_cleanup_interval(tenant, false = _is_manual) do
    interval_hours = tenant.cleanup_interval_hours || Defaults.cleanup_interval_hours()

    case get_last_successful_cleanup(tenant.id) do
      nil ->
        :ok

      last_cleanup_at ->
        hours_since_cleanup = DateTime.diff(DateTime.utc_now(), last_cleanup_at, :hour)

        if hours_since_cleanup >= interval_hours do
          :ok
        else
          {:skipped,
           "last cleanup was #{hours_since_cleanup}h ago, interval is #{interval_hours}h"}
        end
    end
  end

  defp get_last_successful_cleanup(tenant_id) do
    import Ecto.Query

    # Check Oban job history for last successful partition cleanup
    Oban.Job
    |> where([j], j.worker == ^"ReactiveProxy.Workers.PartitionCleanupWorker")
    |> where([j], j.state == "completed")
    |> where([j], fragment("?->>'tenant_id' = ?", j.args, ^tenant_id))
    |> order_by([j], desc: j.completed_at)
    |> limit(1)
    |> Repo.one()
    |> case do
      %{completed_at: completed_at} -> completed_at
      nil -> nil
    end
  end

  @doc """
  Schedules cleanup jobs for all tenants.

  Called by the PartitionMaintenanceWorker or can be invoked manually.
  """
  @spec schedule_all_tenants() :: :ok
  def schedule_all_tenants do
    import Ecto.Query

    Tenant
    |> where([t], t.disabled == false)
    |> select([t], t.id)
    |> Repo.all()
    |> Enum.each(fn tenant_id ->
      %{tenant_id: tenant_id}
      |> new()
      |> Oban.insert()
    end)

    :ok
  end
end

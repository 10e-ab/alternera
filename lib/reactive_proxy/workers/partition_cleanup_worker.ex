defmodule ReactiveProxy.Workers.PartitionCleanupWorker do
  @moduledoc """
  Oban worker for cleaning up expired partitions.

  Runs every three hours; each tenant's job then skips itself unless the
  tenant's `cleanup_interval_hours` has elapsed. Per tenant it will:
  1. Find partitions older than the tenant's retention settings for each table type
  2. Drop each expired partition (instant database cleanup)
  3. Delete the week's file directory (instant file cleanup)

  Supports multiple table types:
  - :http_exchanges - uses http_exchanges_retention
  - :websocket_sessions - uses websocket_sessions_retention
  - :websocket_messages - uses websocket_sessions_retention (linked to sessions)
  - :rule_executions - uses rule_executions_retention
  - :test_executions - uses test_executions_retention
  - :passthrough_stats - uses passthrough_stats_retention
  - :certificate_errors - uses certificate_errors_retention
  - :performance_metrics - uses performance_metrics_retention

  ## Usage

  Enqueue a cleanup job for a specific tenant:

      %{tenant_id: "88db662f-..."}
      |> PartitionCleanupWorker.new()
      |> Oban.insert()

  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    # Use Oban's default unique fields ([:worker, :args]) so the dedup check is
    # scoped to *this* worker. Specifying `fields: [:args, :queue]` (without
    # :worker) caused cross-worker conflicts with other :maintenance-queue
    # workers — see PartitionMaintenanceWorker for the full story.
    unique: [period: 300]

  require Logger

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Partition.FileCleanup
  alias ReactiveProxy.Partition.Manager
  alias ReactiveProxy.Partition.Period
  alias ReactiveProxy.Repo
  alias ReactiveProxy.Settings.Defaults

  # All partitioned table types
  @table_types ReactiveProxy.Partition.Naming.table_types()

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
      interval = Tenant.effective_partition_interval(tenant)
      {retention_value, retention_interval} = get_retention(table_type, tenant, interval)

      # 0 = keep forever: automatic time-based cleanup is disabled for this
      # table. Size-based caps (DataCleanupWorker) still apply separately.
      if retention_value <= 0 do
        0
      else
        case Manager.get_expired_periods(
               table_type,
               tenant.id,
               retention_value,
               retention_interval
             ) do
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
      end
    else
      0
    end
  end

  # Table type base names for building retention field names
  @table_type_retention_keys %{
    http_exchanges: :http_exchanges,
    websocket_sessions: :websocket_sessions,
    websocket_messages: :websocket_sessions,
    rule_executions: :rule_executions,
    test_executions: :test_executions,
    passthrough_stats: :passthrough_stats,
    certificate_errors: :certificate_errors,
    performance_metrics: :performance_metrics,
    inbound_connections: :inbound_connections,
    outbound_connections: :outbound_connections
  }

  # Returns {retention_value, interval} for a table type.
  # The value's meaning depends on the interval: :day = days, :week = weeks,
  # :month = months. `0` means keep forever (handled by the caller).
  #
  # Per-table retention is the licensed `:advanced_retention` feature. On the
  # free tier every table uses the single `http_exchanges_retention` value and
  # the per-table columns are ignored — so a downgraded tenant's leftover
  # per-table values never take effect.
  defp get_retention(table_type, tenant, interval) do
    field =
      if ReactiveProxy.Licensing.feature_enabled?(:advanced_retention) do
        base = Map.fetch!(@table_type_retention_keys, table_type)
        :"#{base}_retention"
      else
        :http_exchanges_retention
      end

    value = Map.get(tenant, field) || Defaults.retention_default_for(interval)
    {value, interval}
  end

  defp cleanup_partitions(table_type, tenant_id, expired_partitions) do
    expired_partitions
    |> Enum.reduce(0, fn partition, count ->
      period = partition[:period]

      case drop_and_cleanup(table_type, tenant_id, partition, period) do
        :ok -> count + 1
        {:error, _} -> count
      end
    end)
  end

  defp drop_and_cleanup(table_type, tenant_id, _partition, %Period{} = period) do
    case Manager.drop_time_partition(table_type, tenant_id, period) do
      :ok ->
        FileCleanup.delete_period_files(table_type, tenant_id, period)
        :ok

      {:error, reason} = error ->
        Logger.error("Failed to drop partition",
          table_type: table_type,
          tenant_id: tenant_id,
          period: Period.name_suffix(period),
          error: inspect(reason)
        )

        error
    end
  end

  # Legacy fallback for partitions without Period
  defp drop_and_cleanup(table_type, tenant_id, %{year: year, week: week}, nil)
       when not is_nil(year) do
    case Manager.drop_partition(table_type, tenant_id, year, week) do
      :ok ->
        FileCleanup.delete_week_files(table_type, tenant_id, year, week)
        :ok

      {:error, reason} = error ->
        Logger.error("Failed to drop partition",
          table_type: table_type,
          tenant_id: tenant_id,
          year: year,
          week: week,
          error: inspect(reason)
        )

        error
    end
  end

  # Skip interval check for manual cleanup
  defp check_cleanup_interval(_tenant, true = _is_manual), do: :ok

  defp check_cleanup_interval(tenant, false = _is_manual) do
    # Cleanup-cadence tuning is the licensed `:advanced_retention` feature. On
    # the free tier the cadence is fixed at the default (1h), ignoring any stored
    # per-tenant value.
    interval_hours =
      if ReactiveProxy.Licensing.feature_enabled?(:advanced_retention) do
        tenant.cleanup_interval_hours || Defaults.cleanup_interval_hours()
      else
        Defaults.cleanup_interval_hours()
      end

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

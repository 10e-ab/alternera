defmodule Alternera.Workers.PartitionCleanupWorker do
  @moduledoc """
  Oban worker for cleaning up expired partitions.

  Runs every three hours, and every hour for the tenants with hour
  partitions (a job with `%{"partition_interval" => "hour"}`), whose retention
  would otherwise be up to three hours late. Each tenant's job then skips
  itself unless the tenant's `cleanup_interval_hours` has elapsed. Per tenant
  it will:
  1. Find partitions older than the tenant's retention settings for each table type
  2. Drop each expired partition (instant database cleanup)
  3. Delete the period's body files

  Supports multiple table types:
  - :http_exchanges - uses http_exchanges_retention
  - :websocket_sessions - uses websocket_sessions_retention
  - :websocket_messages - uses websocket_sessions_retention (linked to sessions)
  - :pipeline_executions - uses pipeline_executions_retention
  - :test_executions - uses test_executions_retention
  - :pipeline_test_runs, :pipeline_test_results - use test_executions_retention (spec 067)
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

  import Ecto.Query

  alias Alternera.Accounts.Tenant
  alias Alternera.Partition.FileCleanup
  alias Alternera.Partition.Manager
  alias Alternera.Partition.Period
  alias Alternera.Repo
  alias Alternera.Settings.Defaults

  # All partitioned table types
  @table_types Alternera.Partition.Naming.table_types()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"tenant_id" => tenant_id}}) do
    with {:ok, tenant} <- get_tenant(tenant_id),
         :ok <- check_cleanup_interval(tenant) do
      cleanup_tenant(tenant)
      :ok
    else
      {:error, :tenant_not_found} ->
        Logger.warning("Tenant not found for cleanup", tenant_id: tenant_id)
        :ok

      {:skipped, reason} ->
        Logger.debug("Partition cleanup skipped", tenant_id: tenant_id, reason: reason)
        :ok

      # A skip that ends as `completed` is itself the last completed cleanup the
      # next tick finds. With a tick every hour, a cadence of two hours or more
      # would then never be reached, so an hourly tenant's skip is cancelled.
      {:skipped_hourly, reason} ->
        Logger.debug("Partition cleanup skipped", tenant_id: tenant_id, reason: reason)
        {:cancel, reason}

      {:error, reason} = error ->
        Logger.error("Partition cleanup failed", tenant_id: tenant_id, error: inspect(reason))
        error
    end
  end

  # The hourly tick: only the tenants whose partitions end every hour.
  def perform(%Oban.Job{args: %{"partition_interval" => "hour"}}) do
    if Alternera.Licensing.feature_enabled?(:advanced_retention) do
      schedule_tenants(where(Tenant, [t], t.partition_interval == :hour))
    else
      :ok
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

  @typedoc """
  What one tenant's pass did: partitions dropped, partitions whose drop
  failed, and dropped partitions whose body files could not all be deleted.
  """
  @type result :: %{
          dropped: non_neg_integer(),
          failed: non_neg_integer(),
          files_failed: non_neg_integer()
        }

  @doc """
  Drops every partition of `tenant` that its retention has expired, across
  all table types, and deletes each dropped partition's body files.

  The scheduled job calls this once the tenant's cleanup interval has
  elapsed; a manual cleanup (`DataCleanupWorker` with `manual_trigger`)
  calls it straight away, because a changed retention is exactly what the
  operator wants applied now. Failures are logged where they happen and
  counted in the result.
  """
  @spec cleanup_tenant(Tenant.t()) :: result()
  def cleanup_tenant(%Tenant{} = tenant) do
    start_time = System.monotonic_time(:millisecond)

    result =
      Enum.reduce(@table_types, %{dropped: 0, failed: 0, files_failed: 0}, fn table_type, acc ->
        Map.merge(acc, cleanup_table_type(table_type, tenant), fn _key, a, b -> a + b end)
      end)

    Logger.info(
      "Partition cleanup complete",
      tenant_id: tenant.id,
      dropped_partitions: result.dropped,
      failed_partitions: result.failed,
      partitions_with_file_failures: result.files_failed,
      elapsed_ms: System.monotonic_time(:millisecond) - start_time
    )

    result
  end

  @empty_result %{dropped: 0, failed: 0, files_failed: 0}

  # Cleanup partitions for a specific table type
  defp cleanup_table_type(table_type, tenant) do
    # Only process if the parent table exists
    if Manager.parent_table_exists?(table_type) do
      interval = Tenant.effective_partition_interval(tenant)
      {retention_value, retention_interval} = get_retention(table_type, tenant, interval)

      # 0 = keep forever: automatic time-based cleanup is disabled for this
      # table, and nothing else removes its rows.
      if retention_value <= 0 do
        @empty_result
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

            @empty_result
        end
      end
    else
      @empty_result
    end
  end

  # Table type base names for building retention field names
  @table_type_retention_keys %{
    http_exchanges: :http_exchanges,
    websocket_sessions: :websocket_sessions,
    websocket_messages: :websocket_sessions,
    pipeline_executions: :pipeline_executions,
    test_executions: :test_executions,
    # Spec 067: pipeline test runs go with test executions' retention.
    pipeline_test_runs: :test_executions,
    pipeline_test_results: :test_executions,
    passthrough_stats: :passthrough_stats,
    certificate_errors: :certificate_errors,
    performance_metrics: :performance_metrics,
    inbound_connections: :inbound_connections,
    outbound_connections: :outbound_connections
  }

  # Returns {retention_value, interval} for a table type.
  # The value's meaning depends on the interval: :hour = hours, :day = days,
  # :week = weeks, :month = months. `0` means keep forever (handled by the
  # caller). An hourly tenant's day partitions (`Naming.table_interval/2`) go by
  # hours too: each goes once the whole day is past them.
  # Per-table retention is the licensed `:advanced_retention` feature; without
  # it every table goes by `http_exchanges_retention`, in weeks
  # (`Tenant.effective_retention/2`).
  defp get_retention(table_type, tenant, interval) do
    base = Map.fetch!(@table_type_retention_keys, table_type)
    {Tenant.effective_retention(tenant, :"#{base}_retention"), interval}
  end

  defp cleanup_partitions(table_type, tenant_id, expired_partitions) do
    Enum.reduce(expired_partitions, @empty_result, fn partition, acc ->
      case drop_and_cleanup(table_type, tenant_id, partition, partition[:period]) do
        :ok -> %{acc | dropped: acc.dropped + 1}
        :files_failed -> %{acc | dropped: acc.dropped + 1, files_failed: acc.files_failed + 1}
        {:error, _} -> %{acc | failed: acc.failed + 1}
      end
    end)
  end

  defp drop_and_cleanup(table_type, tenant_id, _partition, %Period{} = period) do
    case Manager.drop_time_partition(table_type, tenant_id, period) do
      :ok ->
        files_result(FileCleanup.delete_period_files(table_type, tenant_id, period))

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
        files_result(FileCleanup.delete_week_files(table_type, tenant_id, year, week))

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

  # The partition is gone either way — that statement committed. A file
  # failure (FileCleanup has logged it) makes it a partial success.
  defp files_result(:ok), do: :ok
  defp files_result({:error, _reason}), do: :files_failed

  defp check_cleanup_interval(tenant) do
    # Cleanup-cadence tuning is the licensed `:advanced_retention` feature. On
    # the free tier the cadence is fixed at the default (1h), ignoring any stored
    # per-tenant value.
    interval_hours =
      if Alternera.Licensing.feature_enabled?(:advanced_retention) do
        tenant.cleanup_interval_hours || Defaults.cleanup_interval_hours()
      else
        Defaults.cleanup_interval_hours()
      end

    case get_last_successful_cleanup(tenant.id) do
      nil ->
        :ok

      last_cleanup_at ->
        hours_since_cleanup = DateTime.diff(DateTime.utc_now(), last_cleanup_at, :hour)
        hourly? = Tenant.effective_partition_interval(tenant) == :hour

        cond do
          hours_since_cleanup >= interval_hours ->
            :ok

          # The last run ended a little after its tick, so at this one the
          # interval is short by seconds and counts one hour less.
          hourly? and cleanup_due_within_tick?(last_cleanup_at, interval_hours) ->
            :ok

          true ->
            {if(hourly?, do: :skipped_hourly, else: :skipped),
             "last cleanup was #{hours_since_cleanup}h ago, interval is #{interval_hours}h"}
        end
    end
  end

  @tick_slack_minutes 10

  defp cleanup_due_within_tick?(last_cleanup_at, interval_hours) do
    DateTime.diff(DateTime.utc_now(), last_cleanup_at, :minute) + @tick_slack_minutes >=
      interval_hours * 60
  end

  defp get_last_successful_cleanup(tenant_id) do
    # Check Oban job history for last successful partition cleanup
    Oban.Job
    |> where([j], j.worker == ^"Alternera.Workers.PartitionCleanupWorker")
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
  def schedule_all_tenants, do: schedule_tenants(Tenant)

  defp schedule_tenants(query) do
    query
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

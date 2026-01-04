defmodule ReactiveProxy.Workers.PartitionCleanupWorker do
  @moduledoc """
  Oban worker for cleaning up expired partitions.

  Runs hourly per tenant to:
  1. Find partitions older than the tenant's http_exchanges_retention_weeks
  2. Drop each expired partition (instant database cleanup)
  3. Delete the week's file directory (instant file cleanup)

  ## Usage

  Enqueue a cleanup job for a specific tenant:

      %{tenant_id: "88db662f-..."}
      |> PartitionCleanupWorker.new()
      |> Oban.insert()

  """

  use Oban.Worker,
    queue: :cleanup,
    max_attempts: 3,
    unique: [period: 300, fields: [:args, :queue]]

  require Logger

  alias ReactiveProxy.Partition.Manager
  alias ReactiveProxy.Partition.FileCleanup
  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.Repo

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"tenant_id" => tenant_id} = args}) do
    is_manual = Map.get(args, "manual", false)
    start_time = System.monotonic_time(:millisecond)

    with {:ok, tenant} <- get_tenant(tenant_id),
         :ok <- check_cleanup_interval(tenant, is_manual),
         retention_weeks <- tenant.http_exchanges_retention_weeks,
         {:ok, expired} <- Manager.get_expired_partitions(tenant_id, retention_weeks) do
      dropped_count = cleanup_partitions(tenant_id, expired)

      elapsed = System.monotonic_time(:millisecond) - start_time

      Logger.info(
        "Partition cleanup complete",
        tenant_id: tenant_id,
        dropped_partitions: dropped_count,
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

  defp cleanup_partitions(tenant_id, expired_partitions) do
    expired_partitions
    |> Enum.reduce(0, fn %{year: year, week: week}, count ->
      # Drop database partition first
      case Manager.drop_partition(tenant_id, year, week) do
        :ok ->
          # Then delete files
          FileCleanup.delete_week_files(tenant_id, year, week)
          count + 1

        {:error, reason} ->
          Logger.error("Failed to drop partition",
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

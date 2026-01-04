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
  alias ReactiveProxy.Repo

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"tenant_id" => tenant_id}}) do
    start_time = System.monotonic_time(:millisecond)

    with {:ok, tenant} <- get_tenant(tenant_id),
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

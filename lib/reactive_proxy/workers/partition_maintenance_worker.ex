defmodule ReactiveProxy.Workers.PartitionMaintenanceWorker do
  @moduledoc """
  Oban worker for partition maintenance tasks.

  Runs daily to:
  1. Ensure tenant partitions exist for all active tenants
  2. Create week partitions for the next 4 weeks
  3. Move any misrouted rows from the default partition to correct partitions

  ## Usage

  Enqueue a maintenance job:

      PartitionMaintenanceWorker.new(%{})
      |> Oban.insert()

  Or schedule for all tenants (typically called by Oban cron):

      PartitionMaintenanceWorker.run_maintenance()
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: 3600, fields: [:queue]]

  require Logger

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Partition.Manager
  alias ReactiveProxy.Partition.Naming
  alias ReactiveProxy.Repo

  import Ecto.Query

  @weeks_ahead 4

  @impl Oban.Worker
  def perform(%Oban.Job{args: _args}) do
    start_time = System.monotonic_time(:millisecond)

    if Manager.parent_table_exists?() do
      run_maintenance()
      elapsed = System.monotonic_time(:millisecond) - start_time

      Logger.info("Partition maintenance complete", elapsed_ms: elapsed)
      :ok
    else
      Logger.info("Partitioned table does not exist yet, skipping maintenance")
      :ok
    end
  end

  @doc """
  Runs maintenance for all active tenants.

  Can be called directly for manual maintenance.
  """
  @spec run_maintenance() :: :ok
  def run_maintenance do
    tenants = get_active_tenants()

    Logger.info("Starting partition maintenance", tenant_count: length(tenants))

    for tenant <- tenants do
      maintain_tenant(tenant)
    end

    # Move any misrouted rows from default partition
    move_misrouted_rows()

    :ok
  end

  @doc """
  Runs maintenance for a single tenant.
  """
  @spec maintain_tenant(Tenant.t() | String.t()) :: :ok | {:error, term()}
  def maintain_tenant(%Tenant{id: tenant_id}), do: maintain_tenant(tenant_id)

  def maintain_tenant(tenant_id) when is_binary(tenant_id) do
    with :ok <- Manager.create_tenant_partition(tenant_id),
         :ok <- Manager.ensure_future_partitions(tenant_id, @weeks_ahead) do
      Logger.debug("Partition maintenance complete for tenant", tenant_id: tenant_id)
      :ok
    else
      {:error, reason} = error ->
        Logger.error("Partition maintenance failed for tenant",
          tenant_id: tenant_id,
          error: inspect(reason)
        )

        error
    end
  end

  @doc """
  Moves misrouted rows from the default partition to their correct partitions.

  Rows end up in the default partition when:
  - A tenant partition didn't exist at insertion time
  - The tenant_id was unknown

  This function creates missing partitions and moves rows in batches.
  """
  @spec move_misrouted_rows() :: {:ok, integer()} | {:error, term()}
  def move_misrouted_rows do
    # Find distinct tenant_ids in the default partition
    sql = """
    SELECT DISTINCT tenant_id,
           DATE_PART('isoyear', requested_at)::integer AS year,
           DATE_PART('week', requested_at)::integer AS week
    FROM http_exchanges_default
    LIMIT 1000
    """

    case Repo.query(sql) do
      {:ok, %{rows: []}} ->
        {:ok, 0}

      {:ok, %{rows: rows}} ->
        moved = move_rows_for_partitions(rows)
        Logger.info("Moved misrouted rows from default partition", count: moved)
        {:ok, moved}

      {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} ->
        # Default partition doesn't exist, nothing to do
        {:ok, 0}

      {:error, reason} = error ->
        Logger.error("Failed to query default partition: #{inspect(reason)}")
        error
    end
  end

  # Private helpers

  defp get_active_tenants do
    Tenant
    |> where([t], t.disabled == false)
    |> Repo.all()
  end

  defp move_rows_for_partitions(rows) do
    rows
    |> Enum.reduce(0, fn [tenant_id, year, week], count ->
      case move_partition_rows(tenant_id, trunc(year), trunc(week)) do
        {:ok, moved} -> count + moved
        {:error, _} -> count
      end
    end)
  end

  defp move_partition_rows(tenant_id, year, week) do
    # Ensure partitions exist
    with :ok <- Manager.create_tenant_partition(tenant_id),
         :ok <- Manager.create_week_partition(tenant_id, year, week) do
      # Move rows from default to correct partition
      # We use INSERT ... SELECT ... ON CONFLICT DO NOTHING to handle any edge cases
      # Then delete the moved rows
      week_start = Naming.week_start_date(year, week)
      week_end = Date.add(week_start, 7)

      # Count rows first
      count_sql = """
      SELECT COUNT(*)
      FROM http_exchanges_default
      WHERE tenant_id = $1
        AND requested_at >= $2
        AND requested_at < $3
      """

      case Repo.query(count_sql, [tenant_id, week_start, week_end]) do
        {:ok, %{rows: [[0]]}} ->
          {:ok, 0}

        {:ok, %{rows: [[row_count]]}} ->
          # Move rows in batches
          move_sql = """
          WITH moved AS (
            DELETE FROM http_exchanges_default
            WHERE id IN (
              SELECT id FROM http_exchanges_default
              WHERE tenant_id = $1
                AND requested_at >= $2
                AND requested_at < $3
              LIMIT 1000
            )
            RETURNING *
          )
          INSERT INTO http_exchanges_partitioned
          SELECT * FROM moved
          ON CONFLICT (id, tenant_id, requested_at) DO NOTHING
          """

          # Execute in batches until done
          batch_count = move_rows_in_batches(move_sql, [tenant_id, week_start, week_end], 0)
          {:ok, max(batch_count, row_count)}

        {:error, _} = error ->
          error
      end
    end
  end

  defp move_rows_in_batches(sql, params, total_moved) do
    case Repo.query(sql, params) do
      {:ok, %{num_rows: 0}} ->
        total_moved

      {:ok, %{num_rows: moved}} when moved > 0 ->
        move_rows_in_batches(sql, params, total_moved + moved)

      _ ->
        total_moved
    end
  end
end

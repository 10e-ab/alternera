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

  # All partitioned table types
  @table_types [
    :http_exchanges,
    :websocket_sessions,
    :websocket_messages,
    :rule_executions,
    :test_executions,
    :passthrough_stats,
    :certificate_errors,
    :performance_metrics
  ]

  @impl Oban.Worker
  def perform(%Oban.Job{args: _args}) do
    start_time = System.monotonic_time(:millisecond)

    # Check if at least one partitioned table exists
    if Enum.any?(@table_types, &Manager.parent_table_exists?/1) do
      run_maintenance()
      elapsed = System.monotonic_time(:millisecond) - start_time

      Logger.info("Partition maintenance complete", elapsed_ms: elapsed)
      :ok
    else
      Logger.info("No partitioned tables exist yet, skipping maintenance")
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
    # Maintain partitions for all table types
    results =
      for table_type <- @table_types do
        if Manager.parent_table_exists?(table_type) do
          with :ok <- Manager.create_tenant_partition(table_type, tenant_id),
               :ok <- Manager.ensure_future_partitions(table_type, tenant_id, @weeks_ahead) do
            :ok
          else
            {:error, reason} ->
              Logger.error("Partition maintenance failed for tenant",
                tenant_id: tenant_id,
                table_type: table_type,
                error: inspect(reason)
              )

              {:error, reason}
          end
        else
          :ok
        end
      end

    if Enum.all?(results, &(&1 == :ok)) do
      Logger.debug("Partition maintenance complete for tenant", tenant_id: tenant_id)
      :ok
    else
      {:error, :partial_failure}
    end
  end

  @doc """
  Moves misrouted rows from the default partition to their correct partitions.

  Rows end up in the default partition when:
  - A tenant partition didn't exist at insertion time
  - The tenant_id was unknown

  This function creates missing partitions and moves rows in batches.
  Handles all partitioned table types.
  """
  @spec move_misrouted_rows() :: {:ok, integer()} | {:error, term()}
  def move_misrouted_rows do
    total_moved =
      Enum.reduce(@table_types, 0, fn table_type, acc ->
        if Manager.parent_table_exists?(table_type) do
          case move_misrouted_rows_for_table(table_type) do
            {:ok, count} -> acc + count
            {:error, _} -> acc
          end
        else
          acc
        end
      end)

    {:ok, total_moved}
  end

  @doc """
  Moves misrouted rows for a specific table type.
  """
  @spec move_misrouted_rows_for_table(atom()) :: {:ok, integer()} | {:error, term()}
  def move_misrouted_rows_for_table(table_type) do
    default_table = Naming.default_partition(table_type)
    timestamp_col = timestamp_column_for(table_type)

    # Cast tenant_id to text to get proper UUID string format
    # Without this, PostgreSQL returns raw 16-byte binary which corrupts SQL when interpolated
    sql = """
    SELECT DISTINCT tenant_id::text,
           DATE_PART('isoyear', #{timestamp_col})::integer AS year,
           DATE_PART('week', #{timestamp_col})::integer AS week
    FROM #{default_table}
    LIMIT 1000
    """

    case Repo.query(sql) do
      {:ok, %{rows: []}} ->
        {:ok, 0}

      {:ok, %{rows: rows}} ->
        moved = move_rows_for_partitions(table_type, rows)
        Logger.info("Moved misrouted rows from #{default_table}", count: moved)
        {:ok, moved}

      {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} ->
        # Default partition doesn't exist, nothing to do
        {:ok, 0}

      {:error, reason} = error ->
        Logger.error("Failed to query #{default_table}: #{inspect(reason)}")
        error
    end
  end

  # Returns the timestamp column name for each table type
  defp timestamp_column_for(:http_exchanges), do: "requested_at"
  defp timestamp_column_for(:websocket_sessions), do: "connected_at"
  defp timestamp_column_for(:websocket_messages), do: "timestamp"
  defp timestamp_column_for(:rule_executions), do: "inserted_at"
  defp timestamp_column_for(:test_executions), do: "inserted_at"
  defp timestamp_column_for(:passthrough_stats), do: "period_start"
  defp timestamp_column_for(:certificate_errors), do: "occurred_at"
  defp timestamp_column_for(:performance_metrics), do: "snapshot_at"

  # Private helpers

  defp get_active_tenants do
    Tenant
    |> where([t], t.disabled == false)
    |> Repo.all()
  end

  defp move_rows_for_partitions(table_type, rows) do
    rows
    |> Enum.reduce(0, fn [tenant_id, year, week], count ->
      case move_partition_rows(table_type, tenant_id, trunc(year), trunc(week)) do
        {:ok, moved} -> count + moved
        {:error, _} -> count
      end
    end)
  end

  defp move_partition_rows(table_type, tenant_id, year, week) do
    # Ensure partitions exist
    with :ok <- Manager.create_tenant_partition(table_type, tenant_id),
         :ok <- Manager.create_week_partition(table_type, tenant_id, year, week) do
      # Move rows from default to correct partition
      # We use INSERT ... SELECT ... ON CONFLICT DO NOTHING to handle any edge cases
      # Then delete the moved rows
      week_start = Naming.week_start_date(year, week)
      week_end = Date.add(week_start, 7)

      default_table = Naming.default_partition(table_type)
      parent_table = Naming.parent_table(table_type)
      timestamp_col = timestamp_column_for(table_type)

      # Count rows first
      count_sql = """
      SELECT COUNT(*)
      FROM #{default_table}
      WHERE tenant_id = $1
        AND #{timestamp_col} >= $2
        AND #{timestamp_col} < $3
      """

      case Repo.query(count_sql, [tenant_id, week_start, week_end]) do
        {:ok, %{rows: [[0]]}} ->
          {:ok, 0}

        {:ok, %{rows: [[row_count]]}} ->
          # Move rows in batches
          move_sql = """
          WITH moved AS (
            DELETE FROM #{default_table}
            WHERE id IN (
              SELECT id FROM #{default_table}
              WHERE tenant_id = $1
                AND #{timestamp_col} >= $2
                AND #{timestamp_col} < $3
              LIMIT 1000
            )
            RETURNING *
          )
          INSERT INTO #{parent_table}
          SELECT * FROM moved
          ON CONFLICT (id, tenant_id, #{timestamp_col}) DO NOTHING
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

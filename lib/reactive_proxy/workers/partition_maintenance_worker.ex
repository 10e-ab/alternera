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
  alias ReactiveProxy.Partition.Period
  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Repo

  import Ecto.Query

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

    # Move misrouted rows FIRST - rows in the top-level default partition
    # block creation of new tenant partitions (PostgreSQL check_violation).
    #
    # This is best-effort: it must never abort the run, because creating
    # future partitions (below) is what prevents new traffic from piling into
    # the default partitions in the first place. If moving raises, log and
    # continue so partition creation still happens.
    try do
      move_misrouted_rows()
    rescue
      error ->
        Logger.error(
          "move_misrouted_rows failed, continuing with partition creation: " <>
            Exception.format(:error, error, __STACKTRACE__)
        )
    end

    for tenant <- tenants do
      maintain_tenant(tenant)
    end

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
          maintain_table_for_tenant(table_type, tenant_id)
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

  defp maintain_table_for_tenant(table_type, tenant_id) do
    interval = get_tenant_interval(tenant_id)
    periods_ahead = Period.default_periods_ahead(interval)

    case Manager.create_tenant_partition(table_type, tenant_id) do
      :ok ->
        with :ok <- Manager.create_default_partition(table_type, tenant_id) do
          Manager.ensure_future_periods(table_type, tenant_id, interval, periods_ahead)
        end

      {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} ->
        # Rows exist in the top-level default partition for this tenant.
        # Move them out first, then retry partition creation.
        Logger.warning(
          "Default partition has rows for tenant #{tenant_id} in #{table_type}, moving before retry"
        )

        case move_misrouted_rows_for_table(table_type) do
          {:ok, _count} ->
            with :ok <- Manager.create_tenant_partition(table_type, tenant_id),
                 :ok <- Manager.create_default_partition(table_type, tenant_id),
                 :ok <-
                   Manager.ensure_future_periods(
                     table_type,
                     tenant_id,
                     interval,
                     periods_ahead
                   ) do
              :ok
            else
              {:error, reason} ->
                Logger.error("Partition maintenance failed for tenant after row migration",
                  tenant_id: tenant_id,
                  table_type: table_type,
                  error: inspect(reason)
                )

                {:error, reason}
            end

          {:error, reason} ->
            Logger.error("Failed to move misrouted rows for #{table_type}: #{inspect(reason)}")
            {:error, reason}
        end

      {:error, reason} ->
        Logger.error("Partition maintenance failed for tenant",
          tenant_id: tenant_id,
          table_type: table_type,
          error: inspect(reason)
        )

        {:error, reason}
    end
  end

  # Cache tenant interval lookups per maintenance run
  defp get_tenant_interval(tenant_id) do
    case Repo.get(Tenant, tenant_id) do
      %Tenant{partition_interval: interval} when interval in [:day, :week, :month] -> interval
      _ -> :week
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

    # Query distinct tenant/date groups from the default partition.
    # For most tables, extract date from UUIDv7 id (encodes insertion time).
    # For passthrough_stats, use period_start instead — aggregate records have
    # IDs encoding creation time, not the period they represent.
    date_expr =
      if table_type == :passthrough_stats do
        "period_start::date"
      else
        "uuid_extract_timestamp(id)::date"
      end

    sql = """
    SELECT DISTINCT tenant_id::text,
           #{date_expr} AS row_date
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

  # Private helpers

  defp get_active_tenants do
    Tenant
    |> where([t], t.disabled == false)
    |> Repo.all()
  end

  defp move_rows_for_partitions(table_type, rows) do
    # Group rows by {tenant_id, period} based on tenant's interval
    rows
    |> Enum.group_by(fn [tenant_id, _date] -> tenant_id end)
    |> Enum.reduce(0, fn {tenant_id, tenant_rows}, count ->
      interval = get_tenant_interval(tenant_id)

      # Rows whose date could not be derived (non-UUIDv7 id, or a null
      # period_start) yield a nil date. They cannot be assigned to a time
      # period, so they cannot be moved — skip them instead of crashing the
      # whole maintenance run (a single such "poison pill" row previously
      # raised FunctionClauseError in Period.from_date/2 and blocked all
      # future-partition creation).
      {datable_rows, undatable_rows} =
        Enum.split_with(tenant_rows, fn [_tid, date] -> not is_nil(date) end)

      if undatable_rows != [] do
        Logger.warning(
          "Skipping #{length(undatable_rows)} misrouted #{table_type} rows for tenant " <>
            "#{tenant_id} with no extractable date (non-UUIDv7 id or null period)"
        )
      end

      # Get unique periods for this tenant
      periods =
        datable_rows
        |> Enum.map(fn [_tid, date] -> Period.from_date(interval, date) end)
        |> Enum.uniq_by(& &1.start_date)

      Enum.reduce(periods, count, fn period, acc ->
        case move_partition_rows(table_type, tenant_id, period) do
          {:ok, moved} -> acc + moved
          {:error, _} -> acc
        end
      end)
    end)
  end

  defp move_partition_rows(table_type, tenant_id, %Period{} = period) do
    default_table = Naming.default_partition(table_type)
    parent_table = Naming.parent_table(table_type)

    {range_start, range_end} = Period.date_range(period)

    # Convert string UUIDs to binary for Postgrex parameterized queries. These
    # are passed as bound params ($2/$3) against a uuid column, so they must be
    # 16-byte binaries — not the string form returned by UUIDv7.from_date/1.
    {:ok, uuid_start} = Ecto.UUID.dump(UUIDv7.from_date(range_start))
    {:ok, uuid_end} = Ecto.UUID.dump(UUIDv7.from_date(range_end))
    {:ok, tenant_uuid_binary} = Ecto.UUID.dump(tenant_id)

    # Check if rows exist in the default partition for this tenant/period
    count_sql = """
    SELECT COUNT(*)
    FROM #{default_table}
    WHERE tenant_id = $1
      AND id >= $2::uuid
      AND id < $3::uuid
    """

    case Repo.query(count_sql, [tenant_uuid_binary, uuid_start, uuid_end]) do
      {:ok, %{rows: [[0]]}} ->
        # No rows to move, just ensure partitions exist
        with :ok <- Manager.create_tenant_partition(table_type, tenant_id),
             :ok <- Manager.create_time_partition(table_type, tenant_id, period) do
          {:ok, 0}
        end

      {:ok, %{rows: [[row_count]]}} ->
        # Rows exist - must move them before creating partition
        Logger.info(
          "Moving #{row_count} rows from #{default_table} for tenant #{tenant_id} period #{Period.name_suffix(period)}"
        )

        move_rows_via_temp_table(
          table_type,
          tenant_id,
          tenant_uuid_binary,
          period,
          default_table,
          parent_table,
          uuid_start,
          uuid_end
        )

      {:error, _} = error ->
        error
    end
  end

  @batch_size 10_000
  # Max rows to process per maintenance run to avoid timeouts
  @max_rows_per_run 500_000

  # Moves rows by using a staging table to avoid partition constraint violations
  # Strategy: batched move to staging -> create partitions -> insert back
  defp move_rows_via_temp_table(
         table_type,
         tenant_id,
         tenant_uuid_binary,
         %Period{} = period,
         default_table,
         parent_table,
         uuid_start,
         uuid_end
       ) do
    staging_table = "partition_staging_#{:erlang.unique_integer([:positive])}"

    try do
      # 1. Create staging table with same schema (not TEMP so we control the lifecycle)
      create_staging_sql = """
      CREATE TABLE #{staging_table} (LIKE #{default_table} INCLUDING ALL)
      """

      case Repo.query(create_staging_sql) do
        {:ok, _} ->
          Logger.debug("Created staging table #{staging_table}")

          # 2. Move rows in batches from default to staging
          total_moved =
            move_to_staging_in_batches(
              default_table,
              staging_table,
              tenant_uuid_binary,
              uuid_start,
              uuid_end,
              0
            )

          Logger.info("Moved #{total_moved} rows to staging table for tenant #{tenant_id}")

          # 3. Create partitions (now that default is cleared for this tenant/period)
          with :ok <- Manager.create_tenant_partition(table_type, tenant_id),
               :ok <- Manager.create_time_partition(table_type, tenant_id, period) do
            # 4. Insert from staging to parent (routes to new partition)
            insert_back_count =
              insert_from_staging_in_batches(
                staging_table,
                parent_table,
                0
              )

            Logger.info(
              "Moved #{insert_back_count} rows to partition for tenant #{tenant_id} period #{Period.name_suffix(period)}"
            )

            {:ok, insert_back_count}
          else
            {:error, reason} ->
              Logger.error("Failed to create partition: #{inspect(reason)}")
              {:error, reason}
          end

        {:error, reason} ->
          Logger.error("Failed to create staging table: #{inspect(reason)}")
          {:error, reason}
      end
    after
      # Always cleanup staging table
      Repo.query("DROP TABLE IF EXISTS #{staging_table}")
    end
  end

  # Move rows from default to staging in batches
  # Stops when @max_rows_per_run is reached to avoid timeouts
  defp move_to_staging_in_batches(
         default_table,
         staging_table,
         tenant_uuid_binary,
         uuid_start,
         uuid_end,
         total_moved
       ) do
    # Stop if we've reached the per-run limit
    if total_moved >= @max_rows_per_run do
      Logger.info("Reached max rows per run limit (#{@max_rows_per_run}), stopping batch")
      total_moved
    else
      # Use CTE to atomically delete and insert in one query
      move_sql = """
      WITH moved AS (
        DELETE FROM #{default_table}
        WHERE id IN (
          SELECT id FROM #{default_table}
          WHERE tenant_id = $1
            AND id >= $2::uuid
            AND id < $3::uuid
          LIMIT #{@batch_size}
        )
        RETURNING *
      )
      INSERT INTO #{staging_table}
      SELECT * FROM moved
      """

      case Repo.query(move_sql, [tenant_uuid_binary, uuid_start, uuid_end], timeout: 60_000) do
        {:ok, %{num_rows: 0}} ->
          total_moved

        {:ok, %{num_rows: moved}} ->
          new_total = total_moved + moved
          Logger.debug("Moved batch of #{moved} rows to staging (total: #{new_total})")

          move_to_staging_in_batches(
            default_table,
            staging_table,
            tenant_uuid_binary,
            uuid_start,
            uuid_end,
            new_total
          )

        {:error, reason} ->
          Logger.error("Failed to move batch to staging: #{inspect(reason)}")
          total_moved
      end
    end
  end

  # Insert rows from staging back to parent in batches
  defp insert_from_staging_in_batches(staging_table, parent_table, total_inserted) do
    # Use CTE to atomically delete from staging and insert to parent
    insert_sql = """
    WITH batch AS (
      DELETE FROM #{staging_table}
      WHERE id IN (
        SELECT id FROM #{staging_table}
        LIMIT #{@batch_size}
      )
      RETURNING *
    )
    INSERT INTO #{parent_table}
    SELECT * FROM batch
    ON CONFLICT (tenant_id, id) DO NOTHING
    """

    case Repo.query(insert_sql, [], timeout: 60_000) do
      {:ok, %{num_rows: 0}} ->
        total_inserted

      {:ok, %{num_rows: inserted}} ->
        Logger.debug(
          "Inserted batch of #{inserted} rows from staging (total: #{total_inserted + inserted})"
        )

        insert_from_staging_in_batches(
          staging_table,
          parent_table,
          total_inserted + inserted
        )

      {:error, reason} ->
        Logger.error("Failed to insert batch from staging: #{inspect(reason)}")
        total_inserted
    end
  end
end

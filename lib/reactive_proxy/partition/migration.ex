defmodule ReactiveProxy.Partition.Migration do
  @moduledoc """
  Migrates historical data from http_exchanges_legacy to http_exchanges (partitioned).

  Run AFTER the cutover migration has renamed the tables:

      # 1. Stop the app
      # 2. Run cutover migration: mix ecto.migrate
      # 3. Run data migration:
      ReactiveProxy.Partition.Migration.run()
      # 4. Start the app

  Or migrate a specific tenant:

      ReactiveProxy.Partition.Migration.migrate_tenant("88db662f-...")

  Progress is logged. The migration is resumable - rerunning will skip
  already-migrated rows (using ON CONFLICT DO NOTHING).
  """

  require Logger

  alias ReactiveProxy.Partition.Manager
  alias ReactiveProxy.Partition.Naming
  alias ReactiveProxy.Repo

  @batch_size 5000
  @progress_interval 10_000
  @legacy_table "http_exchanges_legacy"
  @partitioned_table "http_exchanges"

  @doc """
  Runs the full migration for all tenants.

  Returns {:ok, stats} with migration statistics.
  """
  @spec run(keyword()) :: {:ok, map()} | {:error, term()}
  def run(opts \\ []) do
    batch_size = Keyword.get(opts, :batch_size, @batch_size)

    Logger.info("Starting partition migration", batch_size: batch_size)
    start_time = System.monotonic_time(:second)

    # Get all distinct tenant_ids from old table
    case get_tenant_ids() do
      {:ok, tenant_ids} ->
        stats =
          tenant_ids
          |> Enum.reduce(%{tenants: 0, rows: 0, errors: []}, fn tenant_id, acc ->
            case migrate_tenant(tenant_id, batch_size: batch_size) do
              {:ok, count} ->
                %{acc | tenants: acc.tenants + 1, rows: acc.rows + count}

              {:error, reason} ->
                %{acc | errors: [{tenant_id, reason} | acc.errors]}
            end
          end)

        elapsed = System.monotonic_time(:second) - start_time

        Logger.info("Partition migration complete",
          tenants: stats.tenants,
          rows: stats.rows,
          elapsed_seconds: elapsed,
          errors: length(stats.errors)
        )

        {:ok, Map.put(stats, :elapsed_seconds, elapsed)}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Migrates all data for a specific tenant.

  Creates the tenant partition and week partitions as needed.
  """
  @spec migrate_tenant(String.t(), keyword()) :: {:ok, integer()} | {:error, term()}
  def migrate_tenant(tenant_id, opts \\ []) when is_binary(tenant_id) do
    batch_size = Keyword.get(opts, :batch_size, @batch_size)

    Logger.info("Migrating tenant", tenant_id: tenant_id)

    with :ok <- Manager.create_tenant_partition(tenant_id),
         {:ok, weeks} <- get_tenant_weeks(tenant_id),
         {:ok, count} <- migrate_weeks(tenant_id, weeks, batch_size) do
      Logger.info("Tenant migration complete", tenant_id: tenant_id, rows: count)
      {:ok, count}
    end
  end

  @doc """
  Returns migration progress statistics.
  """
  @spec progress() :: {:ok, map()} | {:error, term()}
  def progress do
    old_count_sql = "SELECT COUNT(*) FROM #{@legacy_table}"
    new_count_sql = "SELECT COUNT(*) FROM #{@partitioned_table}"

    with {:ok, %{rows: [[old_count]]}} <- Repo.query(old_count_sql),
         {:ok, %{rows: [[new_count]]}} <- Repo.query(new_count_sql) do
      {:ok,
       %{
         legacy_table_rows: old_count,
         partitioned_table_rows: new_count,
         migrated_percent:
           if(old_count > 0, do: Float.round(new_count / old_count * 100, 1), else: 100.0)
       }}
    end
  end

  # Private helpers

  defp get_tenant_ids do
    # Cast to text to get formatted UUID strings instead of binary
    sql = "SELECT DISTINCT tenant_id::text FROM #{@legacy_table} ORDER BY tenant_id"

    case Repo.query(sql) do
      {:ok, %{rows: rows}} ->
        {:ok, Enum.map(rows, fn [id] -> id end)}

      {:error, reason} = error ->
        Logger.error("Failed to get tenant IDs from legacy table: #{inspect(reason)}")
        error
    end
  end

  defp get_tenant_weeks(tenant_id) do
    # Convert string UUID to binary for Postgrex
    {:ok, tenant_uuid_binary} = Ecto.UUID.dump(tenant_id)

    sql = """
    SELECT DISTINCT
      DATE_PART('isoyear', requested_at)::integer AS year,
      DATE_PART('week', requested_at)::integer AS week
    FROM #{@legacy_table}
    WHERE tenant_id = $1
    ORDER BY year, week
    """

    case Repo.query(sql, [tenant_uuid_binary]) do
      {:ok, %{rows: rows}} ->
        weeks = Enum.map(rows, fn [year, week] -> {trunc(year), trunc(week)} end)
        {:ok, weeks}

      {:error, reason} = error ->
        Logger.error("Failed to get tenant weeks for tenant #{tenant_id}: #{inspect(reason)}")
        error
    end
  end

  defp migrate_weeks(tenant_id, weeks, batch_size) do
    total =
      weeks
      |> Enum.reduce(0, fn {year, week}, count ->
        case migrate_week(tenant_id, year, week, batch_size) do
          {:ok, migrated} -> count + migrated
          {:error, _} -> count
        end
      end)

    {:ok, total}
  end

  defp migrate_week(tenant_id, year, week, batch_size) do
    # Ensure week partition exists
    with :ok <- Manager.create_week_partition(tenant_id, year, week) do
      week_start = Naming.week_start_date(year, week)
      week_end = Date.add(week_start, 7)

      # Convert dates to DateTimes at midnight UTC for the timestamp comparison
      week_start_dt = DateTime.new!(week_start, ~T[00:00:00], "Etc/UTC")
      week_end_dt = DateTime.new!(week_end, ~T[00:00:00], "Etc/UTC")

      migrate_week_batches(tenant_id, week_start_dt, week_end_dt, batch_size, 0)
    end
  end

  defp migrate_week_batches(tenant_id, week_start, week_end, batch_size, _offset) do
    # Convert string UUID to binary for Postgrex
    {:ok, tenant_uuid_binary} = Ecto.UUID.dump(tenant_id)

    # First check how many rows we need to migrate vs already migrated
    count_legacy_sql = """
    SELECT COUNT(*) FROM #{@legacy_table}
    WHERE tenant_id = $1
      AND requested_at >= $2
      AND requested_at < $3
    """

    count_new_sql = """
    SELECT COUNT(*) FROM #{@partitioned_table}
    WHERE tenant_id = $1
      AND requested_at >= $2
      AND requested_at < $3
    """

    {:ok, %{rows: [[total_legacy]]}} =
      Repo.query(count_legacy_sql, [tenant_uuid_binary, week_start, week_end])

    {:ok, %{rows: [[total_new]]}} =
      Repo.query(count_new_sql, [tenant_uuid_binary, week_start, week_end])

    if total_new >= total_legacy do
      # Already fully migrated
      {:ok, total_new}
    else
      # Use keyset pagination for O(n) batching instead of OFFSET which is O(n²).
      # Track last (requested_at, id) from previous batch to skip already-migrated rows.
      migrate_week_keyset(
        tenant_id,
        tenant_uuid_binary,
        week_start,
        week_end,
        batch_size,
        nil,
        nil,
        0
      )
    end
  end

  defp migrate_week_keyset(
         tenant_id,
         tenant_uuid_binary,
         week_start,
         week_end,
         batch_size,
         last_ts,
         last_id,
         total_migrated
       ) do
    # Build WHERE clause with keyset pagination
    {where_clause, params} =
      if last_ts && last_id do
        {"WHERE tenant_id = $1 AND requested_at >= $2 AND requested_at < $3 AND (requested_at, id) > ($5, $6)",
         [tenant_uuid_binary, week_start, week_end, batch_size, last_ts, last_id]}
      else
        {"WHERE tenant_id = $1 AND requested_at >= $2 AND requested_at < $3",
         [tenant_uuid_binary, week_start, week_end, batch_size]}
      end

    # First, get the last row of this batch for the next keyset cursor
    select_sql = """
    SELECT requested_at, id FROM #{@legacy_table}
    #{where_clause}
    ORDER BY requested_at, id
    LIMIT $4
    """

    case Repo.query(select_sql, params) do
      {:ok, %{rows: []}} ->
        {:ok, total_migrated}

      {:ok, %{rows: rows}} ->
        batch_count = length(rows)
        [new_last_ts, new_last_id] = List.last(rows)

        # Insert the batch
        insert_sql = """
        INSERT INTO #{@partitioned_table}
        SELECT * FROM #{@legacy_table}
        #{where_clause}
        ORDER BY requested_at, id
        LIMIT $4
        ON CONFLICT (tenant_id, id) DO NOTHING
        """

        case Repo.query(insert_sql, params) do
          {:ok, _} ->
            new_total = total_migrated + batch_count

            if rem(new_total, @progress_interval) < batch_size do
              Logger.debug("Migration progress",
                tenant_id: tenant_id,
                week: "#{week_start}",
                rows: new_total
              )
            end

            if batch_count < batch_size do
              {:ok, new_total}
            else
              migrate_week_keyset(
                tenant_id,
                tenant_uuid_binary,
                week_start,
                week_end,
                batch_size,
                new_last_ts,
                new_last_id,
                new_total
              )
            end

          {:error, reason} = error ->
            Logger.error("Migration batch failed",
              tenant_id: tenant_id,
              week_start: week_start,
              error: inspect(reason)
            )

            error
        end

      {:error, reason} = error ->
        Logger.error("Migration select failed",
          tenant_id: tenant_id,
          week_start: week_start,
          error: inspect(reason)
        )

        error
    end
  end
end

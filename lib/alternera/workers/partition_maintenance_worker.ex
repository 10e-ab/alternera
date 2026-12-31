defmodule Alternera.Workers.PartitionMaintenanceWorker do
  @moduledoc """
  Oban worker for partition maintenance tasks.

  Runs every three hours to:
  1. Ensure tenant partitions exist for all active tenants
  2. Create period partitions ahead (48 hours, 28 days, 4 weeks or 2 months)
  3. Move any misrouted rows from the default partition to correct partitions

  ## Usage

  Enqueue a maintenance job:

      PartitionMaintenanceWorker.new(%{})
      |> Oban.insert()

  Or schedule for all tenants (typically called by Oban cron):

      PartitionMaintenanceWorker.run_maintenance()

  ## Staging tables

  Rows in a default partition block `CREATE TABLE … PARTITION OF` for any
  range that contains them, so they are moved out first: into a plain
  `partition_staging_<table_type>_<n>` table, then the partition is created,
  then the rows are inserted back through the parent, which routes them into
  it. Each step is its own statement, outside any transaction, so between the
  first and the last step the staging table is the only copy of those rows.

  A staging table is therefore dropped only when it is empty. When the
  insert back fails (a constraint, a timeout, a column change on the parent
  between the steps), or the partition cannot be created, the worker first
  inserts what it can back through the parent: with no partition for their
  range, that routes the rows to the default partition they came from, and
  the next run retries the move. Whatever is still in staging after that is
  kept, and logged at error level with the table name and row count. The
  next run starts with `recover_staging_tables/0`, which inserts every
  left-over staging table into its parent and drops it once empty, so a run
  that died half-way is recovered the same way. Recovery takes every
  staging table it finds, so a second run overlapping this one (a manual
  `move_misrouted_rows/0` beside the Oban job, which is unique per hour)
  can take a table this run still uses: the parent routes its rows to the
  new partition if it exists yet, else back to the default partition, and
  this run then drops an empty table. The emptiness check and the drop run
  in one transaction under an `ACCESS EXCLUSIVE` lock on the staging table,
  so a move into it cannot commit between the two: it lands first and the
  table is kept, or it waits and fails on the dropped table, leaving its
  rows in the default partition. Nothing is lost; at worst the move is
  retried on the next run.

  Keeping the table, rather than forcing the rows back into the default
  partition, is the safer choice because the insert back can fail for the
  same reason in either direction: once the tenant or period partition
  exists, the default partition's constraint refuses rows for that range,
  and a constraint that refuses a row on the parent refuses it everywhere.
  A kept table loses nothing and is retried every run.

  The insert back names its columns: the parent's current columns that the
  staging table also has. A column the parent gained since staging was
  created takes its default, and one it lost is left out with a warning, so
  a migration that adds or drops a column while rows sit in staging neither
  misaligns nor fails the copy.

  The one deliberate discard is a tenant deleted while its rows sat in
  staging: its rows are deleted, as `purge_unknown_tenant_rows/1` would.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    # Use Oban's default unique fields ([:worker, :args]) so the dedup check is
    # scoped to *this* worker. Specifying `fields: [:queue]` (without :worker)
    # caused cross-worker conflicts: when Oban.Plugins.Cron enqueued multiple
    # workers in the same :maintenance queue inside one transaction, the
    # second/third insert's unique check matched the first insert's row and
    # silently dropped them — sibling cron jobs never ran for weeks.
    unique: [period: 3600]

  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Partition.Manager
  alias Alternera.Partition.Naming
  alias Alternera.Partition.Period
  alias Alternera.Partition.UUIDv7
  alias Alternera.Repo

  import Ecto.Query

  # All partitioned table types
  @table_types Alternera.Partition.Naming.table_types()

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
    # block creation of new tenant partitions (PostgreSQL check_violation)
    move_misrouted_rows()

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
    interval = Naming.table_interval(table_type, get_tenant_interval(tenant_id))
    periods_ahead = Period.default_periods_ahead(interval)

    case Manager.create_tenant_partition_for_live_tenant(table_type, tenant_id) do
      {:error, :tenant_not_found} ->
        # Deleted since `get_active_tenants/0` snapshotted the list — creating
        # its partition now would resurrect the tenant's subtree.
        Logger.info("Skipping partition maintenance for deleted tenant #{tenant_id}")
        :ok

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
            with :ok <- Manager.create_tenant_partition_for_live_tenant(table_type, tenant_id),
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
              {:error, :tenant_not_found} ->
                Logger.info("Skipping partition maintenance for deleted tenant #{tenant_id}")
                :ok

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

  # Cache tenant interval lookups per maintenance run. The interval is fixed at
  # :week unless the tenant is licensed for :advanced_retention, so partition
  # creation here stays consistent with the cleanup worker.
  defp get_tenant_interval(tenant_id) do
    case Repo.get(Tenant, tenant_id) do
      %Tenant{} = tenant -> Tenant.effective_partition_interval(tenant)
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
    recover_staging_tables()

    total_moved =
      Enum.reduce(@table_types, 0, fn table_type, acc ->
        if Manager.parent_table_exists?(table_type) do
          # Once per table per run — move_misrouted_rows_for_table/1 is also
          # called from the per-tenant check_violation retry, and re-scanning /
          # re-warning about the same stranded rows on every retry would be
          # wasted work and log spam.
          warn_stranded_rows(table_type, Naming.default_partition(table_type))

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
    #
    # The date MUST be derived from `id`: since the 20260321171500 repartition,
    # every traffic table's sub-partitions are RANGE (id) with UUIDv7-derived
    # bounds, and `move_partition_rows/3` selects rows by an id range computed
    # from this date. Grouping by any other column (a previous revision used
    # `snapshot_at`/`period_start` for two tables) mislabels the period: a row
    # whose timestamp-period differs from its id-period gets an id-range sweep
    # that excludes it, so it is counted as "0 rows to move" and stays in the
    # default partition forever.
    #
    # Rows whose id is not UUIDv7 (`uuid_extract_timestamp` returns NULL) are
    # fundamentally unplaceable in the id-ranged partitions — they are filtered
    # here (Period.from_date/2 would crash on nil) and reported loudly once per
    # run by `warn_stranded_rows/2` (from `move_misrouted_rows/0`) so they
    # can't strand silently.
    date_expr = "uuid_extract_timestamp(id)::date"

    # Rows whose tenant no longer exists (a tenant deleted after a late retry
    # landed here) must NOT be re-homed — that would recreate the deleted
    # tenant's partition. Delete them and warn instead.
    purge_unknown_tenant_rows(default_table)

    sql = """
    SELECT DISTINCT tenant_id::text,
           #{date_expr} AS row_date
    FROM #{default_table}
    WHERE #{date_expr} IS NOT NULL
      AND tenant_id IN (SELECT id FROM tenants)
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

  defp purge_unknown_tenant_rows(default_table) do
    sql = "DELETE FROM #{default_table} WHERE tenant_id NOT IN (SELECT id FROM tenants)"

    case Repo.query(sql) do
      {:ok, %{num_rows: 0}} ->
        :ok

      {:ok, %{num_rows: count}} ->
        Logger.warning(
          "Deleted #{count} misrouted #{default_table} row(s) belonging to tenants that " <>
            "no longer exist (left behind by a tenant deletion)"
        )

      {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Failed to purge unknown-tenant rows from #{default_table}: #{inspect(reason)}"
        )
    end
  end

  # Rows with a non-UUIDv7 id (uuid_extract_timestamp returns NULL) cannot be
  # derived to a period and cannot live in the id-ranged partitions at all —
  # they sit in the default partition and block `create_time_partition` with
  # check_violation whenever a new partition's id range happens to contain
  # them. The mover has to skip them, but silently skipping turns that into an
  # invisible, permanent maintenance stall — so count and warn every run.
  # The fix for the source is minting UUIDv7 ids on every insert path (see
  # WebSocketSession / TestExecution primary keys).
  defp warn_stranded_rows(table_type, default_table) do
    sql = """
    SELECT tenant_id::text, COUNT(*)
    FROM #{default_table}
    WHERE uuid_extract_timestamp(id) IS NULL
    GROUP BY tenant_id
    """

    case Repo.query(sql) do
      {:ok, %{rows: []}} ->
        :ok

      {:ok, %{rows: rows}} ->
        Enum.each(rows, fn [tenant_id, count] ->
          Logger.warning(
            "#{count} misrouted #{table_type} row(s) for tenant #{tenant_id} have " <>
              "non-UUIDv7 ids and cannot be moved out of #{default_table} — they " <>
              "will block partition creation for overlapping id ranges until " <>
              "remediated (rewrite ids to UUIDv7 derived from their timestamp)"
          )
        end)

      {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} ->
        :ok

      {:error, reason} ->
        Logger.error("Failed to count stranded rows in #{default_table}: #{inspect(reason)}")
        :ok
    end
  end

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
      interval = Naming.table_interval(table_type, get_tenant_interval(tenant_id))

      # The unique periods for this tenant, in the groups that are moved together.
      # Hours go in one move: the tenant's partition cannot be created while the
      # default partition holds any row of the tenant, and its rows almost always
      # span more than one hour.
      moves =
        case interval do
          :hour ->
            [misrouted_hours(table_type, tenant_id)]

          interval ->
            tenant_rows
            |> Enum.map(fn [_tid, date] -> Period.from_date(interval, date) end)
            |> Enum.uniq_by(& &1.start_date)
            |> Enum.map(&[&1])
        end

      Enum.reduce(moves, count, fn periods, acc ->
        case move_partition_rows(table_type, tenant_id, periods) do
          {:ok, moved} -> acc + moved
          {:error, _} -> acc
        end
      end)
    end)
  end

  # The hours the tenant's rows in the default partition fall in. The dates
  # above are too coarse here: a partition for each hour of them would mostly
  # be created for hours without a row.
  defp misrouted_hours(table_type, tenant_id) do
    sql = """
    SELECT DISTINCT floor(extract(epoch FROM uuid_extract_timestamp(id)) / 3600)::bigint
    FROM #{Naming.default_partition(table_type)}
    WHERE tenant_id = $1
      AND uuid_extract_timestamp(id) IS NOT NULL
    ORDER BY 1
    LIMIT 1000
    """

    case Repo.query(sql, [Ecto.UUID.dump!(tenant_id)]) do
      {:ok, %{rows: rows}} ->
        Enum.map(rows, fn [hour] -> Period.new(:hour, DateTime.from_unix!(hour * 3600)) end)

      {:error, reason} ->
        Logger.error(
          "Failed to read the hours of misrouted #{table_type} rows for tenant #{tenant_id}: " <>
            inspect(reason)
        )

        []
    end
  end

  # Moves the rows from the start of the first period to the end of the last.
  defp move_partition_rows(_table_type, _tenant_id, []), do: {:ok, 0}

  defp move_partition_rows(table_type, tenant_id, periods) do
    default_table = Naming.default_partition(table_type)
    parent_table = Naming.parent_table(table_type)

    {range_start, _} = periods |> List.first() |> Period.time_range()
    {_, range_end} = periods |> List.last() |> Period.time_range()

    # Convert string UUIDs to 16-byte binaries — Postgrex strictly typechecks
    # `uuid` parameters and will reject the string form even with an `::uuid` cast.
    {:ok, tenant_uuid_binary} = Ecto.UUID.dump(tenant_id)
    {:ok, uuid_start} = Ecto.UUID.dump(UUIDv7.from_datetime(range_start))
    {:ok, uuid_end} = Ecto.UUID.dump(UUIDv7.from_datetime(range_end))

    # Check if rows exist in the default partition for this tenant/period
    count_sql = """
    SELECT COUNT(*)
    FROM #{default_table}
    WHERE tenant_id = $1
      AND id >= $2
      AND id < $3
    """

    case Repo.query(count_sql, [tenant_uuid_binary, uuid_start, uuid_end]) do
      {:ok, %{rows: [[0]]}} ->
        # No rows to move, just ensure partitions exist. The tenant may have
        # been deleted since the group SELECT above listed it — recreating its
        # partition here would leave an orphan subtree behind the delete.
        with :ok <- Manager.create_tenant_partition_for_live_tenant(table_type, tenant_id),
             :ok <- create_time_partitions(table_type, tenant_id, periods) do
          {:ok, 0}
        else
          {:error, :tenant_not_found} -> {:ok, 0}
          {:error, reason} -> {:error, reason}
        end

      {:ok, %{rows: [[row_count]]}} ->
        # Rows exist - must move them before creating partition
        Logger.info(
          "Moving #{row_count} rows from #{default_table} for tenant #{tenant_id} period #{period_names(periods)}"
        )

        move_rows_via_temp_table(
          table_type,
          tenant_id,
          tenant_uuid_binary,
          periods,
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

  @staging_prefix "partition_staging_"

  # Moves rows by using a staging table to avoid partition constraint violations
  # Strategy: batched move to staging -> create partitions -> insert back.
  # The staging table is dropped only once it is empty; see "Staging tables"
  # in the moduledoc.
  defp move_rows_via_temp_table(
         table_type,
         tenant_id,
         tenant_uuid_binary,
         periods,
         default_table,
         parent_table,
         uuid_start,
         uuid_end
       ) do
    staging_table = staging_table_name(table_type)

    # 1. Create staging table with same schema (not TEMP so we control the
    # lifecycle, and so a run that dies half-way leaves it for the next run)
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

        result =
          place_staged_rows(
            table_type,
            tenant_id,
            periods,
            staging_table,
            parent_table,
            total_moved
          )

        drop_staging_table_if_empty(staging_table, parent_table)
        result

      {:error, reason} ->
        Logger.error("Failed to create staging table: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp place_staged_rows(
         table_type,
         tenant_id,
         periods,
         staging_table,
         parent_table,
         total_moved
       ) do
    # 3. Create partitions (now that default is cleared for this tenant/period)
    with :ok <- Manager.create_tenant_partition_for_live_tenant(table_type, tenant_id),
         :ok <- create_time_partitions(table_type, tenant_id, periods) do
      # 4. Insert from staging to parent (routes to new partition)
      case insert_from_staging_in_batches(staging_table, parent_table) do
        {:ok, insert_back_count} ->
          Logger.info(
            "Moved #{insert_back_count} rows to partition for tenant #{tenant_id} period #{period_names(periods)}"
          )

          {:ok, insert_back_count}

        {:error, reason, _inserted} ->
          {:error, reason}
      end
    else
      {:error, :tenant_not_found} ->
        # Deleted while its rows sat in staging: recreating the partition
        # to re-home them would resurrect the tenant's subtree, and the
        # rows themselves are what `purge_unknown_tenant_rows/1` deletes.
        discard_staged_rows(staging_table, table_type, tenant_id, total_moved)
        {:ok, 0}

      {:error, reason} ->
        Logger.error("Failed to create partition: #{inspect(reason)}")

        # Put the rows back where they came from: with no partition for their
        # range, the parent routes them to the default partition again, and
        # the next run retries the move.
        case insert_from_staging_in_batches(staging_table, parent_table) do
          {:ok, restored} ->
            Logger.warning(
              "Returned #{restored} staged #{table_type} row(s) for tenant #{tenant_id} " <>
                "to #{parent_table} after the partition creation failed"
            )

          {:error, _reason, _restored} ->
            :ok
        end

        {:error, reason}
    end
  end

  defp create_time_partitions(table_type, tenant_id, periods) do
    Enum.reduce_while(periods, :ok, fn period, :ok ->
      case Manager.create_time_partition(table_type, tenant_id, period) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp period_names([period]), do: Period.name_suffix(period)

  defp period_names([first | _] = periods),
    do: "#{Period.name_suffix(first)} to #{Period.name_suffix(List.last(periods))}"

  defp discard_staged_rows(staging_table, table_type, tenant_id, total_moved) do
    case Repo.query("DELETE FROM #{staging_table}") do
      {:ok, _} ->
        Logger.warning(
          "Discarding #{total_moved} staged #{table_type} row(s) for deleted tenant #{tenant_id}"
        )

      {:error, reason} ->
        Logger.error(
          "Failed to discard staged #{table_type} rows for deleted tenant #{tenant_id} " <>
            "from #{staging_table}: #{inspect(reason)}"
        )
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
      # Use CTE to atomically delete and insert in one query.
      # All three params are pre-dumped to 16-byte UUID binaries in move_partition_rows/3.
      # Positional `SELECT *` is safe here: staging was created `LIKE` the
      # default partition, and a column change in between fails the statement
      # as a whole, leaving the batch in the default partition.
      move_sql = """
      WITH moved AS (
        DELETE FROM #{default_table}
        WHERE id IN (
          SELECT id FROM #{default_table}
          WHERE tenant_id = $1
            AND id >= $2
            AND id < $3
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

  # Insert rows from staging back to parent in batches, until staging is
  # empty or a batch fails. A failed batch is one statement, so its rows stay
  # in staging.
  defp insert_from_staging_in_batches(staging_table, parent_table) do
    case insert_columns(staging_table, parent_table) do
      {:ok, columns} ->
        insert_from_staging_in_batches(staging_table, parent_table, columns, 0)

      {:error, reason} ->
        {:error, reason, 0}
    end
  end

  defp insert_from_staging_in_batches(staging_table, parent_table, columns, total_inserted) do
    column_list = Enum.join(columns, ", ")

    # Use CTE to atomically delete from staging and insert to parent. The
    # explicit column list keeps a column added to or dropped from the parent
    # since staging was created from misaligning the copy. The loop runs on
    # the DELETE count: a batch whose rows all conflict inserts nothing but
    # still empties its share of staging.
    insert_sql = """
    WITH batch AS (
      DELETE FROM #{staging_table}
      WHERE id IN (
        SELECT id FROM #{staging_table}
        LIMIT #{@batch_size}
      )
      RETURNING *
    ), inserted AS (
      INSERT INTO #{parent_table} (#{column_list})
      SELECT #{column_list} FROM batch
      ON CONFLICT (tenant_id, id) DO NOTHING
      RETURNING 1
    )
    SELECT (SELECT COUNT(*) FROM batch), (SELECT COUNT(*) FROM inserted)
    """

    case Repo.query(insert_sql, [], timeout: 60_000) do
      {:ok, %{rows: [[0, _]]}} ->
        {:ok, total_inserted}

      {:ok, %{rows: [[taken, inserted]]}} ->
        if inserted < taken do
          Logger.warning(
            "Skipped #{taken - inserted} staged row(s) from #{staging_table} already " <>
              "present in #{parent_table} (same tenant_id and id)"
          )
        end

        Logger.debug(
          "Inserted batch of #{inserted} rows from staging (total: #{total_inserted + inserted})"
        )

        insert_from_staging_in_batches(
          staging_table,
          parent_table,
          columns,
          total_inserted + inserted
        )

      {:error, reason} ->
        Logger.error(
          "Failed to insert batch from #{staging_table} into #{parent_table}: #{inspect(reason)}"
        )

        {:error, reason, total_inserted}
    end
  end

  # The parent's current columns that staging also has, in the parent's
  # order. A column the parent gained since staging was created takes its
  # default; a column the parent lost is left out, with a warning, since its
  # values have nowhere to go.
  defp insert_columns(staging_table, parent_table) do
    sql = """
    SELECT a.attname,
           COALESCE(p.attgenerated = '', false) AS insertable,
           p.attname IS NOT NULL AS in_parent
    FROM pg_attribute a
    LEFT JOIN pg_attribute p
      ON p.attrelid = $2::text::regclass
     AND p.attname = a.attname
     AND p.attnum > 0
     AND NOT p.attisdropped
    WHERE a.attrelid = $1::text::regclass
      AND a.attnum > 0
      AND NOT a.attisdropped
    ORDER BY a.attnum
    """

    case Repo.query(sql, [staging_table, parent_table]) do
      {:ok, %{rows: rows}} ->
        dropped = for [name, _, false] <- rows, do: name

        if dropped != [] do
          Logger.warning(
            "Leaving out column(s) #{Enum.join(dropped, ", ")} of #{staging_table}: " <>
              "#{parent_table} no longer has them"
          )
        end

        {:ok, for([name, true, _] <- rows, do: quote_ident(name))}

      {:error, reason} = error ->
        Logger.error(
          "Failed to read the columns of #{staging_table} and #{parent_table}: #{inspect(reason)}"
        )

        error
    end
  end

  defp quote_ident(name), do: ~s("#{String.replace(name, ~s("), ~s(""))}")

  # Drops a staging table only once it is empty. A table that still holds
  # rows is kept and reported; `recover_staging_tables/0` retries it on the
  # next run.
  defp drop_staging_table_if_empty(staging_table, parent_table) do
    # The count and the drop run in one transaction under an ACCESS EXCLUSIVE
    # lock: an overlapping run's move into this table (or its recovery out of
    # it) either commits before the count, and the table is kept, or waits
    # for the lock and then fails on the dropped table, leaving its rows
    # where they were. Two separate statements let a move commit between
    # an empty count and the drop.
    result =
      Repo.transaction(
        fn ->
          with {:ok, _} <- Repo.query("LOCK TABLE #{staging_table} IN ACCESS EXCLUSIVE MODE"),
               {:ok, %{rows: [[count]]}} <- Repo.query("SELECT COUNT(*) FROM #{staging_table}") do
            drop_locked_staging_table(staging_table, count)
          else
            {:error, reason} -> Repo.rollback({:count, reason})
          end
        end,
        timeout: 120_000
      )

    case result do
      {:ok, :dropped} ->
        :ok

      {:ok, {:kept, count}} ->
        Logger.error(
          "Kept staging table #{staging_table} with #{count} row(s) that could not be " <>
            "inserted into #{parent_table}; the next partition maintenance run retries " <>
            "it. Recover by hand with INSERT INTO #{parent_table} (<columns>) " <>
            "SELECT <columns> FROM #{staging_table}"
        )

      {:error, {:drop, reason}} ->
        Logger.error("Failed to drop empty staging table #{staging_table}: #{inspect(reason)}")

      {:error, {:count, reason}} ->
        Logger.error(
          "Failed to count the rows left in staging table #{staging_table}, keeping it: " <>
            "#{inspect(reason)}"
        )
    end
  end

  defp drop_locked_staging_table(staging_table, 0) do
    case Repo.query("DROP TABLE #{staging_table}") do
      {:ok, _} -> :dropped
      {:error, reason} -> Repo.rollback({:drop, reason})
    end
  end

  defp drop_locked_staging_table(_staging_table, count), do: {:kept, count}

  defp staging_table_name(table_type) do
    "#{@staging_prefix}#{table_type}_#{:erlang.unique_integer([:positive])}"
  end

  @doc """
  Re-inserts the rows of staging tables a previous run left behind.

  A staging table survives a run when its rows could not be inserted back
  (see "Staging tables" in the moduledoc) or when the run died between moving
  rows out of the default partition and inserting them back. Its name carries
  the table type, `partition_staging_<table_type>_<n>`; each one is inserted
  into that type's parent and dropped once empty. A table whose name carries
  no known type is reported and left alone.
  """
  @spec recover_staging_tables() :: :ok
  def recover_staging_tables do
    sql = """
    SELECT relname
    FROM pg_class
    WHERE relkind = 'r'
      AND relname LIKE 'partition\\_staging\\_%'
      AND pg_table_is_visible(oid)
    ORDER BY relname
    """

    case Repo.query(sql) do
      {:ok, %{rows: rows}} ->
        Enum.each(rows, fn [staging_table] -> recover_staging_table(staging_table) end)

      {:error, reason} ->
        Logger.error("Failed to list left-over staging tables: #{inspect(reason)}")
    end

    :ok
  end

  defp recover_staging_table(staging_table) do
    case staging_table_type(staging_table) do
      {:ok, table_type} ->
        parent_table = Naming.parent_table(table_type)

        Logger.warning(
          "Found staging table #{staging_table} left by an earlier run, inserting its " <>
            "rows into #{parent_table}"
        )

        case insert_from_staging_in_batches(staging_table, parent_table) do
          {:ok, count} ->
            Logger.warning("Recovered #{count} row(s) from #{staging_table} into #{parent_table}")

          {:error, _reason, _count} ->
            :ok
        end

        drop_staging_table_if_empty(staging_table, parent_table)

      :error ->
        Logger.error(
          "Found staging table #{staging_table} whose name names no partitioned table " <>
            "type; leaving it for an operator to recover"
        )
    end
  end

  defp staging_table_type(@staging_prefix <> rest) do
    case Enum.find(@table_types, fn type -> Regex.match?(~r/\A#{type}_\d+\z/, rest) end) do
      nil -> :error
      table_type -> {:ok, table_type}
    end
  end

  defp staging_table_type(_name), do: :error
end

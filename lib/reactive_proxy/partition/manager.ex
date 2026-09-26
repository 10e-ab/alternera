defmodule ReactiveProxy.Partition.Manager do
  @moduledoc """
  Manages PostgreSQL table partitions for multiple table types.

  Supports the following table types:
  - `:http_exchanges` - HTTP request/response pairs (default)
  - `:websocket_sessions` - WebSocket connection sessions
  - `:websocket_messages` - Individual WebSocket messages
  - `:rule_executions` - Routing rule execution logs

  Provides operations for:
  - Creating tenant partitions (LIST by tenant_id)
  - Creating week partitions (RANGE by timestamp column)
  - Dropping partitions (instant cleanup)
  - Listing and querying partition metadata
  """

  require Logger

  alias ReactiveProxy.Partition.Naming
  alias ReactiveProxy.Partition.Period
  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Repo

  # Default table for backward compatibility
  @default_table_type :http_exchanges

  # ============================================================================
  # Tenant Partition Operations
  # ============================================================================

  @doc """
  Creates a LIST partition for a tenant under the parent partitioned table.

  This is the first-level partition that holds all week partitions for a tenant.
  The operation is idempotent - calling it multiple times has no effect.

  ## Attaching takes ACCESS EXCLUSIVE on the shared parent

  `CREATE TABLE ... PARTITION OF <parent>` locks the PARENT table — the one
  every tenant shares — in ACCESS EXCLUSIVE, and holds it until the enclosing
  transaction ends. So does dropping a tenant partition; that is why
  `Changes.CascadeTenantDeletion` does its drops after commit. Second-level
  DDL (`create_default_partition/2`, `create_week_partition/3`,
  `create_time_partition/3`) locks only the tenant's own partition and is
  harmless.

  **A test that calls this cannot be `async: true`.** The SQL sandbox isolates
  rows, not locks: the DDL runs inside the test's sandbox transaction, which is
  not rolled back until the test ends, so for the whole of that test every
  other async test's query against the same parent blocks. Measured on this
  suite, two such tests froze all `http_exchanges` traffic for ~7 seconds,
  which starved sibling processes sharing a sandbox connection (a LiveView and
  its test process) until DBConnection dropped their checkouts — surfacing as
  one or two failures per full run, on a different test each time.

  ## Examples

      iex> Manager.create_tenant_partition(:websocket_sessions, "88db662f-...")
      :ok

      iex> Manager.create_tenant_partition(:http_exchanges, "88db662f-...")
      :ok
  """
  @spec create_tenant_partition(Naming.table_type(), String.t()) :: :ok | {:error, term()}
  def create_tenant_partition(table_type, tenant_id)
      when is_atom(table_type) and is_binary(tenant_id) do
    # Spliced into the DDL below as a literal; only a uuid may get there.
    tenant_id = Naming.tenant_uuid!(tenant_id)
    partition_name = Naming.tenant_partition_name(table_type, tenant_id)
    parent_table = Naming.parent_table(table_type)

    sql = """
    CREATE TABLE IF NOT EXISTS "#{partition_name}"
    PARTITION OF "#{parent_table}"
    FOR VALUES IN ('#{tenant_id}')
    PARTITION BY RANGE (id)
    """

    case Repo.query(sql) do
      {:ok, _result} ->
        Logger.debug("Created tenant partition: #{partition_name}")
        :ok

      {:error, %Postgrex.Error{postgres: %{code: :duplicate_table}}} ->
        # Partition already exists, this is fine
        :ok

      {:error, reason} = error ->
        Logger.error("Failed to create tenant partition #{partition_name}: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Creates a LIST partition for a tenant for http_exchanges (backward compatible).

  ## Examples

      iex> Manager.create_tenant_partition("88db662f-f514-439a-b1cc-11c0c67085bb")
      :ok
  """
  @spec create_tenant_partition(String.t()) :: :ok | {:error, term()}
  def create_tenant_partition(tenant_id) when is_binary(tenant_id) do
    create_tenant_partition(@default_table_type, tenant_id)
  end

  @doc """
  Creates a tenant's LIST partition ONLY while the tenant row still exists,
  returning `{:error, :tenant_not_found}` when it does not.

  For background work (the maintenance worker) that walks a list of tenants
  read earlier: a tenant deleted in the meantime must not have its partition
  recreated, or the delete leaves an orphan subtree behind that nothing ever
  drops and that swallows the tenant's late-arriving rows.

  The check and the `CREATE` share one transaction and the tenant row is
  locked `FOR SHARE`, so the race is closed in both directions: a concurrent
  delete either waits for this transaction (and its post-commit
  `drop_tenant_partitions/1` then removes what was just created) or commits
  first, in which case the row is gone and nothing is created.
  """
  @spec create_tenant_partition_for_live_tenant(Naming.table_type(), String.t()) ::
          :ok | {:error, :tenant_not_found} | {:error, term()}
  def create_tenant_partition_for_live_tenant(table_type, tenant_id)
      when is_atom(table_type) and is_binary(tenant_id) do
    Repo.transaction(fn ->
      case lock_tenant_row(tenant_id) do
        :ok ->
          case create_tenant_partition(table_type, tenant_id) do
            :ok -> :ok
            {:error, reason} -> Repo.rollback(reason)
          end

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp lock_tenant_row(tenant_id) do
    {:ok, tenant_uuid_binary} = Ecto.UUID.dump(tenant_id)

    case Repo.query("SELECT 1 FROM tenants WHERE id = $1 FOR SHARE", [tenant_uuid_binary]) do
      {:ok, %{rows: [[1]]}} ->
        :ok

      {:ok, %{rows: []}} ->
        {:error, :tenant_not_found}

      {:error, reason} ->
        Logger.error("Failed to lock tenant row #{tenant_id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Creates a DEFAULT sub-partition within a tenant's RANGE-partitioned table.

  This acts as a safety net - if a week partition is missing, rows land here
  instead of causing an insert failure. The operation is idempotent.

  ## Examples

      iex> Manager.create_default_partition(:http_exchanges, "88db662f-...")
      :ok
  """
  @spec create_default_partition(Naming.table_type(), String.t()) :: :ok | {:error, term()}
  def create_default_partition(table_type, tenant_id)
      when is_atom(table_type) and is_binary(tenant_id) do
    tenant_partition = Naming.tenant_partition_name(table_type, tenant_id)
    default_name = Naming.tenant_default_partition_name(table_type, tenant_id)

    sql =
      ~s(CREATE TABLE IF NOT EXISTS "#{default_name}" PARTITION OF "#{tenant_partition}" DEFAULT)

    case Repo.query(sql) do
      {:ok, _result} ->
        Logger.debug("Created default partition: #{default_name}")
        :ok

      {:error, %Postgrex.Error{postgres: %{code: :duplicate_table}}} ->
        :ok

      {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} = error ->
        Logger.error("Tenant partition #{tenant_partition} does not exist")
        error

      {:error, reason} = error ->
        Logger.error("Failed to create default partition #{default_name}: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Counts rows in default sub-partitions for a tenant across all table types.

  Returns a map of table_type => row_count for each table type that has
  a default sub-partition.

  ## Examples

      iex> Manager.count_default_partition_rows("88db662f-...")
      %{http_exchanges: 0, websocket_sessions: 5}
  """
  @spec count_default_partition_rows(String.t()) :: %{atom() => non_neg_integer()}
  def count_default_partition_rows(tenant_id) when is_binary(tenant_id) do
    Map.new(Naming.table_types(), fn table_type ->
      count = count_default_rows_for_table(table_type, tenant_id)
      {table_type, count}
    end)
  end

  defp count_default_rows_for_table(table_type, tenant_id) do
    default_name = Naming.tenant_default_partition_name(table_type, tenant_id)

    sql = "SELECT GREATEST(reltuples, 0)::bigint FROM pg_class WHERE relname = $1"

    case Repo.query(sql, [default_name]) do
      {:ok, %{rows: [[count]]}} -> count
      {:ok, %{rows: []}} -> 0
      {:error, _reason} -> 0
    end
  end

  # ============================================================================
  # Week Partition Operations
  # ============================================================================

  @doc """
  Creates a RANGE partition for a specific ISO week within a tenant's partition.

  The tenant partition must exist first. The operation is idempotent.

  ## Examples

      iex> Manager.create_week_partition(:websocket_sessions, "88db662f-...", 2025, 48)
      :ok

      iex> Manager.create_week_partition(:http_exchanges, "88db662f-...", 2025, 48)
      :ok
  """
  @spec create_week_partition(Naming.table_type(), String.t(), integer(), integer()) ::
          :ok | {:error, term()}
  def create_week_partition(table_type, tenant_id, year, week)
      when is_atom(table_type) and is_binary(tenant_id) and is_integer(year) and is_integer(week) do
    tenant_partition = Naming.tenant_partition_name(table_type, tenant_id)
    week_partition = Naming.week_partition_name(table_type, tenant_id, year, week)

    # Calculate week boundaries as UUID bounds
    week_start = Naming.week_start_date(year, week)
    week_end = Date.add(week_start, 7)
    uuid_start = date_to_uuidv7_bound(week_start)
    uuid_end = date_to_uuidv7_bound(week_end)

    sql = """
    CREATE TABLE IF NOT EXISTS "#{week_partition}"
    PARTITION OF "#{tenant_partition}"
    FOR VALUES FROM ('#{uuid_start}') TO ('#{uuid_end}')
    """

    case Repo.query(sql) do
      {:ok, _result} ->
        Logger.debug("Created week partition: #{week_partition}")
        :ok

      {:error, %Postgrex.Error{postgres: %{code: :duplicate_table}}} ->
        # Partition already exists
        :ok

      {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} = error ->
        Logger.error("Tenant partition #{tenant_partition} does not exist")
        error

      {:error, reason} = error ->
        Logger.error("Failed to create week partition #{week_partition}: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Creates a RANGE partition for http_exchanges (backward compatible).

  ## Examples

      iex> Manager.create_week_partition("88db662f-...", 2025, 48)
      :ok
  """
  @spec create_week_partition(String.t(), integer(), integer()) :: :ok | {:error, term()}
  def create_week_partition(tenant_id, year, week)
      when is_binary(tenant_id) and is_integer(year) and is_integer(week) do
    create_week_partition(@default_table_type, tenant_id, year, week)
  end

  # ============================================================================
  # Generic Period-based Operations
  # ============================================================================

  @doc """
  Creates a RANGE partition for a specific Period within a tenant's partition.

  Works with any interval (day, week, month). The tenant partition must exist first.
  The operation is idempotent.
  """
  @spec create_time_partition(Naming.table_type(), String.t(), Period.t()) ::
          :ok | {:error, term()}
  def create_time_partition(table_type, tenant_id, %Period{} = period)
      when is_atom(table_type) and is_binary(tenant_id) do
    tenant_partition = Naming.tenant_partition_name(table_type, tenant_id)
    partition_name = Naming.partition_name(table_type, tenant_id, period)
    {range_start, range_end} = Period.date_range(period)
    uuid_start = date_to_uuidv7_bound(range_start)
    uuid_end = date_to_uuidv7_bound(range_end)

    sql = """
    CREATE TABLE IF NOT EXISTS "#{partition_name}"
    PARTITION OF "#{tenant_partition}"
    FOR VALUES FROM ('#{uuid_start}') TO ('#{uuid_end}')
    """

    case Repo.query(sql) do
      {:ok, _result} ->
        Logger.debug("Created time partition: #{partition_name}")
        :ok

      {:error, %Postgrex.Error{postgres: %{code: :duplicate_table}}} ->
        :ok

      {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} = error ->
        Logger.error("Tenant partition #{tenant_partition} does not exist")
        error

      {:error, reason} = error ->
        Logger.error("Failed to create time partition #{partition_name}: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Drops a partition identified by Period.
  """
  @spec drop_time_partition(Naming.table_type(), String.t(), Period.t()) ::
          :ok | {:error, term()}
  def drop_time_partition(table_type, tenant_id, %Period{} = period)
      when is_atom(table_type) and is_binary(tenant_id) do
    partition_name = Naming.partition_name(table_type, tenant_id, period)

    sql = ~s(DROP TABLE IF EXISTS "#{partition_name}")

    case Repo.query(sql) do
      {:ok, _result} ->
        Logger.info("Dropped partition: #{partition_name}")
        :ok

      {:error, reason} = error ->
        Logger.error("Failed to drop partition #{partition_name}: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Truncates a partition identified by Period.
  """
  @spec truncate_time_partition(Naming.table_type(), String.t(), Period.t()) ::
          :ok | {:error, term()}
  def truncate_time_partition(table_type, tenant_id, %Period{} = period)
      when is_atom(table_type) and is_binary(tenant_id) do
    partition_name = Naming.partition_name(table_type, tenant_id, period)

    sql = ~s(TRUNCATE TABLE "#{partition_name}")

    case Repo.query(sql) do
      {:ok, _result} ->
        Logger.info("Truncated partition: #{partition_name}")
        :ok

      {:error, reason} = error ->
        Logger.error("Failed to truncate partition #{partition_name}: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Ensures partitions exist for the current period and N periods ahead.

  Works with any interval. Creates any missing partitions. Safe to call repeatedly.

  When the interval has changed (e.g., weekly → daily), existing partitions from the
  old interval may cover dates in the future. New partitions are only created starting
  after the latest existing partition's end_date to avoid overlapping RANGE constraints.
  """
  @spec ensure_future_periods(Naming.table_type(), String.t(), Period.interval(), integer()) ::
          :ok | {:error, term()}
  def ensure_future_periods(table_type, tenant_id, interval, periods_ahead_count)
      when is_atom(table_type) and is_binary(tenant_id) and is_atom(interval) and
             is_integer(periods_ahead_count) do
    # Find the latest existing partition's end_date to avoid overlaps
    latest_end_date =
      case list_partitions(table_type, tenant_id) do
        {:ok, partitions} ->
          partitions
          |> Enum.filter(&match?(%{period: %Period{}}, &1))
          |> Enum.map(& &1.period.end_date)
          |> Enum.max(Date, fn -> nil end)

        _ ->
          nil
      end

    # Generate candidate periods
    periods = Period.periods_ahead(interval, periods_ahead_count)

    # Filter out periods that would overlap with existing partitions
    periods =
      if latest_end_date do
        Enum.filter(periods, fn period ->
          Date.compare(period.start_date, latest_end_date) != :lt
        end)
      else
        periods
      end

    results =
      for period <- periods do
        create_time_partition(table_type, tenant_id, period)
      end

    case Enum.find(results, &match?({:error, _}, &1)) do
      nil -> :ok
      error -> error
    end
  end

  @doc """
  Returns partitions that are expired based on retention value and interval.

  The retention value is interpreted based on the interval:
  - `:day` — value in days
  - `:week` — value in weeks (cutoff = today - value * 7)
  - `:month` — value in calendar months

  The 3-arity version assumes weeks for backward compatibility.
  """
  @spec get_expired_periods(
          Naming.table_type(),
          String.t(),
          integer(),
          Period.interval()
        ) ::
          {:ok, [%{period: Period.t()}]} | {:error, term()}
  def get_expired_periods(table_type, tenant_id, retention_value, interval \\ :week)
      when is_atom(table_type) and is_binary(tenant_id) and is_integer(retention_value) do
    case list_partitions(table_type, tenant_id) do
      {:ok, partitions} ->
        expired =
          partitions
          |> Enum.filter(fn partition ->
            case partition do
              %{period: %Period{} = period} ->
                Period.expired?(period, retention_value, interval)

              # Legacy week-only entries - fall back to date comparison
              %{year: y, week: w} when not is_nil(y) ->
                period = Period.new(:week, {y, w})
                Period.expired?(period, retention_value, interval)

              _ ->
                false
            end
          end)

        {:ok, expired}

      error ->
        error
    end
  end

  # ============================================================================
  # Drop Partition Operations
  # ============================================================================

  @doc """
  Drops a week partition instantly.

  This is a fast operation regardless of row count - PostgreSQL simply removes
  the partition table. The operation is idempotent.

  ## Examples

      iex> Manager.drop_partition(:websocket_sessions, "88db662f-...", 2025, 40)
      :ok

      iex> Manager.drop_partition(:http_exchanges, "88db662f-...", 2025, 40)
      :ok
  """
  @spec drop_partition(Naming.table_type(), String.t(), integer(), integer()) ::
          :ok | {:error, term()}
  def drop_partition(table_type, tenant_id, year, week)
      when is_atom(table_type) and is_binary(tenant_id) and is_integer(year) and is_integer(week) do
    partition_name = Naming.week_partition_name(table_type, tenant_id, year, week)

    sql = ~s(DROP TABLE IF EXISTS "#{partition_name}")

    case Repo.query(sql) do
      {:ok, _result} ->
        Logger.info("Dropped partition: #{partition_name}")
        :ok

      {:error, reason} = error ->
        Logger.error("Failed to drop partition #{partition_name}: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Truncates a week partition, removing all rows but keeping the partition structure.

  This is useful for the current week's partition where dropping would cause
  inserts to land in the default partition until the maintenance worker recreates it.

  **Note:** TRUNCATE acquires an ACCESS EXCLUSIVE lock, which briefly blocks
  concurrent reads and writes to the partition. Expect a short stall on writers
  if truncating a partition under active load.

  ## Examples

      iex> Manager.truncate_partition(:http_exchanges, "88db662f-...", 2026, 11)
      :ok
  """
  @spec truncate_partition(Naming.table_type(), String.t(), integer(), integer()) ::
          :ok | {:error, term()}
  def truncate_partition(table_type, tenant_id, year, week)
      when is_atom(table_type) and is_binary(tenant_id) and is_integer(year) and is_integer(week) do
    partition_name = Naming.week_partition_name(table_type, tenant_id, year, week)

    sql = ~s(TRUNCATE TABLE "#{partition_name}")

    case Repo.query(sql) do
      {:ok, _result} ->
        Logger.info("Truncated partition: #{partition_name}")
        :ok

      {:error, reason} = error ->
        Logger.error("Failed to truncate partition #{partition_name}: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Drops a week partition for http_exchanges (backward compatible).

  ## Examples

      iex> Manager.drop_partition("88db662f-...", 2025, 40)
      :ok
  """
  @spec drop_partition(String.t(), integer(), integer()) :: :ok | {:error, term()}
  def drop_partition(tenant_id, year, week)
      when is_binary(tenant_id) and is_integer(year) and is_integer(week) do
    drop_partition(@default_table_type, tenant_id, year, week)
  end

  # ============================================================================
  # List Partition Operations
  # ============================================================================

  @doc """
  Lists all week partitions for a tenant with metadata.

  Returns partitions sorted by year and week descending (most recent first).

  ## Examples

      iex> Manager.list_partitions(:websocket_sessions, "88db662f-...")
      {:ok, [
        %{year: 2025, week: 48, row_count: 1234},
        %{year: 2025, week: 47, row_count: 5678}
      ]}
  """
  @spec list_partitions(Naming.table_type(), String.t()) ::
          {:ok, [%{year: integer(), week: integer(), row_count: integer()}]}
          | {:error, term()}
  def list_partitions(table_type, tenant_id)
      when is_atom(table_type) and is_binary(tenant_id) do
    tenant_partition = Naming.tenant_partition_name(table_type, tenant_id)
    prefix = Naming.table_prefix(table_type)
    short_id = Naming.short_tenant_id(tenant_id)

    # Pattern to match week partitions: {prefix}_tenant_{short_id}_{year}w{week}
    pattern = "#{prefix}_tenant_#{short_id}_%"

    sql = """
    SELECT
      c.relname AS partition_name,
      pg_catalog.pg_table_size(c.oid) AS size_bytes,
      COALESCE(s.n_live_tup, 0) AS row_count
    FROM pg_class c
    JOIN pg_inherits i ON c.oid = i.inhrelid
    JOIN pg_class parent ON i.inhparent = parent.oid
    LEFT JOIN pg_stat_user_tables s ON c.relname = s.relname
    WHERE parent.relname = $1
      AND c.relname LIKE $2
    ORDER BY c.relname DESC
    """

    case Repo.query(sql, [tenant_partition, pattern]) do
      {:ok, %{rows: rows}} ->
        partitions =
          rows
          |> Enum.map(fn [name, _size, row_count] ->
            case Naming.parse_partition_name(name) do
              {:ok, %{period: %Period{} = period} = parsed} ->
                %{
                  year: parsed.year,
                  week: parsed.week,
                  period: period,
                  row_count: row_count || 0,
                  name: name
                }

              {:ok, %{year: year, week: week}} when not is_nil(year) ->
                # Legacy: week partition without period (shouldn't happen with updated parser)
                %{year: year, week: week, row_count: row_count || 0, name: name}

              _ ->
                nil
            end
          end)
          |> Enum.reject(&is_nil/1)
          |> Enum.sort_by(
            fn
              %{period: %Period{start_date: d}} -> d
              %{year: y, week: w} -> Period.new(:week, {y, w}).start_date
            end,
            {:desc, Date}
          )

        {:ok, partitions}

      {:error, reason} = error ->
        Logger.error("Failed to list partitions for tenant #{tenant_id}: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Lists all week partitions for http_exchanges (backward compatible).

  ## Examples

      iex> Manager.list_partitions("88db662f-...")
      {:ok, [%{year: 2025, week: 48, row_count: 1234}]}
  """
  @spec list_partitions(String.t()) ::
          {:ok, [%{year: integer(), week: integer(), row_count: integer()}]}
          | {:error, term()}
  def list_partitions(tenant_id) when is_binary(tenant_id) do
    list_partitions(@default_table_type, tenant_id)
  end

  @doc """
  Detects a pending partition-interval transition for a tenant.

  Changing a tenant's `partition_interval` cannot re-slice partitions that
  already exist: sub-partitions are non-overlapping `RANGE (id)` tables, so a
  partition at the new interval cannot be created for dates an existing
  partition already covers. `ensure_future_periods/4` therefore only creates
  new-interval partitions after the latest existing partition ends — until
  then, data keeps landing in the old-interval partitions.

  Returns `nil` when no future partition deviates from `configured_interval`
  (no transition in progress). Otherwise returns:

    * `:configured_interval` — the interval the transition was computed for
      (so cached results can be invalidated when the setting changes again)
    * `:old_intervals` — distinct intervals of future partitions that don't
      match the configured interval
    * `:effective_date` — the first date the configured interval takes effect

  The effective date is snapped forward to the configured interval's natural
  boundary: `ensure_future_periods/4` only creates partitions from
  `Period.periods_ahead/2` (Monday-aligned weeks, first-of-month months), so
  when the last old-interval partition ends mid-period, the new interval
  actually starts at the next boundary, not at that raw end date.
  """
  @spec pending_interval_transition(String.t(), Period.interval()) ::
          nil
          | %{
              configured_interval: Period.interval(),
              old_intervals: [Period.interval()],
              effective_date: Date.t()
            }
  def pending_interval_transition(tenant_id, configured_interval)
      when is_binary(tenant_id) and configured_interval in [:day, :week, :month] do
    today = Date.utc_today()

    # Default sub-partitions ("..._default") don't parse and are skipped
    mismatched_periods =
      for name <- list_time_partition_names(tenant_id),
          {:ok, %{period: %Period{} = period}} <- [Naming.parse_partition_name(name)],
          period.interval != configured_interval,
          Date.after?(period.end_date, today),
          do: period

    if mismatched_periods == [] do
      nil
    else
      raw_end = mismatched_periods |> Enum.map(& &1.end_date) |> Enum.max(Date)

      %{
        configured_interval: configured_interval,
        old_intervals: mismatched_periods |> Enum.map(& &1.interval) |> Enum.uniq(),
        effective_date: snap_to_period_start(configured_interval, raw_end)
      }
    end
  end

  # Fetches the names of every time partition for the tenant across all table
  # types in one catalog query. pending_interval_transition/2 only needs the
  # names (the period is encoded in them), so this skips the per-partition
  # pg_table_size/pg_stat work that list_partitions/2 pays.
  defp list_time_partition_names(tenant_id) do
    parent_names =
      Enum.map(Naming.table_types(), &Naming.tenant_partition_name(&1, tenant_id))

    sql = """
    SELECT c.relname
    FROM pg_class c
    JOIN pg_inherits i ON c.oid = i.inhrelid
    JOIN pg_class parent ON i.inhparent = parent.oid
    WHERE parent.relname = ANY($1)
    """

    case Repo.query(sql, [parent_names]) do
      {:ok, %{rows: rows}} ->
        Enum.map(rows, fn [name] -> name end)

      {:error, reason} ->
        Logger.error("Failed to list partition names for tenant #{tenant_id}: #{inspect(reason)}")

        []
    end
  end

  # First natural boundary of `interval` on or after `date` — the date
  # ensure_future_periods/4 will actually start creating partitions from.
  defp snap_to_period_start(interval, date) do
    %Period{start_date: start_date, end_date: end_date} = Period.from_date(interval, date)

    if Date.compare(start_date, date) == :eq, do: date, else: end_date
  end

  # ============================================================================
  # Expired Partition Operations
  # ============================================================================

  @doc """
  Returns partitions that are older than the retention period.

  ## Examples

      iex> Manager.get_expired_partitions(:websocket_sessions, "88db662f-...", 4)
      {:ok, [%{year: 2025, week: 40}, %{year: 2025, week: 39}]}
  """
  @spec get_expired_partitions(Naming.table_type(), String.t(), integer()) ::
          {:ok, [%{year: integer(), week: integer()}]} | {:error, term()}
  def get_expired_partitions(table_type, tenant_id, retention_weeks)
      when is_atom(table_type) and is_binary(tenant_id) and is_integer(retention_weeks) do
    case list_partitions(table_type, tenant_id) do
      {:ok, partitions} ->
        {current_year, current_week} = Naming.current_week()
        cutoff = weeks_ago(current_year, current_week, retention_weeks)

        expired =
          partitions
          |> Enum.filter(fn %{year: y, week: w} ->
            compare_weeks({y, w}, cutoff) == :lt
          end)
          |> Enum.map(fn %{year: y, week: w} -> %{year: y, week: w} end)

        {:ok, expired}

      error ->
        error
    end
  end

  @doc """
  Returns expired partitions for http_exchanges (backward compatible).

  ## Examples

      iex> Manager.get_expired_partitions("88db662f-...", 4)
      {:ok, [%{year: 2025, week: 40}, %{year: 2025, week: 39}]}
  """
  @spec get_expired_partitions(String.t(), integer()) ::
          {:ok, [%{year: integer(), week: integer()}]} | {:error, term()}
  def get_expired_partitions(tenant_id, retention_weeks)
      when is_binary(tenant_id) and is_integer(retention_weeks) do
    get_expired_partitions(@default_table_type, tenant_id, retention_weeks)
  end

  # ============================================================================
  # Future Partition Operations
  # ============================================================================

  @doc """
  Ensures partitions exist for the current week and N weeks ahead.

  Creates any missing week partitions. Safe to call repeatedly.

  ## Examples

      iex> Manager.ensure_future_partitions(:websocket_sessions, "88db662f-...", 4)
      :ok
  """
  @spec ensure_future_partitions(Naming.table_type(), String.t(), integer()) ::
          :ok | {:error, term()}
  def ensure_future_partitions(table_type, tenant_id, weeks_ahead)
      when is_atom(table_type) and is_binary(tenant_id) and is_integer(weeks_ahead) do
    {current_year, current_week} = Naming.current_week()

    results =
      for offset <- 0..weeks_ahead do
        {year, week} = weeks_forward(current_year, current_week, offset)
        create_week_partition(table_type, tenant_id, year, week)
      end

    case Enum.find(results, &match?({:error, _}, &1)) do
      nil -> :ok
      error -> error
    end
  end

  @doc """
  Ensures future partitions for http_exchanges (backward compatible).

  ## Examples

      iex> Manager.ensure_future_partitions("88db662f-...", 4)
      :ok
  """
  @spec ensure_future_partitions(String.t(), integer()) :: :ok | {:error, term()}
  def ensure_future_partitions(tenant_id, weeks_ahead \\ 4)
      when is_binary(tenant_id) and is_integer(weeks_ahead) do
    ensure_future_partitions(@default_table_type, tenant_id, weeks_ahead)
  end

  # ============================================================================
  # Table Existence Checks
  # ============================================================================

  @doc """
  Checks if the parent partitioned table exists for a specific table type.
  """
  @spec parent_table_exists?(Naming.table_type()) :: boolean()
  def parent_table_exists?(table_type) when is_atom(table_type) do
    sql = "SELECT EXISTS (SELECT 1 FROM pg_class WHERE relname = $1)"

    case Repo.query(sql, [Naming.parent_table(table_type)]) do
      {:ok, %{rows: [[true]]}} -> true
      _ -> false
    end
  end

  @doc """
  Checks if the http_exchanges parent table exists (backward compatible).
  """
  @spec parent_table_exists?() :: boolean()
  def parent_table_exists? do
    parent_table_exists?(@default_table_type)
  end

  @doc """
  Checks if a specific partition exists.
  """
  @spec partition_exists?(String.t()) :: boolean()
  def partition_exists?(partition_name) when is_binary(partition_name) do
    sql = "SELECT EXISTS (SELECT 1 FROM pg_class WHERE relname = $1)"

    case Repo.query(sql, [partition_name]) do
      {:ok, %{rows: [[true]]}} -> true
      _ -> false
    end
  end

  # ============================================================================
  # Tenant Deletion
  # ============================================================================

  @doc """
  Drops every partition owned by a tenant, across all table types.

  For each table type the tenant's LIST partition (`<prefix>_tenant_<short>`)
  is dropped, which takes its RANGE sub-partitions and `_default` with it.
  Partition names embed only the first 8 hex chars of the tenant id, so the
  partition's LIST bound is read first and the drop is skipped (and logged)
  unless it names this exact tenant — a collision must never delete another
  tenant's history.

  Idempotent: a tenant with no partitions yields `{:ok, []}`. Run it OUTSIDE
  a transaction that also does other work: each `DROP` takes an ACCESS
  EXCLUSIVE lock on the global parent for its duration.

  Returns `{:ok, dropped_names}` or, if any drop failed,
  `{:error, %{dropped: names, failed: [{name, reason}]}}`.
  """
  @spec drop_tenant_partitions(String.t()) ::
          {:ok, [String.t()]} | {:error, %{dropped: [String.t()], failed: [{String.t(), term()}]}}
  def drop_tenant_partitions(tenant_id) when is_binary(tenant_id) do
    {dropped, failed} =
      Enum.reduce(Naming.table_types(), {[], []}, fn table_type, {dropped, failed} ->
        case drop_tenant_partition_status(table_type, tenant_id) do
          :absent -> {dropped, failed}
          {:dropped, name} -> {[name | dropped], failed}
          {:failed, {name, reason}} -> {dropped, [{name, reason} | failed]}
        end
      end)

    case failed do
      [] -> {:ok, Enum.reverse(dropped)}
      _ -> {:error, %{dropped: Enum.reverse(dropped), failed: Enum.reverse(failed)}}
    end
  end

  @doc """
  Drops ONE table type's tenant partition, taking its time partitions and
  DEFAULT sub-partition with it. The inverse of `create_tenant_partition/2`.

  Same collision guard as `drop_tenant_partitions/1`: the partition's LIST
  bound must name this exact tenant. A partition that never existed is `:ok`
  — the drop is idempotent.
  """
  @spec drop_tenant_partition(Naming.table_type(), String.t()) :: :ok | {:error, term()}
  def drop_tenant_partition(table_type, tenant_id)
      when is_atom(table_type) and is_binary(tenant_id) do
    case drop_tenant_partition_status(table_type, tenant_id) do
      {:dropped, _name} -> :ok
      :absent -> :ok
      {:failed, {_name, reason}} -> {:error, reason}
    end
  end

  # The shared half: verify the LIST bound names this tenant, then drop.
  # `{:dropped, name} | :absent | {:failed, {name, reason}}`.
  defp drop_tenant_partition_status(table_type, tenant_id) do
    partition_name = Naming.tenant_partition_name(table_type, tenant_id)

    case tenant_partition_bound(table_type, partition_name) do
      :absent ->
        :absent

      {:ok, bound} ->
        if String.contains?(bound, tenant_id) do
          drop_partition_table(partition_name, tenant_id)
        else
          Logger.error(
            "Refusing to drop #{partition_name}: its bound #{inspect(bound)} does not name " <>
              "tenant #{tenant_id} (short-id collision)"
          )

          {:failed, {partition_name, :bound_mismatch}}
        end

      {:error, reason} ->
        {:failed, {partition_name, reason}}
    end
  end

  defp drop_partition_table(partition_name, tenant_id) do
    case Repo.query(~s(DROP TABLE IF EXISTS "#{partition_name}")) do
      {:ok, _} ->
        Logger.info("Dropped tenant partition #{partition_name} (#{tenant_id})")
        {:dropped, partition_name}

      {:error, reason} ->
        Logger.error("Failed to drop tenant partition #{partition_name}: #{inspect(reason)}")
        {:failed, {partition_name, reason}}
    end
  end

  @doc """
  Deletes a tenant's rows from the GLOBAL default partition of a table type
  (where rows land when no tenant partition existed at insert time).

  Targets the default partition directly rather than the parent: a `DELETE`
  on the parent would also walk the tenant's own partitions row by row.
  Returns `{:ok, deleted_count}`; a missing default partition counts as 0.

  The table's existence is checked FIRST rather than recovering from the
  resulting `:undefined_table`: this runs inside the destroy transaction, and
  a failed statement there aborts the whole transaction — a recovered
  `{:ok, 0}` would only surface later as an opaque "current transaction is
  aborted" on the next statement.
  """
  @spec delete_default_partition_rows(Naming.table_type(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def delete_default_partition_rows(table_type, tenant_id)
      when is_atom(table_type) and is_binary(tenant_id) do
    default_table = Naming.default_partition(table_type)
    {:ok, tenant_uuid_binary} = Ecto.UUID.dump(tenant_id)

    if relation_exists?(default_table) do
      case Repo.query(~s(DELETE FROM "#{default_table}" WHERE tenant_id = $1), [
             tenant_uuid_binary
           ]) do
        {:ok, %{num_rows: count}} ->
          {:ok, count}

        {:error, reason} = error ->
          Logger.error(
            "Failed to delete tenant #{tenant_id} rows from #{default_table}: #{inspect(reason)}"
          )

          error
      end
    else
      Logger.warning(
        "Default partition #{default_table} does not exist — no rows purged for tenant #{tenant_id}"
      )

      {:ok, 0}
    end
  end

  # `to_regclass` returns NULL instead of raising for an unknown relation, so
  # this is safe to call inside a transaction.
  defp relation_exists?(name) do
    case Repo.query("SELECT to_regclass($1)", [name]) do
      {:ok, %{rows: [[nil]]}} ->
        false

      {:ok, %{rows: [[_oid]]}} ->
        true

      {:error, reason} ->
        Logger.error("Failed to check whether #{name} exists: #{inspect(reason)}")
        false
    end
  end

  # The LIST bound of the tenant partition as Postgres prints it, e.g.
  # `FOR VALUES IN ('88db662f-...')`; `:absent` when no such partition hangs
  # off the parent.
  defp tenant_partition_bound(table_type, partition_name) do
    sql = """
    SELECT pg_get_expr(c.relpartbound, c.oid)
    FROM pg_class c
    JOIN pg_inherits i ON c.oid = i.inhrelid
    JOIN pg_class p ON p.oid = i.inhparent
    WHERE p.relname = $1 AND c.relname = $2
    """

    case Repo.query(sql, [Naming.parent_table(table_type), partition_name]) do
      {:ok, %{rows: [[bound]]}} when is_binary(bound) ->
        {:ok, bound}

      {:ok, %{rows: []}} ->
        :absent

      {:error, reason} ->
        Logger.error("Failed to read partition bound for #{partition_name}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Private helpers

  defp weeks_ago(year, week, n) do
    total_weeks = year * 52 + week - n
    new_year = div(total_weeks, 52)
    new_week = rem(total_weeks, 52)

    # Handle week 0 -> week 52 of previous year
    if new_week <= 0 do
      {new_year - 1, new_week + 52}
    else
      {new_year, new_week}
    end
  end

  defp weeks_forward(year, week, n) do
    total_weeks = week + n

    cond do
      total_weeks <= 52 ->
        {year, total_weeks}

      total_weeks <= 104 ->
        {year + 1, total_weeks - 52}

      true ->
        extra_years = div(total_weeks - 1, 52)
        remaining_weeks = rem(total_weeks - 1, 52) + 1
        {year + extra_years, remaining_weeks}
    end
  end

  defp compare_weeks({y1, w1}, {y2, w2}) do
    cond do
      y1 < y2 -> :lt
      y1 > y2 -> :gt
      w1 < w2 -> :lt
      w1 > w2 -> :gt
      true -> :eq
    end
  end

  defp date_to_uuidv7_bound(%Date{} = date) do
    UUIDv7.from_date(date)
  end
end

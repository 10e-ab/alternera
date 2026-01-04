defmodule ReactiveProxy.Partition.Manager do
  @moduledoc """
  Manages PostgreSQL table partitions for http_exchanges.

  Provides operations for:
  - Creating tenant partitions (LIST by tenant_id)
  - Creating week partitions (RANGE by requested_at)
  - Dropping partitions (instant cleanup)
  - Listing and querying partition metadata
  """

  require Logger

  alias ReactiveProxy.Partition.Naming
  alias ReactiveProxy.Repo

  @doc """
  Creates a LIST partition for a tenant under the parent partitioned table.

  This is the first-level partition that holds all week partitions for a tenant.
  The operation is idempotent - calling it multiple times has no effect.

  ## Examples

      iex> Manager.create_tenant_partition("88db662f-f514-439a-b1cc-11c0c67085bb")
      :ok
  """
  @spec create_tenant_partition(String.t()) :: :ok | {:error, term()}
  def create_tenant_partition(tenant_id) when is_binary(tenant_id) do
    partition_name = Naming.tenant_partition_name(tenant_id)
    parent_table = Naming.parent_table()

    sql = """
    CREATE TABLE IF NOT EXISTS #{partition_name}
    PARTITION OF #{parent_table}
    FOR VALUES IN ('#{tenant_id}')
    PARTITION BY RANGE (requested_at)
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
  Creates a RANGE partition for a specific ISO week within a tenant's partition.

  The tenant partition must exist first. The operation is idempotent.

  ## Examples

      iex> Manager.create_week_partition("88db662f-...", 2025, 48)
      :ok
  """
  @spec create_week_partition(String.t(), integer(), integer()) :: :ok | {:error, term()}
  def create_week_partition(tenant_id, year, week)
      when is_binary(tenant_id) and is_integer(year) and is_integer(week) do
    tenant_partition = Naming.tenant_partition_name(tenant_id)
    week_partition = Naming.week_partition_name(tenant_id, year, week)

    # Calculate week boundaries
    week_start = Naming.week_start_date(year, week)
    week_end = Date.add(week_start, 7)

    sql = """
    CREATE TABLE IF NOT EXISTS #{week_partition}
    PARTITION OF #{tenant_partition}
    FOR VALUES FROM ('#{week_start}') TO ('#{week_end}')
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
  Drops a week partition instantly.

  This is a fast operation regardless of row count - PostgreSQL simply removes
  the partition table. The operation is idempotent.

  ## Examples

      iex> Manager.drop_partition("88db662f-...", 2025, 40)
      :ok
  """
  @spec drop_partition(String.t(), integer(), integer()) :: :ok | {:error, term()}
  def drop_partition(tenant_id, year, week)
      when is_binary(tenant_id) and is_integer(year) and is_integer(week) do
    partition_name = Naming.week_partition_name(tenant_id, year, week)

    sql = "DROP TABLE IF EXISTS #{partition_name}"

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
  Lists all week partitions for a tenant with metadata.

  Returns partitions sorted by year and week descending (most recent first).

  ## Examples

      iex> Manager.list_partitions("88db662f-...")
      {:ok, [
        %{year: 2025, week: 48, row_count: 1234},
        %{year: 2025, week: 47, row_count: 5678}
      ]}
  """
  @spec list_partitions(String.t()) ::
          {:ok, [%{year: integer(), week: integer(), row_count: integer()}]}
          | {:error, term()}
  def list_partitions(tenant_id) when is_binary(tenant_id) do
    tenant_partition = Naming.tenant_partition_name(tenant_id)
    short_id = Naming.short_tenant_id(tenant_id)

    # Pattern to match week partitions: http_exchanges_tenant_{short_id}_{year}w{week}
    pattern = "http_exchanges_tenant_#{short_id}_%"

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
              {:ok, %{year: year, week: week}} when not is_nil(year) ->
                %{year: year, week: week, row_count: row_count || 0}

              _ ->
                nil
            end
          end)
          |> Enum.reject(&is_nil/1)
          |> Enum.sort_by(fn %{year: y, week: w} -> {y, w} end, :desc)

        {:ok, partitions}

      {:error, reason} = error ->
        Logger.error("Failed to list partitions for tenant #{tenant_id}: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Returns partitions that are older than the retention period.

  ## Examples

      iex> Manager.get_expired_partitions("88db662f-...", 4)
      {:ok, [%{year: 2025, week: 40}, %{year: 2025, week: 39}]}
  """
  @spec get_expired_partitions(String.t(), integer()) ::
          {:ok, [%{year: integer(), week: integer()}]} | {:error, term()}
  def get_expired_partitions(tenant_id, retention_weeks)
      when is_binary(tenant_id) and is_integer(retention_weeks) do
    case list_partitions(tenant_id) do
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
  Ensures partitions exist for the current week and N weeks ahead.

  Creates any missing week partitions. Safe to call repeatedly.

  ## Examples

      iex> Manager.ensure_future_partitions("88db662f-...", 4)
      :ok
  """
  @spec ensure_future_partitions(String.t(), integer()) :: :ok | {:error, term()}
  def ensure_future_partitions(tenant_id, weeks_ahead \\ 4)
      when is_binary(tenant_id) and is_integer(weeks_ahead) do
    {current_year, current_week} = Naming.current_week()

    results =
      for offset <- 0..weeks_ahead do
        {year, week} = weeks_forward(current_year, current_week, offset)
        create_week_partition(tenant_id, year, week)
      end

    case Enum.find(results, &match?({:error, _}, &1)) do
      nil -> :ok
      error -> error
    end
  end

  @doc """
  Checks if the parent partitioned table exists.
  """
  @spec parent_table_exists?() :: boolean()
  def parent_table_exists? do
    sql = "SELECT EXISTS (SELECT 1 FROM pg_class WHERE relname = $1)"

    case Repo.query(sql, [Naming.parent_table()]) do
      {:ok, %{rows: [[true]]}} -> true
      _ -> false
    end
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
end

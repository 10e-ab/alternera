defmodule AlterneraProxy.Partition.RowCounts do
  @moduledoc """
  How many rows a set of partitions holds, without counting them: the Storage
  tab shows each partition, the tenant page's Requests card their total.

  A partition's figure is Postgres's live tuple count, kept as rows commit. It
  falls back on `pg_class.reltuples` when that count is 0, which is also what
  it reads after its statistics were reset. `reltuples` alone is not enough:
  it only moves on ANALYZE, and autoanalyze waits for 50 changes, so a quiet
  tenant and every new partition would read 0 (or their last analysed figure)
  however many rows they hold.
  """

  alias AlterneraProxy.Repo

  @rows "COALESCE(NULLIF(pg_stat_get_live_tuples(c.oid), 0), GREATEST(c.reltuples, 0)::bigint)"

  # One definition of "the partitions", so the two figures cannot disagree on
  # which ones count. `$1` is the partition-name pattern.
  @partitions """
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relname LIKE $1
    AND c.relkind = 'r'
    AND n.nspname = 'public'
  """

  @partitions_sql """
  SELECT c.relname, #{@rows}, pg_total_relation_size(c.oid)
  #{@partitions}
  """

  @total_sql """
  SELECT COALESCE(SUM(#{@rows}), 0)::bigint
  #{@partitions}
  """

  @doc "`name` as a pattern that matches only that name: `_` is a wildcard in `LIKE`."
  @spec exactly(String.t()) :: String.t()
  def exactly(name), do: String.replace(name, ["\\", "_", "%"], &("\\" <> &1))

  @doc "Each partition matching `pattern`, as `[name, rows, total bytes]`."
  @spec partitions(String.t()) :: {:ok, [[term()]]} | {:error, term()}
  def partitions(pattern) do
    with {:ok, %{rows: rows}} <- Repo.query(@partitions_sql, [pattern]), do: {:ok, rows}
  end

  @doc "The rows of all partitions matching `pattern`."
  @spec total(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def total(pattern) do
    with {:ok, %{rows: [[total]]}} <- Repo.query(@total_sql, [pattern]), do: {:ok, total}
  end
end

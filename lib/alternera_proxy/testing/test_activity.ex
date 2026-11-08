defmodule AlterneraProxy.Testing.TestActivity do
  @moduledoc """
  How often one test ran in the last day, hour by hour: what a test's
  expanded row on /tests charts.

  One grouped count over `test_executions`, bounded to the tenant, the test
  and the day by both the UUIDv7 `id` and `inserted_at`, so it reads only
  the day's partitions through the `test_id` index. Every recorded
  execution counts: a pass is `:success`; `:failure`, `:error` and
  `:timeout` are failed.

  It reads the table directly, as the viewer's tenant and test already
  scope it: the caller is a page that shows the test, so its viewer may
  read its executions (`TestExecution`'s read policy). Probe executions are
  only asked for when the test is a probe, which the page shows only while
  probes are on.
  """

  import Ecto.Query

  require Logger

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Repo

  @hours 24

  @type bucket :: %{at: DateTime.t(), total: non_neg_integer(), failed: non_neg_integer()}

  @doc """
  The last `#{@hours}` hours of `test_id`'s executions, oldest hour first,
  each `%{at, total, failed}` with `at` the hour's start (the current hour
  is the last), and the day's totals, `{:ok, %{buckets, total, passed,
  failed}}`. `:error` (logged) when the read fails.
  """
  @spec hourly(String.t(), String.t(), DateTime.t()) ::
          {:ok,
           %{
             buckets: [bucket()],
             total: non_neg_integer(),
             passed: non_neg_integer(),
             failed: non_neg_integer()
           }}
          | :error
  def hourly(tenant_id, test_id, now \\ DateTime.utc_now()) do
    hour = now |> DateTime.to_unix() |> div(3600) |> Kernel.*(3600)
    first = hour - (@hours - 1) * 3600
    from = DateTime.from_unix!(first)
    floor = UUIDv7.from_datetime(from)

    query =
      from(e in "test_executions",
        where:
          e.tenant_id == type(^tenant_id, :binary_id) and
            e.test_id == type(^test_id, :binary_id) and
            e.id >= type(^floor, :binary_id) and
            e.inserted_at >= ^DateTime.to_naive(from),
        group_by: [selected_as(:hour), e.execution_result],
        select: %{
          hour: selected_as(fragment("date_trunc('hour', ?)", e.inserted_at), :hour),
          result: e.execution_result,
          count: count()
        }
      )

    rows = Repo.all(query)
    {:ok, summarize(rows, first)}
  rescue
    error ->
      Logger.error(
        "[TestActivity] Failed to count the executions of test #{test_id}: " <>
          Exception.message(error)
      )

      :error
  end

  defp summarize(rows, first) do
    counts =
      Enum.reduce(rows, %{}, fn %{hour: hour, result: result, count: count}, acc ->
        at = hour |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix()
        failed = if result == "success", do: 0, else: count

        Map.update(acc, at, {count, failed}, fn {total, f} -> {total + count, f + failed} end)
      end)

    buckets =
      for i <- 0..(@hours - 1) do
        at = first + i * 3600
        {total, failed} = Map.get(counts, at, {0, 0})
        %{at: DateTime.from_unix!(at), total: total, failed: failed}
      end

    total = buckets |> Enum.map(& &1.total) |> Enum.sum()
    failed = buckets |> Enum.map(& &1.failed) |> Enum.sum()

    %{buckets: buckets, total: total, passed: total - failed, failed: failed}
  end
end

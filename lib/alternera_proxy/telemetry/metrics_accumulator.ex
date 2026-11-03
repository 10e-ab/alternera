defmodule AlterneraProxy.Telemetry.MetricsAccumulator do
  @moduledoc """
  Where the per-request telemetry events land: one public ETS table that the
  EMITTING process writes to, and that `PerformanceMetrics` drains whenever it
  reads or flushes its windows.

  ## Why it is not a message

  Every event used to be a `send/2` to the `PerformanceMetrics` singleton. On
  a saturated node that process gets one scheduler slice among a few hundred
  runnable processes, so it drains a few thousand messages a second while an
  HTTP/2 Heavy load run offers ~30,000 (four events per request at 7,200
  req/s). Measured 2026-09-19: mailbox 8,643 deep on a 15,000-request run and
  109,000 on a 5x run, the process at 116 MB — most of it Ecto's query
  metadata, 19,404 words per `traffic_repo.query` event (the bulk-insert
  parameters) copied into the mailbox to read one integer out of it.

  A counter bumped by the caller has no queue to fall behind on.

  ## Why every row is per scheduler

  Every key carries the writing scheduler's id, so a scheduler mostly hits
  rows nobody else is writing, and `drain/0` sums the shards. With one shared
  row per counter, ten saturated schedulers queued on the same few bucket
  locks: http2 Heavy, interleaved against the message path three times
  (2026-09-19), read 0.9% FEWER reductions per request but ~4% MORE scheduler
  time — time spent spinning on locks, which reductions do not count.

  ## Counters and histograms, no samples

  Everything here is a counter row that `drain/0` takes, so every value lands
  either in the drained figures or in the next ones, exactly once.

    * **Counters** (`count/3`, `rps/2`): `:ets.update_counter/4` is atomic.
    * **Histograms** (`histogram/3`) hold the duration series: a row per
      bucket, four buckets to a doubling (`bucket/1`), holding how many
      values fell in it and their sum. An average is exact; a percentile is
      the mean of the bucket it falls in, within the bucket's width (about
      19%), and `histogram_stats/1` summarises one.

  The duration series were reservoir samples (Algorithm R, at most 10,000 a
  minute per series) until 2026-10-15. A sample inserts a new row until its
  reservoir is full and then overwrites one at random; a histogram value
  updates a row that is there already. Measured under load, one pipeline
  profile run per variant, one more reservoir series per request made every
  write to this table about four times slower, counters included, and the
  reservoirs needed their own reset at every window rotation; counters did
  neither.

  The table is created once from `Application.start/2` (the
  `H1Connection.init_tls_gate/0` pattern) so it is owned by the application
  starter and outlives a `PerformanceMetrics` restart.
  """

  @table :performance_metrics_accumulator

  @typedoc """
  Whose window a value lands in: a tenant's (its id), the installation's
  (`:system`), or one pipeline's within a tenant (`{tenant_id,
  pipeline_id}`).
  """
  @type scope :: String.t() | :system | {String.t(), String.t()}

  @doc "Create the table. Idempotent; called from `Application.start/2`."
  @spec init() :: :ok
  def init do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [
        :named_table,
        :set,
        :public,
        {:write_concurrency, true},
        {:decentralized_counters, true}
      ])
    end

    :ok
  end

  @doc """
  The current scheduler's shard id.

  Public so a caller emitting several metrics in one non-yielding stretch can
  resolve it once and hand it to `count/4`, `histogram/4` and `rps/3` instead of
  paying the BIF in each of them — `PerformanceMetrics`'s `:total_request`
  clause does exactly that, five times per request.
  """
  @spec shard() :: pos_integer()
  def shard, do: :erlang.system_info(:scheduler_id)

  @doc """
  Add `n` to a counter. The key is an atom, or a tuple for a counter of
  many (a pipeline's step timeouts, one per step, `PerformanceMetrics`).
  """
  @spec count(scope(), atom() | tuple(), integer()) :: :ok
  def count(scope, key, n \\ 1), do: count(scope, key, n, shard())

  @doc "`count/3` on an already-resolved shard."
  @spec count(scope(), atom() | tuple(), integer(), pos_integer()) :: :ok
  def count(scope, key, n, shard) do
    row = {:count, scope, key, shard}
    :ets.update_counter(@table, row, n, {row, 0})
    :ok
  end

  @doc "Count one request in `second`'s bucket (peak requests per second)."
  @spec rps(scope(), integer()) :: :ok
  def rps(scope, second), do: rps(scope, second, shard())

  @doc "`rps/2` on an already-resolved shard."
  @spec rps(scope(), integer(), pos_integer()) :: :ok
  def rps(scope, second, shard) do
    row = {:rps, scope, second, shard}
    :ets.update_counter(@table, row, 1, {row, 0})
    :ok
  end

  @doc """
  Count `value` (a non-negative number) in a series' histogram: one
  `:ets.update_counter/4` on the row of its bucket, adding 1 and the value.
  """
  @spec histogram(scope(), atom(), number()) :: :ok
  def histogram(scope, key, value), do: histogram(scope, key, value, shard())

  @doc "`histogram/3` on an already-resolved shard."
  @spec histogram(scope(), atom(), number(), pos_integer()) :: :ok
  def histogram(scope, key, value, shard) do
    row = {:hist, scope, key, bucket(value), shard}
    :ets.update_counter(@table, row, [{2, 1}, {3, round(value)}], {row, 0, 0})
    :ok
  end

  @doc """
  The bucket of `value`: 0 for anything under 1, else four buckets to a
  doubling, `floor(4 * log2(value)) + 1` (1 µs is bucket 1, 2 µs bucket 5,
  1 ms bucket 40, 1 s bucket 80).
  """
  @spec bucket(number()) :: non_neg_integer()
  def bucket(value) when value < 1, do: 0
  def bucket(value), do: floor(4 * :math.log2(value)) + 1

  @doc """
  Count, average and nearest-rank percentiles of a histogram drained by
  `drain/0` (`%{bucket => {count, sum}}`), in the shape of a sample
  series' summary. A percentile, and the maximum, is the mean of the
  bucket it falls in.
  """
  @spec histogram_stats(%{optional(non_neg_integer()) => {non_neg_integer(), integer()}}) :: map()
  def histogram_stats(histogram) when map_size(histogram) == 0,
    do: %{count: 0, avg: 0.0, p50: 0.0, p95: 0.0, p99: 0.0, max: 0.0}

  def histogram_stats(histogram) do
    buckets = histogram |> Enum.reject(fn {_b, {n, _sum}} -> n == 0 end) |> Enum.sort()
    count = Enum.reduce(buckets, 0, fn {_b, {n, _sum}}, acc -> acc + n end)
    sum = Enum.reduce(buckets, 0, fn {_b, {_n, s}}, acc -> acc + s end)
    mean = fn {n, s} -> s / n end
    {_last, last} = List.last(buckets)

    rank = fn quantile ->
      target = max(round(count * quantile), 1)

      Enum.reduce_while(buckets, 0, fn {_b, {n, _s} = cell}, seen ->
        if seen + n >= target, do: {:halt, {:at, mean.(cell)}}, else: {:cont, seen + n}
      end)
      |> case do
        {:at, value} -> value
        _past_the_end -> mean.(last)
      end
    end

    %{
      count: count,
      avg: sum / count,
      p50: rank.(0.50),
      p95: rank.(0.95),
      p99: rank.(0.99),
      max: mean.(last)
    }
  end

  @doc """
  Everything accumulated so far, per scope:

      %{scope => %{counts: %{key => n}, rps: %{second => n},
                   histograms: %{key => %{bucket => {n, sum}}}}}

  Every row is REMOVED as it is read, so each drain hands over what came in
  since the last one and the reader adds it to its window: a value is
  counted once, whichever read takes it.
  """
  @spec drain() :: %{optional(scope()) => map()}
  def drain do
    @table
    |> :ets.select([{{:"$1", :_}, [], [:"$1"]}, {{:"$1", :_, :_}, [], [:"$1"]}])
    |> Enum.reduce(%{}, &drain_row/2)
  end

  defp drain_row({:hist, scope, series, bucket, _shard} = key, acc) do
    case :ets.take(@table, key) do
      [{^key, n, sum}] -> add_histogram(acc, scope, series, bucket, {n, sum})
      [] -> acc
    end
  end

  defp drain_row(counter_or_rps, acc) do
    case :ets.take(@table, counter_or_rps) do
      [{^counter_or_rps, value}] -> fold(acc, counter_or_rps, value)
      [] -> acc
    end
  end

  @doc "Discard everything accumulated so far."
  @spec clear() :: :ok
  def clear do
    :ets.delete_all_objects(@table)
    :ok
  end

  defp fold(acc, {:count, scope, key, _shard}, n), do: add_in_scope(acc, scope, :counts, key, n)
  defp fold(acc, {:rps, scope, second, _shard}, n), do: add_in_scope(acc, scope, :rps, second, n)

  defp add_in_scope(acc, scope, field, key, value) do
    scoped = Map.get(acc, scope, empty_scope())
    summed = Map.update(Map.fetch!(scoped, field), key, value, &(&1 + value))
    Map.put(acc, scope, Map.put(scoped, field, summed))
  end

  defp add_histogram(acc, scope, series, bucket, {n, sum}) do
    scoped = Map.get(acc, scope, empty_scope())

    histograms =
      Map.update(scoped.histograms, series, %{bucket => {n, sum}}, fn histogram ->
        Map.update(histogram, bucket, {n, sum}, fn {n0, s0} -> {n0 + n, s0 + sum} end)
      end)

    Map.put(acc, scope, %{scoped | histograms: histograms})
  end

  defp empty_scope, do: %{counts: %{}, rps: %{}, histograms: %{}}
end

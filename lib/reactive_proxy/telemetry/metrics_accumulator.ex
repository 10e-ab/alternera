defmodule ReactiveProxy.Telemetry.MetricsAccumulator do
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

  ## What is exact and what is sampled

    * **Counters** (`count/3`, `rps/2`) are exact: `:ets.update_counter/4` is
      atomic, and `drain/0` removes each row with `:ets.take/2`, so an
      increment lands either in the drained value or in the next window.
    * **Duration samples** (`sample/3`) are a uniform reservoir per scheduler
      (Algorithm R), sized so that a series keeps at most `sample_cap/0`
      values between two drains.
      Percentiles and averages are computed from the reservoir, so they are
      estimates once a series passes the cap, and a summary's sample count
      stops at the cap. A drain racing a writer can drop or carry over a
      handful of samples; nothing depends on them being exact.

  The table is created once from `Application.start/2` (the
  `H1Connection.init_tls_gate/0` pattern) so it is owned by the application
  starter and outlives a `PerformanceMetrics` restart.
  """

  @table :performance_metrics_accumulator
  @sample_cap 10_000
  @shard_cap_key {__MODULE__, :shard_cap}

  @type scope :: String.t() | :system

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

    cache_shard_cap()

    :ok
  end

  @doc "Samples retained per series between two drains, all schedulers together."
  @spec sample_cap() :: pos_integer()
  def sample_cap, do: shard_cap() * :erlang.system_info(:schedulers)

  # The cap is split evenly: load spreads evenly enough over schedulers that a
  # per-shard reservoir of cap/N is as good a sample as one shared reservoir.
  #
  # Read from `:persistent_term` rather than divided again per `sample/3`
  # call: the scheduler count is fixed for the life of the VM, and `sample/3`
  # runs several times per request. The lazy branch only fires when `init/0`
  # has not run (a unit test touching the module directly); it caches so the
  # `:persistent_term.put/2` global scan cannot happen twice.
  defp shard_cap do
    case :persistent_term.get(@shard_cap_key, nil) do
      nil -> cache_shard_cap()
      cap -> cap
    end
  end

  defp cache_shard_cap do
    cap = max(div(@sample_cap, :erlang.system_info(:schedulers)), 1)
    :persistent_term.put(@shard_cap_key, cap)
    cap
  end

  @doc """
  The current scheduler's shard id.

  Public so a caller emitting several metrics in one non-yielding stretch can
  resolve it once and hand it to `count/4`, `sample/4` and `rps/3` instead of
  paying the BIF in each of them — `PerformanceMetrics`'s `:total_request`
  clause does exactly that, five times per request.
  """
  @spec shard() :: pos_integer()
  def shard, do: :erlang.system_info(:scheduler_id)

  @doc "Add `n` to a counter."
  @spec count(scope(), atom(), integer()) :: :ok
  def count(scope, key, n \\ 1), do: count(scope, key, n, shard())

  @doc "`count/3` on an already-resolved shard."
  @spec count(scope(), atom(), integer(), pos_integer()) :: :ok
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

  @doc "Offer one duration sample to a series' reservoir."
  @spec sample(scope(), atom(), number()) :: :ok
  def sample(scope, key, value), do: sample(scope, key, value, shard())

  @doc "`sample/3` on an already-resolved shard."
  @spec sample(scope(), atom(), number(), pos_integer()) :: :ok
  def sample(scope, key, value, shard) do
    cap = shard_cap()
    row = {:seen, scope, key, shard}
    seen = :ets.update_counter(@table, row, 1, {row, 0})

    cond do
      seen <= cap ->
        :ets.insert(@table, {{:sample, scope, key, shard, seen}, value})

      (slot = :rand.uniform(seen)) <= cap ->
        :ets.insert(@table, {{:sample, scope, key, shard, slot}, value})

      true ->
        true
    end

    :ok
  end

  @doc """
  Remove everything accumulated so far and return it per scope:

      %{scope => %{counts: %{key => n}, samples: %{key => [value]}, rps: %{second => n}}}
  """
  @spec drain() :: %{optional(scope()) => map()}
  def drain do
    @table
    |> :ets.select([{{:"$1", :_}, [], [:"$1"]}])
    |> Enum.reduce(%{}, fn key, acc ->
      case :ets.take(@table, key) do
        [{^key, value}] -> fold(acc, key, value)
        [] -> acc
      end
    end)
  end

  @doc "Discard everything accumulated so far."
  @spec clear() :: :ok
  def clear do
    :ets.delete_all_objects(@table)
    :ok
  end

  defp fold(acc, {:count, scope, key, _shard}, n), do: add_in_scope(acc, scope, :counts, key, n)
  defp fold(acc, {:rps, scope, second, _shard}, n), do: add_in_scope(acc, scope, :rps, second, n)
  defp fold(acc, {:seen, _scope, _key, _shard}, _n), do: acc

  defp fold(acc, {:sample, scope, key, _shard, _slot}, value) do
    scoped = Map.get(acc, scope, empty_scope())
    samples = Map.update(scoped.samples, key, [value], &[value | &1])
    Map.put(acc, scope, %{scoped | samples: samples})
  end

  defp add_in_scope(acc, scope, field, key, value) do
    scoped = Map.get(acc, scope, empty_scope())
    summed = Map.update(Map.fetch!(scoped, field), key, value, &(&1 + value))
    Map.put(acc, scope, Map.put(scoped, field, summed))
  end

  defp empty_scope, do: %{counts: %{}, samples: %{}, rps: %{}}
end

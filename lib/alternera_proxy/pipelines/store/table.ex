defmodule AlterneraProxy.Pipelines.Store.Table do
  @moduledoc """
  The ETS tables of the pipeline store (spec 062, research R1, R2). They
  are created by `Application.start/2`, before the supervision tree, so
  they outlive a restart of the processes that write them.

    * `:pipeline_store` (set): one row per entry,
      `{{tenant_id, store_ref, key}, entry, last_read, seq, expires_at, indexed_at}`.
      `entry` is the map `Store.Writer` builds; `last_read` and
      `indexed_at` are native monotonic times; `expires_at` is a
      millisecond monotonic time or `:infinity` (an atom: greater than
      every number, so `expires_at < now` never holds for it).
    * `:pipeline_store_by_store` (ordered set): `{{tenant_id, store_ref, seq}, key}`,
      a store's entries in the order they were indexed, oldest first.
    * `:pipeline_store_by_tenant` (ordered set): `{{tenant_id, seq}, store_ref, key}`,
      the same for a whole tenant.
    * `:pipeline_store_stats` (set): `{{tenant_id, store_ref} | {tenant_id, :tenant},
      entries, bytes, disk_bytes, evictions, hits, misses, bypasses}`. Its
      hit, miss and bypass positions stay 0: those counts live in
      `:pipeline_store_reads`, and `read_stats/1` adds them in. A store
      that was only read has a row here too (all zeros), which is how the
      sweeps and the Stores tab find it.
    * `:pipeline_store_reads` (set): `{{{tenant_id, store_ref}, scheduler_id},
      hits, misses, bypasses}`, one row per store and scheduler.

  Only a tenant's `Store.Writer` writes the entry and index rows and the
  first four counters of its tenant; any process may read, update a row's
  `last_read` and bump the hit, miss and bypass counters.

  ## Why the read counters are per scheduler

  Every hit, miss and bypass bumps its store's counters, so with one row
  per store every scheduler serving a cached route queues on the same
  bucket lock. Measured 2026-12-01 (a GET-only `response_cache` load run,
  20,000 requests): 1,830 to 9,246 requests a second at 1.7 to 7.7 ms of
  CPU each, nearly all of the spin in `:ets.update_counter/4`'s write-lock
  wait; with a row per scheduler, 22,548 to 33,956 requests a second at
  0.6 to 0.9 ms. A scheduler's own row is one nobody else writes
  (`Telemetry.MetricsAccumulator` and `Proxy.RecordingTasks` shard the
  same way).
  """

  @entries :pipeline_store
  @by_store :pipeline_store_by_store
  @by_tenant :pipeline_store_by_tenant
  @stats :pipeline_store_stats
  @reads :pipeline_store_reads

  @doc "Creates the tables (idempotent)."
  @spec init() :: :ok
  def init do
    ensure(@entries, [
      :set,
      :public,
      :named_table,
      read_concurrency: true,
      write_concurrency: true
    ])

    ensure(@by_store, [:ordered_set, :public, :named_table, write_concurrency: true])
    ensure(@by_tenant, [:ordered_set, :public, :named_table, write_concurrency: true])
    ensure(@stats, [:set, :public, :named_table, write_concurrency: true])

    ensure(@reads, [:set, :public, :named_table, write_concurrency: true])
    :ok
  end

  defp ensure(name, opts) do
    if :ets.whereis(name) == :undefined, do: :ets.new(name, opts)
  end

  def entries, do: @entries
  def by_store, do: @by_store
  def by_tenant, do: @by_tenant
  def stats, do: @stats
  def reads, do: @reads

  # Counter positions in a stats row.
  @doc false
  def pos(:entries), do: 2
  def pos(:bytes), do: 3
  def pos(:disk_bytes), do: 4
  def pos(:evictions), do: 5
  def pos(:hits), do: 6
  def pos(:misses), do: 7
  def pos(:bypasses), do: 8

  @doc false
  def empty_stats(key), do: {key, 0, 0, 0, 0, 0, 0, 0}

  # Positions in a reads row.
  defp read_pos(:hits), do: 2
  defp read_pos(:misses), do: 3
  defp read_pos(:bypasses), do: 4

  @doc """
  Adds `increments` (`[{counter, n}]`) to the counters of `key`: a hit,
  miss or bypass to the calling scheduler's reads row, the rest to the
  stats row.
  """
  @spec bump(term(), [{atom(), integer()}]) :: :ok
  def bump(_key, []), do: :ok

  def bump(key, [{read, n}]) when read in [:hits, :misses, :bypasses] do
    row = {key, :erlang.system_info(:scheduler_id)}

    # A store that was only read is listed by its stats row too. Asked
    # only when this scheduler's row is new, so a read touches the stats
    # table once per store and scheduler, not on every hit.
    if :ets.insert_new(@reads, {row, 0, 0, 0}),
      do: :ets.insert_new(@stats, empty_stats(key))

    :ets.update_counter(@reads, row, {read_pos(read), n}, {row, 0, 0, 0})
    :ok
  end

  def bump(key, increments) do
    ops = Enum.map(increments, fn {counter, n} -> {pos(counter), n} end)
    :ets.update_counter(@stats, key, ops, empty_stats(key))
    :ok
  end

  @doc "The counters of `key` as a map (zeros when there are none)."
  @spec read_stats(term()) :: map()
  def read_stats(key) do
    stats =
      case :ets.lookup(@stats, key) do
        [row] -> stats_map(row)
        [] -> zero_stats()
      end

    Enum.reduce(1..:erlang.system_info(:schedulers), stats, fn shard, acc ->
      case :ets.lookup(@reads, {key, shard}) do
        [{_row, hits, misses, bypasses}] ->
          %{
            acc
            | hits: acc.hits + hits,
              misses: acc.misses + misses,
              bypasses: acc.bypasses + bypasses
          }

        [] ->
          acc
      end
    end)
  end

  @doc "Deletes the counters of `key`."
  @spec delete_stats(term()) :: :ok
  def delete_stats(key) do
    :ets.delete(@stats, key)
    for shard <- 1..:erlang.system_info(:schedulers), do: :ets.delete(@reads, {key, shard})
    :ok
  end

  @doc "Deletes the counters of every store of `tenant`."
  @spec delete_tenant_stats(term()) :: :ok
  def delete_tenant_stats(tenant) do
    :ets.select_delete(@stats, [{{{tenant, :_}, :_, :_, :_, :_, :_, :_, :_}, [], [true]}])
    :ets.select_delete(@reads, [{{{{tenant, :_}, :_}, :_, :_, :_}, [], [true]}])
    :ok
  end

  @doc "A stats map of zeros."
  @spec zero_stats() :: map()
  def zero_stats, do: stats_map(empty_stats(nil))

  defp stats_map({_key, entries, bytes, disk_bytes, evictions, hits, misses, bypasses}) do
    %{
      entries: entries,
      bytes: bytes,
      disk_bytes: disk_bytes,
      evictions: evictions,
      hits: hits,
      misses: misses,
      bypasses: bypasses
    }
  end
end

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
      entries, bytes, disk_bytes, evictions, hits, misses, bypasses}`.

  Only a tenant's `Store.Writer` writes the entry and index rows and the
  first four counters of its tenant; any process may read, update a row's
  `last_read` and bump the hit, miss and bypass counters.
  """

  @entries :pipeline_store
  @by_store :pipeline_store_by_store
  @by_tenant :pipeline_store_by_tenant
  @stats :pipeline_store_stats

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
    :ok
  end

  defp ensure(name, opts) do
    if :ets.whereis(name) == :undefined, do: :ets.new(name, opts)
  end

  def entries, do: @entries
  def by_store, do: @by_store
  def by_tenant, do: @by_tenant
  def stats, do: @stats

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

  @doc "Adds `increments` (`[{counter, n}]`) to the stats row `key`."
  @spec bump(term(), [{atom(), integer()}]) :: :ok
  def bump(_key, []), do: :ok

  def bump(key, increments) do
    ops = Enum.map(increments, fn {counter, n} -> {pos(counter), n} end)
    :ets.update_counter(@stats, key, ops, empty_stats(key))
    :ok
  end

  @doc "The stats row `key` as a map (zeros when there is none)."
  @spec read_stats(term()) :: map()
  def read_stats(key) do
    case :ets.lookup(@stats, key) do
      [row] -> stats_map(row)
      [] -> zero_stats()
    end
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

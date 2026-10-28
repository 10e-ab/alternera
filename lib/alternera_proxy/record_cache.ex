defmodule AlterneraProxy.RecordCache do
  @moduledoc """
  Shared, TTL-bounded ETS cache for short-lived memoization of database records
  on LiveView / render paths.

  This exists to replace per-process **process-dictionary** caches (e.g. proxy
  user / tenant / rule lookups memoized while rendering expanded monitor rows).
  Those pdict caches grew unbounded for the life of the LiveView process and were
  never invalidated, so a renamed tenant or rule kept showing a stale value.

  A single shared, public, named ETS table gives us:

    * bounded staleness — every entry carries an expiry; reads past the TTL miss
      and reload,
    * cross-session sharing — one table instead of one copy per LiveView process,
    * one place for the caching policy instead of three hand-rolled copies.

  Keys are namespaced tuples chosen by the caller, e.g. `{:proxy_user, id}`.
  Only cache immutable-enough-for-a-few-seconds records here; anything requiring
  strong consistency should read through to the database.
  """

  @table :record_cache

  @doc """
  Create the ETS table. Idempotent, safe to call from application start.
  """
  @spec init() :: :ok
  def init do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [
          :set,
          :public,
          :named_table,
          {:read_concurrency, true},
          {:write_concurrency, true}
        ])

        :ok

      _ ->
        :ok
    end
  end

  @doc """
  Look up `key`. Returns `{:ok, value}` when present and unexpired, `:miss`
  otherwise (including when the entry has expired or the table does not exist).
  """
  @spec get(term()) :: {:ok, term()} | :miss
  def get(key) do
    case :ets.lookup(@table, key) do
      [{^key, value, expires_at}] ->
        if System.monotonic_time(:millisecond) < expires_at do
          {:ok, value}
        else
          :ets.delete(@table, key)
          :miss
        end

      [] ->
        :miss
    end
  rescue
    # Table not created yet (e.g. in isolated unit tests) — behave as a miss.
    ArgumentError -> :miss
  end

  @doc """
  Drop `key`, so the next read misses and reloads. Returns `:ok` whether or not
  an entry was present.

  Callers that own a key namespace use this to cut the TTL short when the
  underlying record changes — see `AlterneraProxy.Accounts.TenantCache`.
  """
  @spec delete(term()) :: :ok
  def delete(key) do
    :ets.delete(@table, key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Drop every entry whose key matches `key_pattern`, an `:ets` match pattern
  (`{:my_tag, :_, :_}`).
  """
  @spec match_delete(term()) :: :ok
  def match_delete(key_pattern) do
    :ets.match_delete(@table, {key_pattern, :_, :_})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Cache `value` under `key` for `ttl_ms` milliseconds. Returns `value` so it can
  be used inline at a load site.
  """
  @spec put(term(), term(), non_neg_integer()) :: term()
  def put(key, value, ttl_ms) do
    expires_at = System.monotonic_time(:millisecond) + ttl_ms
    :ets.insert(@table, {key, value, expires_at})
    value
  rescue
    ArgumentError -> value
  end
end

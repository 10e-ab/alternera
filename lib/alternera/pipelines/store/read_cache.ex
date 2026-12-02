defmodule Alternera.Pipelines.Store.ReadCache do
  @moduledoc """
  This node's copy of recently read entries of persistent pipeline stores
  (`Store.Persistent`), and of their entry counts.

  **Entries.** `get/1` answers a read from the copy while it is younger
  than the store's `read_cache_ms` and the entry itself has not expired;
  a key that is not there is remembered as absent too. Only reads use it:
  every write, `if_absent` and update goes to the database. A write drops
  its key here at once and, through PubSub, on every other node
  (`drop/1`, `drop_store/2`), so a copy is normally replaced within
  milliseconds; `read_cache_ms` bounds how old a read can be when a
  broadcast is lost. A read takes its store's generation here
  (`token/1`) before it asks the database and keeps what it got only
  while no drop of that store or its tenant has bumped it since, so a
  read that started before a write cannot put the old value back after
  the write's drop.

  The copy holds at most #{10_000} entries and no value over #{64} KiB.
  When it is full, the entries past their `read_cache_ms` go first, then
  the whole copy.

  **Counts.** `counts/1` and `put_counts/3` keep each store's entry and
  byte counts for #{10} s, so checking a store's limits on a write does not
  count its rows every time.

  This process owns both tables and listens on the broadcast topic. A
  node without it (before it starts) caches nothing.
  """

  use GenServer

  @entries :pipeline_store_read_cache
  @counts :pipeline_store_persistent_counts
  @topic "pipeline_store_read_cache"
  @max_entries 10_000
  @max_value_bytes 64 * 1024
  @counts_ms 10_000
  @generations :pipeline_store_read_cache_generations

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @typedoc "A cached read: the entry, or `:absent`."
  @type found ::
          %{
            value: term(),
            bytes: non_neg_integer(),
            written_ms: integer(),
            expires_ms: integer() | nil
          }
          | :absent

  @doc "The cached read of `key` (`{tenant, store_name, stored_key}`), or `:miss`."
  @spec get(tuple()) :: {:hit, found()} | :miss
  def get(key) do
    now = now_ms()

    case lookup(@entries, key) do
      [{^key, :absent, valid_until}] when valid_until > now ->
        {:hit, :absent}

      [{^key, %{expires_ms: expires} = found, valid_until}]
      when valid_until > now and (expires == nil or expires > now) ->
        {:hit, found}

      _none_or_stale ->
        :miss
    end
  end

  @doc """
  The generation of `key`'s store and tenant here: a drop of a key of the
  store, of the store or of the tenant bumps it. A read takes it before
  asking the database and hands it to `put/4`.
  """
  @spec token(tuple()) :: {non_neg_integer(), non_neg_integer()}
  def token({tenant, name, _key}), do: {generation(tenant), generation({tenant, name})}

  @doc """
  Remembers a read of `key` for `read_cache_ms` (0: not at all), unless a
  drop came since `token` was taken: then the read may hold a value a
  write has replaced.
  """
  @spec put(tuple(), found(), non_neg_integer(), non_neg_integer()) :: :ok
  def put(_key, _found, 0, _token), do: :ok
  def put(_key, %{bytes: bytes}, _ms, _token) when bytes > @max_value_bytes, do: :ok

  def put(key, found, read_cache_ms, token) do
    if table?(@entries) and token(key) == token do
      now = now_ms()
      make_room(now)
      :ets.insert(@entries, {key, found, now + read_cache_ms})
      # A drop between the check and the insert bumped the generation
      # before deleting; whichever came first, the stale copy goes.
      if token(key) != token, do: :ets.delete(@entries, key)
    end

    :ok
  end

  @doc "Drops `key` here and on every other node: a write to it."
  @spec drop(tuple()) :: :ok
  def drop(key) do
    drop_here({:key, key})
    broadcast({:key, key})
  end

  @doc "Drops every key of one store here and on every other node."
  @spec drop_store(binary(), String.t()) :: :ok
  def drop_store(tenant, name) do
    drop_here({:store, tenant, name})
    broadcast({:store, tenant, name})
  end

  @doc "Drops every key of `tenant` here and on every other node."
  @spec drop_tenant(binary()) :: :ok
  def drop_tenant(tenant) do
    drop_here({:tenant, tenant})
    broadcast({:tenant, tenant})
  end

  @doc "Drops every key of `tenant` on this node only."
  @spec drop_tenant_here(binary()) :: :ok
  def drop_tenant_here(tenant), do: drop_here({:tenant, tenant})

  @doc "The tenant keys this node holds read copies or counts of."
  @spec tenants_here() :: [binary()]
  def tenants_here do
    entries =
      if table?(@entries),
        do: :ets.select(@entries, [{{{:"$1", :_, :_}, :_, :_}, [], [:"$1"]}]),
        else: []

    counts =
      if table?(@counts),
        do: :ets.select(@counts, [{{{:"$1", :_}, :_, :_}, [], [:"$1"]}]),
        else: []

    Enum.uniq(entries ++ counts)
  end

  @doc "The counts of a store read within the last #{@counts_ms} ms, or `:miss`."
  @spec counts({binary(), String.t()}) :: {:ok, map()} | :miss
  def counts(store) do
    now = now_ms()

    case lookup(@counts, store) do
      [{^store, counts, at}] when now - at < @counts_ms -> {:ok, counts}
      _none_or_old -> :miss
    end
  end

  @doc "Remembers a store's counts (`%{entries, bytes}`)."
  @spec put_counts({binary(), String.t()}, map()) :: :ok
  def put_counts(store, counts) do
    if table?(@counts), do: :ets.insert(@counts, {store, counts, now_ms()})
    :ok
  end

  @doc """
  Changes the remembered counts of a store, if any, by `entries` and
  `bytes`: a write that added or removed rows.
  """
  @spec count_change({binary(), String.t()}, integer(), integer()) :: :ok
  def count_change(store, entries, bytes) do
    case lookup(@counts, store) do
      [{^store, counts, at}] ->
        :ets.insert(
          @counts,
          {store, %{counts | entries: counts.entries + entries, bytes: counts.bytes + bytes}, at}
        )

      [] ->
        :ok
    end

    :ok
  end

  # -- server -----------------------------------------------------------------

  @impl true
  def init(_opts) do
    for table <- [@entries, @counts, @generations], not table?(table) do
      :ets.new(table, [:set, :public, :named_table, read_concurrency: true])
    end

    Phoenix.PubSub.subscribe(Alternera.PubSub, @topic)
    {:ok, %{}}
  end

  @impl true
  # This node dropped its own copy before broadcasting; a second drop
  # here would bump the generation again and fail a read that began after.
  def handle_info({:store_read_cache_drop, from, _what}, state) when from == node(),
    do: {:noreply, state}

  def handle_info({:store_read_cache_drop, _from, what}, state) do
    drop_here(what)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # -- helpers ----------------------------------------------------------------

  defp broadcast(what) do
    Phoenix.PubSub.broadcast_from(
      Alternera.PubSub,
      self(),
      @topic,
      {:store_read_cache_drop, node(), what}
    )

    :ok
  rescue
    # No PubSub (a node that runs the store alone, in a test).
    ArgumentError -> :ok
  end

  defp drop_here(what) do
    # Bumped before the delete: see `put/4`.
    case what do
      {:key, {tenant, name, _key}} -> bump({tenant, name})
      {:store, tenant, name} -> bump({tenant, name})
      {:tenant, tenant} -> bump(tenant)
    end

    if table?(@entries) do
      case what do
        {:key, key} ->
          :ets.delete(@entries, key)

        {:store, tenant, name} ->
          :ets.match_delete(@entries, {{tenant, name, :_}, :_, :_})
          if table?(@counts), do: :ets.delete(@counts, {tenant, name})

        {:tenant, tenant} ->
          :ets.match_delete(@entries, {{tenant, :_, :_}, :_, :_})
          if table?(@counts), do: :ets.match_delete(@counts, {{tenant, :_}, :_, :_})
      end
    end

    :ok
  end

  defp make_room(now) do
    if :ets.info(@entries, :size) >= @max_entries do
      :ets.select_delete(@entries, [{{:_, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}])
      if :ets.info(@entries, :size) >= @max_entries, do: :ets.delete_all_objects(@entries)
    end
  end

  # One row per store and per tenant a drop has reached on this node; a
  # tenant's drop removes its stores' rows, its own bump covering them.
  defp generation(of) do
    case lookup(@generations, of) do
      [{^of, n}] -> n
      [] -> 0
    end
  end

  defp bump(of) do
    if table?(@generations) do
      :ets.update_counter(@generations, of, 1, {of, 0})
      if is_binary(of), do: :ets.match_delete(@generations, {{of, :_}, :_})
    end
  end

  defp lookup(table, key) do
    if table?(table), do: :ets.lookup(table, key), else: []
  end

  defp table?(table), do: :ets.whereis(table) != :undefined

  defp now_ms, do: System.os_time(:millisecond)
end

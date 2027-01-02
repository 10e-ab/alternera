defmodule Alternera.Pipelines.Store.Writer do
  @moduledoc """
  Writes a tenant's rows of the pipeline store (spec 062, research R1, R2).

  The writers run under a `PartitionSupervisor`
  (`Alternera.Pipelines.Store.Writers`) and a tenant's writes all go
  to one of them, chosen by the tenant id. One writer per tenant makes
  every read-modify-write (put if absent, replace if present, increment,
  merge) atomic without a lock, and lets eviction and the entry and byte
  counters be kept by a single process: no two writers ever touch the
  same tenant's rows. Reads do not come here (`Store.get/4` reads ETS in
  the caller's process).

  A write first removes the key's current row, then makes room: while
  the store or the tenant would be over a limit (`Store.Limits`) it
  evicts the oldest row of the store (or of the tenant, for a tenant cap)
  in index order, giving a row read since it was indexed a second chance
  (moved to the end of the order) up to #{64} times per eviction. That is
  the CLOCK approximation of least-recently-used: reads cost one
  `update_element`, never an index write.

  Every call is made with a 5 s timeout; `Store` turns an exit into
  `{:error, :store_unavailable}` and logs it.
  """

  use GenServer

  alias Alternera.BinarySlice
  alias Alternera.Pipelines.Store.Copies
  alias Alternera.Pipelines.Store.Ops
  alias Alternera.Pipelines.Store.Table
  alias Alternera.Plugin.Body

  @second_chances 64

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(_opts), do: {:ok, %{}}

  @impl true
  def handle_call({:put, key, entry, opts, limits}, _from, state),
    do: {:reply, do_put(key, entry, opts, limits), state}

  def handle_call({:update, key, mode, opts, limits, shape}, _from, state),
    do: {:reply, do_update(key, mode, opts, limits, shape), state}

  def handle_call({:delete, key}, _from, state), do: {:reply, {:ok, remove(key, :deleted)}, state}

  # Rows of a synchronized store this node no longer owns (`Store.Sweeper`).
  # `[{key, seq}]`: rows found on a node that does not own them
  # (`Store.drop_unowned/2`). A row written or read since has a new `seq`
  # and stays: a write that fell back here meanwhile is not lost, and the
  # next sweep looks at it again.
  def handle_call({:drop_keys, keys}, _from, state) do
    dropped =
      Enum.count(keys, fn {key, seq} ->
        match?(
          [{_key, _entry, _read, ^seq, _expires_at, _indexed}],
          :ets.lookup(Table.entries(), key)
        ) and
          remove(key, :deleted)
      end)

    {:reply, {:ok, dropped}, state}
  end

  def handle_call({:clear, tenant, store_ref}, _from, state) do
    keys =
      Table.by_store()
      |> :ets.select([{{{tenant, store_ref, :_}, :"$1"}, [], [:"$1"]}])
      |> Enum.map(&{tenant, store_ref, &1})

    {:reply, {:ok, Enum.count(keys, &remove(&1, :deleted))}, state}
  end

  # The entries whose key starts with `prefix`: a response cache's
  # Accept-Encoding variants of one key (`Store.delete_prefix/3`). A key
  # stored by its hash is matched on its readable key.
  def handle_call({:delete_prefix, tenant, store_ref, prefix}, _from, state) do
    n = byte_size(prefix)

    starts = fn k ->
      {:andalso, {:>=, {:byte_size, k}, n}, {:==, {:binary_part, k, 0, n}, prefix}}
    end

    hashed =
      {:andalso, {:>=, {:byte_size, :"$1"}, 7}, {:==, {:binary_part, :"$1", 0, 7}, "sha256:"}}

    count =
      Table.by_store()
      |> :ets.select([
        {{{tenant, store_ref, :_}, :"$1"}, [{:orelse, starts.(:"$1"), hashed}], [:"$1"]}
      ])
      |> Enum.filter(fn k ->
        String.starts_with?(k, prefix) or readable_starts_with?({tenant, store_ref, k}, prefix)
      end)
      |> Enum.count(&remove({tenant, store_ref, &1}, :deleted))

    {:reply, {:ok, count}, state}
  end

  # A store that is gone for good (a cache container's entries of an old
  # pipeline version): its entries and its counters.
  def handle_call({:drop_store, tenant, store_ref}, _from, state) do
    Table.by_store()
    |> :ets.select([{{{tenant, store_ref, :_}, :"$1"}, [], [:"$1"]}])
    |> Enum.each(&remove({tenant, store_ref, &1}, :deleted))

    Table.delete_stats({tenant, store_ref})
    {:reply, :ok, state}
  end

  def handle_call({:drop_tenant, tenant}, _from, state) do
    Table.by_tenant()
    |> :ets.select([{{{tenant, :_}, :"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.each(fn {store_ref, key} -> remove({tenant, store_ref, key}, :deleted) end)

    Table.delete_tenant_stats(tenant)
    {:reply, :ok, state}
  end

  def handle_call({:expire, keys, now_ms}, _from, state) do
    removed =
      Enum.count(keys, fn key ->
        case :ets.lookup(Table.entries(), key) do
          [{^key, _entry, _read, _seq, expires_at, _indexed}] when expires_at < now_ms ->
            remove(key, :expired)

          _gone_or_renewed ->
            false
        end
      end)

    {:reply, {:ok, removed}, state}
  end

  # -- put --------------------------------------------------------------------

  defp do_put({tenant, store_ref, _k} = key, entry, opts, limits) do
    now_ms = System.monotonic_time(:millisecond)

    case live_row(key, now_ms) do
      {:ok, _row} when opts.if_absent ->
        {:error, :store_key_exists}

      _absent_or_replaceable ->
        # A seed's entry is written as `age_ms` old (spec 067): its age and
        # its lifetime both count from then.
        written_at = now_ms - Map.get(opts, :age_ms, 0)
        expires_at = expires_at(opts.ttl_ms, limits, written_at)
        write(tenant, store_ref, key, %{entry | written_at: written_at}, expires_at, limits)
    end
  end

  # -- update -----------------------------------------------------------------

  # The caller validated `mode`; the writer applies it to what is stored
  # now and builds the entry from `{readable_key, kind}`. That is data, not
  # a function, so the message can come from another node.
  defp do_update({tenant, store_ref, _k} = key, mode, opts, limits, {readable, kind}) do
    now_ms = System.monotonic_time(:millisecond)

    {current, old_expiry} =
      case live_row(key, now_ms) do
        {:ok, {_key, entry, _read, _seq, expires_at, _indexed}} ->
          {{:ok, entry.value}, expires_at}

        :none ->
          {:none, nil}
      end

    with {:ok, value, created} <- Ops.apply(current, mode, opts) do
      expires_at =
        cond do
          opts.ttl_ms != nil -> expires_at(opts.ttl_ms, limits, now_ms)
          created -> expires_at(nil, limits, now_ms)
          true -> old_expiry
        end

      entry = %{entry(key, readable, kind, value) | written_at: now_ms}

      case write(tenant, store_ref, key, entry, expires_at, limits) do
        :ok -> {:ok, value, %{created: created}}
        {:error, _reason} = error -> error
      end
    end
  end

  # -- writing, removing, evicting -------------------------------------------

  defp write(tenant, store_ref, key, entry, expires_at, limits) do
    cond do
      entry.bytes > limits.max_bytes or entry.bytes > limits.tenant_max_bytes ->
        {:error, :store_value_too_large}

      entry.kind == :value and entry.bytes > limits.max_value_bytes ->
        {:error, :store_value_too_large}

      true ->
        old_file = file_of(key)
        remove(key, :replaced)
        make_room(tenant, store_ref, entry.bytes, limits)
        insert(tenant, store_ref, key, entry, expires_at)
        if old_file && old_file != entry_file(entry), do: Body.release(old_file)
        :ok
    end
  end

  defp insert(tenant, store_ref, {_t, _r, k} = key, entry, expires_at) do
    seq = :erlang.unique_integer([:monotonic, :positive])
    now = System.monotonic_time()

    :ets.insert(Table.entries(), {key, entry, now, seq, expires_at, now})
    :ets.insert(Table.by_store(), {{tenant, store_ref, seq}, k})
    :ets.insert(Table.by_tenant(), {{tenant, seq}, store_ref, k})

    counts = [entries: 1, bytes: entry.bytes, disk_bytes: entry.disk_bytes]
    Table.bump({tenant, store_ref}, counts)
    Table.bump({tenant, :tenant}, counts)
  end

  # Whether the row of `key` has a readable key that starts with `prefix`
  # (a key stored by its hash, `{:delete_prefix, …}`).
  defp readable_starts_with?(key, prefix) do
    case :ets.lookup(Table.entries(), key) do
      [{^key, entry, _read, _seq, _expires_at, _indexed}] ->
        String.starts_with?(entry.readable_key, prefix)

      [] ->
        false
    end
  end

  # Removes the row of `key` and its index rows; true when there was one.
  # `why` is `:evicted` (counted in the store's row and the tenant's, which
  # the Stores tab totals), `:expired`, `:replaced` or `:deleted`. A
  # replaced row's file is `write/6`'s to release: the new entry may keep
  # it.
  defp remove({tenant, store_ref, _k} = key, why) do
    case :ets.take(Table.entries(), key) do
      [{^key, entry, _read, seq, _expires_at, _indexed}] ->
        :ets.delete(Table.by_store(), {tenant, store_ref, seq})
        :ets.delete(Table.by_tenant(), {tenant, seq})

        counts = [entries: -1, bytes: -entry.bytes, disk_bytes: -entry.disk_bytes]
        counts = if why == :evicted, do: [{:evictions, 1} | counts], else: counts
        Table.bump({tenant, store_ref}, counts)
        Table.bump({tenant, :tenant}, counts)

        if why != :replaced, do: Body.release(entry_file(entry))
        true

      [] ->
        false
    end
  end

  # Evicts until the new entry fits. Running out of rows while still over a
  # limit cannot happen while the counters are right: `write/6` refused an
  # entry larger than the store's or the tenant's byte budget, and every
  # entry limit is at least 1. Should the counters ever drift, the write
  # goes ahead rather than failing: the limits bound memory, they do not
  # decide correctness.
  defp make_room(tenant, store_ref, bytes, limits) do
    evict_while(fn -> over_store?(tenant, store_ref, bytes, limits) end, fn ->
      oldest_in_store(tenant, store_ref)
    end)

    evict_while(fn -> over_tenant?(tenant, bytes, limits) end, fn -> oldest_in_tenant(tenant) end)
  end

  defp over_store?(tenant, store_ref, bytes, limits) do
    stats = Table.read_stats({tenant, store_ref})
    stats.entries + 1 > limits.max_entries or stats.bytes + bytes > limits.max_bytes
  end

  defp over_tenant?(tenant, bytes, limits) do
    stats = Table.read_stats({tenant, :tenant})
    # What the copies of the tenant's persistent stores take counts too, and
    # cannot be evicted: a quarter of the limit is never theirs.
    {copied, copied_bytes} = Copies.usage(tenant)
    entries = limits.tenant_max_entries
    most_bytes = limits.tenant_max_bytes

    stats.entries + 1 > max(entries - copied, min(entries, div(entries, 4) + 1)) or
      stats.bytes + bytes > max(most_bytes - copied_bytes, div(most_bytes, 4))
  end

  defp evict_while(over?, oldest) do
    if over?.() do
      case evict_one(oldest, @second_chances) do
        :evicted -> evict_while(over?, oldest)
        :empty -> :ok
      end
    else
      :ok
    end
  end

  # Takes the oldest indexed row; a row read since it was indexed goes to
  # the end of the order instead, `chances` times at most.
  defp evict_one(oldest, chances) do
    case oldest.() do
      nil ->
        :empty

      key ->
        case :ets.lookup(Table.entries(), key) do
          [{^key, _entry, last_read, _seq, _expires_at, indexed_at}]
          when last_read > indexed_at and chances > 0 ->
            reindex(key)
            evict_one(oldest, chances - 1)

          [_row] ->
            remove(key, :evicted)
            :evicted

          [] ->
            :empty
        end
    end
  end

  defp reindex({tenant, store_ref, k} = key) do
    [{^key, entry, last_read, seq, expires_at, _indexed}] = :ets.lookup(Table.entries(), key)
    new_seq = :erlang.unique_integer([:monotonic, :positive])
    now = System.monotonic_time()

    :ets.delete(Table.by_store(), {tenant, store_ref, seq})
    :ets.delete(Table.by_tenant(), {tenant, seq})
    :ets.insert(Table.entries(), {key, entry, last_read, new_seq, expires_at, now})
    :ets.insert(Table.by_store(), {{tenant, store_ref, new_seq}, k})
    :ets.insert(Table.by_tenant(), {{tenant, new_seq}, store_ref, k})
  end

  defp oldest_in_store(tenant, store_ref) do
    case :ets.next(Table.by_store(), {tenant, store_ref, 0}) do
      {^tenant, ^store_ref, _seq} = index_key ->
        [{^index_key, k}] = :ets.lookup(Table.by_store(), index_key)
        {tenant, store_ref, k}

      _other ->
        nil
    end
  end

  defp oldest_in_tenant(tenant) do
    case :ets.next(Table.by_tenant(), {tenant, 0}) do
      {^tenant, _seq} = index_key ->
        [{^index_key, store_ref, k}] = :ets.lookup(Table.by_tenant(), index_key)
        {tenant, store_ref, k}

      _other ->
        nil
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp live_row(key, now_ms) do
    case :ets.lookup(Table.entries(), key) do
      [{^key, _entry, _read, _seq, expires_at, _indexed} = row] when expires_at >= now_ms ->
        {:ok, row}

      _absent_or_expired ->
        :none
    end
  end

  defp expires_at(0, _limits, _now_ms), do: :infinity
  defp expires_at(nil, %{ttl_ms: :infinity}, _now_ms), do: :infinity
  defp expires_at(nil, %{ttl_ms: ttl_ms}, now_ms), do: now_ms + ttl_ms
  defp expires_at(ttl_ms, _limits, now_ms), do: now_ms + ttl_ms

  defp file_of(key) do
    case :ets.lookup(Table.entries(), key) do
      [{^key, entry, _read, _seq, _expires_at, _indexed}] -> entry_file(entry)
      [] -> nil
    end
  end

  @doc false
  def entry_file(%{value: value}), do: value_file(value)

  # `value` with no binary cut from a larger one: a header value is a slice
  # of the head it was read in, and stored so it keeps the whole head in
  # memory, which the byte count does not see.
  defp detached(value) when is_binary(value), do: BinarySlice.detach(value)
  defp detached([head | tail]), do: [detached(head) | detached(tail)]

  defp detached(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> detached() |> List.to_tuple()

  defp detached(value) when is_map(value),
    do: value |> :maps.to_list() |> detached() |> :maps.from_list()

  defp detached(value), do: value

  @doc """
  The entry of `value` under the store key `{tenant, store_ref,
  stored_key}`, measured: what a write inserts (its `written_at` is set
  when it is written).
  """
  @spec entry(tuple(), String.t(), atom(), term()) :: map()
  def entry({_tenant, _ref, stored_key}, readable, kind, value) do
    value = detached(value)
    bytes = :erlang.external_size(value) + byte_size(stored_key)

    disk_bytes =
      case entry_file(%{value: value}) do
        {:file, _path, size} -> size
        nil -> 0
      end

    %{
      readable_key: readable,
      kind: kind,
      value: value,
      bytes: bytes,
      disk_bytes: disk_bytes,
      written_at: 0
    }
  end

  defp value_file(%{} = value) when not is_struct(value) do
    case Map.get(value, "body", Map.get(value, :body)) do
      {:file, _path, _size} = file -> file
      _other -> nil
    end
  end

  defp value_file(_value), do: nil
end

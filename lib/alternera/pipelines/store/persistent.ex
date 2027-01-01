defmodule Alternera.Pipelines.Store.Persistent do
  @moduledoc """
  The persistent kind of a named pipeline store
  (`docs/design/PERSISTENT_STORE_DESIGN.md`): its entries are rows of
  `pipeline_store_entries` (`Pipelines.StoreEntry`), shared by every proxy
  instance and kept through restarts. `Pipelines.Store` routes here every
  operation on a store whose mode is `{:persistent, settings}`
  (`Store.Limits.mode/2`); the functions take the store's name and the
  key as stored (a key over 1 KiB by its hash).

  A row's key is the tenant, the environment, the store's name and the
  key: an environment's store key (`Store.Scope.environment/2`) writes its
  own rows, and the default environment's rows carry the nil UUID
  (all zeros), since a key column cannot be null. Deleting an environment deletes its rows
  (`Environment`'s destroy); the tenant's go with the tenant (a foreign
  key).

  **Atomicity** is the database's. A put is one statement
  (`INSERT … ON CONFLICT`); `if_absent` refuses a live row and replaces an
  expired one in that statement. An update locks the row
  (`SELECT … FOR UPDATE`), computes the new value with `Store.Ops`, as the
  in-memory kinds do, and writes it in the same transaction, so updates of
  one key queue behind each other across every instance. Two first
  updates of a missing key both try to insert it; the one that loses
  starts again and finds the row.

  **Values** are written with `:erlang.term_to_binary/1` and read with
  `Plug.Crypto.non_executable_binary_to_term(bin, [:safe])`. **Times**
  are the database's `now()`.

  **Reads** go through this node's `Store.ReadCache` first, for the
  store's `read_cache_ms`; every write drops the key there and on every
  other node.

  **Limits.** `max_value_bytes` bounds one value; `max_entries` and
  `max_bytes` bound the whole store, across the cluster, from counts kept
  for 10 s (`ReadCache.counts/1`). A new key in a full store follows the
  store's `when_full`: `:refuse` answers `:store_full` (a key that is there
  can still be written), `:evict` first deletes #{10} rows of the store,
  those that expire soonest and then the oldest. The tenant's caps bound
  memory and do not apply: these rows are not in memory.

  Every statement has a #{2_000} ms timeout. A failure is logged and
  answers `:store_unavailable`. While the database is offline
  (`Proxy.DatabaseHealth.offline?/0`) that is the answer at once, with
  nothing waited for, and in the seconds before that is known a statement is
  given up after #{2_000} ms (`DatabaseHealth.Waiting`). A value the read cache still holds is answered as
  before, and no longer than before: an older one could be a counter or a lock
  that has moved on.
  """

  require Logger

  alias Alternera.Pipelines.Store.Ops
  alias Alternera.Pipelines.Store.ReadCache
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Pipelines.Store.Table
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.DatabaseHealth.Waiting
  alias Alternera.Repo
  alias Alternera.StepWait

  @table "pipeline_store_entries"
  @timeout 2_000
  @evict_batch 10
  @sweep_batch 1_000
  @sweep_batches 10
  @live "(expires_at IS NULL OR expires_at > now())"
  @pk "tenant_id = $1 AND environment_id = $2 AND store = $3 AND key = $4"
  # The default environment's rows (`Store.Scope`): a key column cannot be
  # null.
  @default_environment "00000000-0000-0000-0000-000000000000"

  @typedoc "A persistent store's own settings, from its `StoreConfig` row."
  @type settings :: %{when_full: :refuse | :evict, read_cache_ms: non_neg_integer()}

  # -- reads ----------------------------------------------------------------

  @doc "The entry of `key`, as `Store.lookup/3` answers it."
  @spec lookup(binary(), String.t(), String.t(), settings()) ::
          {:ok, map()} | :miss | {:error, atom()}
  def lookup(tenant, name, key, settings) do
    cache_key = {tenant, name, key}

    case ReadCache.get(cache_key) do
      {:hit, found} ->
        answer(found)

      :miss ->
        token = ReadCache.token(cache_key)

        with {:ok, uuid} <- uuid(tenant),
             {:ok, rows} <- StepWait.run(fn -> read(uuid, tenant, name, key) end),
             {:ok, found} <- found(rows, {tenant, name}) do
          ReadCache.put(cache_key, found, settings.read_cache_ms, token)
          answer(found)
        end
    end
  end

  defp read(uuid, tenant, name, key) do
    query(
      "SELECT value, value_bytes, #{ms("written_at")}, #{ms("expires_at")} " <>
        "FROM #{@table} WHERE #{@pk} AND #{@live}",
      uuid ++ [name, key],
      {tenant, name, "read"}
    )
  end

  defp found([], _store), do: {:ok, :absent}

  defp found([[bin, bytes, written_ms, expires_ms]], store) do
    with {:ok, value} <- decode(bin, store) do
      {:ok, %{value: value, bytes: bytes, written_ms: written_ms, expires_ms: expires_ms}}
    end
  end

  defp answer(:absent), do: :miss

  defp answer(found),
    do:
      {:ok,
       %{value: found.value, kind: :value, bytes: found.bytes, age_s: age_s(found.written_ms)}}

  @doc "The lifetime `key` was written with, as `Store.lifetime_ms/3` answers it."
  @spec lifetime_ms(binary(), String.t(), String.t()) ::
          {:ok, non_neg_integer() | nil} | :miss | {:error, atom()}
  def lifetime_ms(tenant, name, key) do
    with {:ok, uuid} <- uuid(tenant),
         {:ok, rows} <-
           query(
             "SELECT #{ms("expires_at")} - #{ms("written_at")} FROM #{@table} WHERE #{@pk} AND #{@live}",
             uuid ++ [name, key],
             {tenant, name, "read the lifetime"}
           ) do
      case rows do
        [[ms]] -> {:ok, ms}
        [] -> :miss
      end
    end
  end

  @doc "The live entries, oldest written first, as `Store.entries/3` answers them."
  @spec entries(binary(), String.t(), String.t(), pos_integer()) ::
          {:ok, [map()], %{truncated: boolean()}} | {:error, atom()}
  def entries(tenant, name, prefix, limit) do
    with {:ok, uuid} <- uuid(tenant),
         {:ok, rows} <-
           query(
             "SELECT readable_key, value, #{ms("written_at")} FROM #{@table} " <>
               "WHERE tenant_id = $1 AND environment_id = $2 AND store = $3 AND #{@live} AND starts_with(readable_key, $4) " <>
               "ORDER BY written_at, key LIMIT $5",
             uuid ++ [name, prefix, limit + 1],
             {tenant, name, "list the entries"}
           ) do
      {taken, rest} = Enum.split(rows, limit)

      listed =
        Enum.flat_map(taken, fn [readable, bin, written_ms] ->
          case decode(bin, {tenant, name}) do
            {:ok, value} -> [%{key: readable, value: value, age_s: age_s(written_ms)}]
            {:error, _reason} -> []
          end
        end)

      {:ok, listed, %{truncated: rest != []}}
    end
  end

  @doc """
  A page of the live keys in key order, as `Store.list_keys/3` answers
  it; `next` is the last key of the page, the `after` of the next.
  """
  @spec list_keys(binary(), String.t(), String.t() | nil, pos_integer()) ::
          %{keys: [map()], next: String.t() | nil}
  def list_keys(tenant, name, after_key, limit) do
    after_key = if is_binary(after_key), do: after_key, else: ""

    with {:ok, uuid} <- uuid(tenant),
         {:ok, rows} <-
           query(
             "SELECT key, readable_key, value_bytes, #{ms("written_at")}, #{ms("expires_at")} " <>
               "FROM #{@table} WHERE tenant_id = $1 AND environment_id = $2 AND store = $3 AND key > $4 AND #{@live} " <>
               "ORDER BY key LIMIT $5",
             uuid ++ [name, after_key, limit + 1],
             {tenant, name, "list the keys"}
           ) do
      {taken, rest} = Enum.split(rows, limit)
      now = now_ms()

      keys =
        for [key, readable, bytes, written_ms, expires_ms] <- taken do
          %{
            key: readable,
            stored_key: key,
            kind: :value,
            bytes: bytes,
            disk_bytes: 0,
            age_s: age_s(written_ms),
            ttl_s: if(expires_ms, do: max(div(expires_ms - now, 1000), 0))
          }
        end

      next = if rest != [] and taken != [], do: taken |> List.last() |> hd(), else: nil
      %{keys: keys, next: next}
    else
      {:error, _reason} -> %{keys: [], next: nil}
    end
  end

  @doc "The store's live entries and their bytes; remembered for the limits."
  @spec stats(binary(), String.t()) ::
          {:ok, %{entries: integer(), bytes: integer()}} | {:error, atom()}
  def stats(tenant, name) do
    with {:ok, uuid} <- uuid(tenant), do: count(uuid, {tenant, name})
  end

  # -- writes ---------------------------------------------------------------

  @doc """
  Writes `value` under `key`. `opts` are `Store.put/5`'s resolved write
  options (`if_absent`, `ttl_ms`, `age_ms`).
  """
  @spec put(binary(), String.t(), String.t(), String.t(), term(), map(), map(), settings()) ::
          :ok | {:error, atom()}
  def put(tenant, name, key, readable, value, opts, limits, settings) do
    bytes = :erlang.external_size(value) + byte_size(key)
    store = {tenant, name}

    with {:ok, uuid} <- uuid(tenant),
         :ok <- fits(bytes, limits) do
      row = %{
        uuid: uuid,
        name: name,
        key: key,
        readable: readable,
        bin: :erlang.term_to_binary(value),
        bytes: bytes,
        age_ms: Map.get(opts, :age_ms, 0),
        ttl_ms: ttl_ms(opts.ttl_ms, limits)
      }

      result =
        cond do
          not full?(uuid, store, bytes, limits) ->
            upsert(row, opts.if_absent, store)

          # A key that is there is replaced without evicting: the write
          # adds no entry. Only a new one makes room.
          settings.when_full == :evict ->
            case put_when_full(row, opts.if_absent, store) do
              {:error, :store_full} -> evict_and_put(row, opts.if_absent, store)
              replaced_or_error -> replaced_or_error
            end

          true ->
            put_when_full(row, opts.if_absent, store)
        end

      ReadCache.drop({tenant, name, key})

      case result do
        {:ok, true} -> ReadCache.count_change(store, 1, bytes)
        _replaced_or_error -> :ok
      end

      if match?({:ok, _new?}, result), do: :ok, else: result
    end
  end

  defp evict_and_put(row, if_absent, store) do
    transaction(store, "write", fn ->
      evict!(row, store)

      case upsert(row, if_absent, store) do
        {:ok, new?} -> new?
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # One statement. With `if_absent` a live row stops it (no row returned);
  # an expired one is replaced. Returns whether the key is new.
  defp upsert(row, if_absent, store) do
    sql =
      "INSERT INTO #{@table} AS e " <>
        "(tenant_id, environment_id, store, key, readable_key, value, value_bytes, written_at, expires_at) " <>
        "VALUES ($1, $2, $3, $4, $5, $6, $7, #{written_at(8)}, #{expires_at(8, 9)}) " <>
        "ON CONFLICT (tenant_id, environment_id, store, key) DO UPDATE SET readable_key = EXCLUDED.readable_key, " <>
        "value = EXCLUDED.value, value_bytes = EXCLUDED.value_bytes, " <>
        "written_at = EXCLUDED.written_at, expires_at = EXCLUDED.expires_at " <>
        if(if_absent, do: "WHERE e.expires_at IS NOT NULL AND e.expires_at <= now() ", else: "") <>
        "RETURNING (xmax = 0)"

    case query(sql, row_params(row), store_what(store, "write")) do
      {:ok, [[new?]]} -> {:ok, new?}
      {:ok, []} -> {:error, :store_key_exists}
      {:error, _reason} = error -> error
    end
  end

  # A full store: only a key that is there may be written here, and
  # `:store_full` says the key is new (a store that evicts then makes
  # room).
  defp put_when_full(row, true = _if_absent, store) do
    case query(
           "SELECT 1 FROM #{@table} WHERE #{@pk} AND #{@live}",
           row.uuid ++ [row.name, row.key],
           store_what(store, "write")
         ) do
      {:ok, [_row]} -> {:error, :store_key_exists}
      {:ok, []} -> {:error, :store_full}
      error -> error
    end
  end

  defp put_when_full(row, false, store) do
    sql =
      "UPDATE #{@table} SET readable_key = $5, value = $6, value_bytes = $7, " <>
        "written_at = #{written_at(8)}, expires_at = #{expires_at(8, 9)} WHERE #{@pk} AND #{@live}"

    case execute(sql, row_params(row), store_what(store, "write")) do
      {:ok, 1} -> {:ok, false}
      {:ok, 0} -> {:error, :store_full}
      error -> error
    end
  end

  @doc """
  Updates `key` atomically with `mode`, as `Store.update/5` does. `opts`
  are its resolved options (`create_if_missing`, `initial`, `ttl_ms`).
  """
  @spec update(binary(), String.t(), String.t(), String.t(), term(), map(), map(), settings()) ::
          {:ok, term(), %{created: boolean()}} | {:error, atom()}
  def update(tenant, name, key, readable, mode, opts, limits, settings) do
    with {:ok, uuid} <- uuid(tenant) do
      args = %{uuid: uuid, name: name, key: key, readable: readable, store: {tenant, name}}
      result = update_with_retry(args, mode, opts, limits, settings, 2)
      ReadCache.drop({tenant, name, key})
      result
    end
  end

  defp update_with_retry(args, mode, opts, limits, settings, tries) do
    case transaction(args.store, "update", fn -> do_update(args, mode, opts, limits, settings) end) do
      {:error, :retry} when tries > 0 ->
        update_with_retry(args, mode, opts, limits, settings, tries - 1)

      {:error, :retry} ->
        {:error, :store_unavailable}

      {:ok, {value, created, new_bytes}} ->
        count_created(args.store, created, new_bytes, value)

      {:error, _reason} = error ->
        error
    end
  end

  defp count_created(store, created, bytes, value) do
    if created == :inserted, do: ReadCache.count_change(store, 1, bytes)
    {:ok, value, %{created: created != false}}
  end

  # Runs in a transaction; a failure rolls it back with its reason.
  defp do_update(args, mode, opts, limits, settings) do
    state = locked_row!(args)

    with {:ok, value, created} <- Ops.apply(current(state), mode, opts),
         bytes = :erlang.external_size(value) + byte_size(args.key),
         :ok <- fits(bytes, limits),
         :ok <- room_for_new(state, args, bytes, limits, settings) do
      ttl = new_lifetime(opts.ttl_ms, created, limits)

      row = %{
        uuid: args.uuid,
        name: args.name,
        key: args.key,
        readable: args.readable,
        bin: :erlang.term_to_binary(value),
        bytes: bytes,
        age_ms: 0,
        ttl_ms: lifetime_param(ttl)
      }

      write_update!(state, row, ttl)
      {value, created_as(state, created), bytes}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # The key's row, locked for the rest of the transaction: `:missing`,
  # `:expired` or `{:live, value}`.
  defp locked_row!(%{uuid: uuid, name: name, key: key, store: store}) do
    case query!(
           "SELECT value, (expires_at IS NULL OR expires_at > now()) FROM #{@table} " <>
             "WHERE #{@pk} FOR UPDATE",
           uuid ++ [name, key]
         ) do
      [] -> :missing
      [[bin, true]] -> {:live, decode!(bin, store)}
      [[_bin, false]] -> :expired
    end
  end

  defp current({:live, value}), do: {:ok, value}
  defp current(_missing_or_expired), do: :none

  # A lifetime given sets a new expiry, and so does creating the key (the
  # store's default); otherwise the row keeps its expiry.
  defp new_lifetime(nil, true = _created, limits), do: {:set, ttl_ms(nil, limits)}
  defp new_lifetime(nil, _created, _limits), do: :keep
  defp new_lifetime(ms, _created, limits), do: {:set, ttl_ms(ms, limits)}

  defp lifetime_param({:set, ms}), do: ms
  defp lifetime_param(:keep), do: nil

  # How a created key was made: a new row (counted) or an expired one reused.
  defp created_as(:missing, true), do: :inserted
  defp created_as(_state, created), do: created

  defp room_for_new({:live, _value}, _args, _bytes, _limits, _settings), do: :ok

  defp room_for_new(_new, args, bytes, limits, settings) do
    cond do
      not full?(args.uuid, args.store, bytes, limits) -> :ok
      settings.when_full == :evict -> evict!(args, args.store)
      true -> {:error, :store_full}
    end
  end

  # A missing row is inserted, and another instance that inserted it first
  # makes this transaction start again; a row that is there is updated.
  defp write_update!(:missing, row, _ttl) do
    sql =
      "INSERT INTO #{@table} " <>
        "(tenant_id, environment_id, store, key, readable_key, value, value_bytes, written_at, expires_at) " <>
        "VALUES ($1, $2, $3, $4, $5, $6, $7, #{written_at(8)}, #{expires_at(8, 9)}) " <>
        "ON CONFLICT DO NOTHING RETURNING 1"

    if query!(sql, row_params(row)) == [], do: Repo.rollback(:retry)
  end

  # Keeping the expiry leaves the lifetime parameter out: Postgres cannot
  # type a parameter the statement does not use.
  defp write_update!(_there, row, :keep) do
    query!(
      "UPDATE #{@table} SET readable_key = $5, value = $6, value_bytes = $7, " <>
        "written_at = #{written_at(8)} WHERE #{@pk}",
      Enum.take(row_params(row), 8)
    )
  end

  defp write_update!(_there, row, {:set, _ms}) do
    query!(
      "UPDATE #{@table} SET readable_key = $5, value = $6, value_bytes = $7, " <>
        "written_at = #{written_at(8)}, expires_at = #{expires_at(8, 9)} WHERE #{@pk}",
      row_params(row)
    )
  end

  @doc "Removes `key`: `{:ok, true}` when it was there."
  @spec delete(binary(), String.t(), String.t()) :: {:ok, boolean()} | {:error, atom()}
  def delete(tenant, name, key) do
    with {:ok, uuid} <- uuid(tenant),
         {:ok, rows} <-
           query(
             "DELETE FROM #{@table} WHERE #{@pk} RETURNING value_bytes",
             uuid ++ [name, key],
             {tenant, name, "delete"}
           ) do
      ReadCache.drop({tenant, name, key})

      case rows do
        [[bytes]] ->
          ReadCache.count_change({tenant, name}, -1, -bytes)
          {:ok, true}

        [] ->
          {:ok, false}
      end
    end
  end

  @doc "Removes every entry of the store: `{:ok, count}`."
  @spec clear(binary(), String.t()) :: {:ok, non_neg_integer()} | {:error, atom()}
  def clear(tenant, name) do
    with {:ok, uuid} <- uuid(tenant),
         {:ok, count} <-
           execute(
             "DELETE FROM #{@table} WHERE tenant_id = $1 AND environment_id = $2 AND store = $3",
             uuid ++ [name],
             {tenant, name, "clear"}
           ) do
      ReadCache.drop_store(tenant, name)
      {:ok, count}
    end
  end

  @doc "Removes the entries whose readable key starts with `prefix`: `{:ok, count}`."
  @spec delete_prefix(binary(), String.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, atom()}
  def delete_prefix(tenant, name, prefix) do
    with {:ok, uuid} <- uuid(tenant),
         {:ok, count} <-
           execute(
             "DELETE FROM #{@table} WHERE tenant_id = $1 AND environment_id = $2 AND store = $3 AND starts_with(readable_key, $4)",
             uuid ++ [name, prefix],
             {tenant, name, "delete by prefix"}
           ) do
      ReadCache.drop_store(tenant, name)
      {:ok, count}
    end
  end

  @doc """
  Removes every row of an environment's store key (`Store.Scope`), the
  environment being deleted: `{:ok, count}`. The nodes' read copies go
  with `Store.drop_tenant/1`.
  """
  @spec drop_environment(binary()) :: {:ok, non_neg_integer()} | {:error, atom()}
  def drop_environment(tenant) do
    with {:ok, uuid} <- uuid(tenant) do
      execute(
        "DELETE FROM #{@table} WHERE tenant_id = $1 AND environment_id = $2",
        uuid,
        {tenant, "*", "remove the entries of a deleted environment"}
      )
    end
  end

  @doc """
  Deletes expired rows of every store, #{@sweep_batch} at a time and at most
  #{@sweep_batches} batches a pass (`Store.Sweeper`). Reads already skip them.
  """
  @spec sweep_expired() :: {:ok, non_neg_integer()} | {:error, atom()}
  def sweep_expired, do: sweep_expired(@sweep_batches, 0)

  defp sweep_expired(0, total), do: {:ok, total}

  defp sweep_expired(batches, total) do
    sql =
      "DELETE FROM #{@table} WHERE ctid IN (SELECT ctid FROM #{@table} " <>
        "WHERE expires_at IS NOT NULL AND expires_at <= now() LIMIT #{@sweep_batch})"

    case execute(sql, [], {"*", "*", "remove expired entries"}) do
      {:ok, @sweep_batch} -> sweep_expired(batches - 1, total + @sweep_batch)
      {:ok, count} -> {:ok, total + count}
      error -> error
    end
  end

  @doc """
  Deletes the rows of environments that no longer exist,
  #{@sweep_batch} at a time and at most #{@sweep_batches} batches a pass
  (`Store.Sweeper`). An environment's destroy deletes its rows
  (`drop_environment/1`); a request that was still running then can write
  one after it, and no foreign key reaches the column.
  """
  @spec sweep_deleted_environments() :: {:ok, non_neg_integer()} | {:error, atom()}
  def sweep_deleted_environments, do: sweep_deleted_environments(@sweep_batches, 0)

  defp sweep_deleted_environments(0, total), do: {:ok, total}

  defp sweep_deleted_environments(batches, total) do
    sql =
      "DELETE FROM #{@table} WHERE ctid IN (SELECT e.ctid FROM #{@table} e " <>
        "WHERE e.environment_id <> '#{@default_environment}' AND NOT EXISTS " <>
        "(SELECT 1 FROM environments v WHERE v.id = e.environment_id) LIMIT #{@sweep_batch})"

    case execute(sql, [], {"*", "*", "remove the entries of deleted environments"}) do
      {:ok, @sweep_batch} -> sweep_deleted_environments(batches - 1, total + @sweep_batch)
      {:ok, count} -> {:ok, total + count}
      error -> error
    end
  end

  # -- limits ---------------------------------------------------------------

  defp fits(bytes, limits) do
    if bytes > limits.max_value_bytes or bytes > limits.max_bytes,
      do: {:error, :store_value_too_large},
      else: :ok
  end

  # Whether one more entry of `bytes` would put the store over its limits,
  # by counts at most 10 s old. Counts that cannot be read do not stop the
  # write: the limits bound the table's size, not correctness.
  defp full?(uuid, store, bytes, limits) do
    counts =
      case ReadCache.counts(store) do
        {:ok, counts} -> {:ok, counts}
        :miss -> count(uuid, store)
      end

    case counts do
      {:ok, %{entries: entries, bytes: total}} ->
        entries + 1 > limits.max_entries or total + bytes > limits.max_bytes

      {:error, _reason} ->
        false
    end
  end

  defp count(uuid, {tenant, name} = store) do
    with {:ok, [[entries, bytes]]} <-
           query(
             "SELECT count(*), coalesce(sum(value_bytes), 0)::bigint FROM #{@table} " <>
               "WHERE tenant_id = $1 AND environment_id = $2 AND store = $3 AND #{@live}",
             uuid ++ [name],
             {tenant, name, "count the entries"}
           ) do
      counts = %{entries: entries, bytes: bytes}
      ReadCache.put_counts(store, counts)
      {:ok, counts}
    end
  end

  # Deletes up to #{@evict_batch} rows of the store other than the one being
  # written: those that expire soonest, then the oldest. Raises on a
  # database error (the caller's transaction turns it into an answer).
  defp evict!(%{uuid: uuid, name: name, key: key}, {tenant, _name} = store) do
    rows =
      query!(
        "DELETE FROM #{@table} WHERE tenant_id = $1 AND environment_id = $2 AND store = $3 AND key IN (" <>
          "SELECT key FROM #{@table} WHERE tenant_id = $1 AND environment_id = $2 AND store = $3 AND key <> $4 " <>
          "ORDER BY expires_at ASC NULLS LAST, written_at ASC LIMIT #{@evict_batch} " <>
          "FOR UPDATE SKIP LOCKED) RETURNING key, value_bytes",
        uuid ++ [name, key]
      )

    for [evicted, _bytes] <- rows, do: ReadCache.drop({tenant, name, evicted})

    if rows != [] do
      Table.bump({tenant, {:named, name}}, evictions: length(rows))
      ReadCache.count_change(store, -length(rows), -Enum.sum(Enum.map(rows, &List.last/1)))
    end

    :ok
  end

  # -- SQL ------------------------------------------------------------------

  defp row_params(row),
    do: row.uuid ++ [row.name, row.key, row.readable, row.bin, row.bytes, row.age_ms, row.ttl_ms]

  # `$age` ms ago (a pipeline test's seed is written as that old).
  defp written_at(age), do: "now() - $#{age}::bigint * interval '1 millisecond'"

  # `$ttl` ms after the write, NULL for never.
  defp expires_at(age, ttl),
    do:
      "CASE WHEN $#{ttl}::bigint IS NULL THEN NULL " <>
        "ELSE now() + ($#{ttl}::bigint - $#{age}::bigint) * interval '1 millisecond' END"

  defp ms(column), do: "(extract(epoch from #{column}) * 1000)::bigint"

  defp query(sql, params, what), do: unless_offline(what, fn -> do_query(sql, params, what) end)

  defp execute(sql, params, what),
    do: unless_offline(what, fn -> do_execute(sql, params, what) end)

  defp unless_offline(what, fun) do
    if DatabaseHealth.offline?(),
      do: unavailable(what, %RuntimeError{message: "the database is offline"}),
      else: ask(what, fun)
  end

  defp ask(what, fun) do
    case Waiting.ask_patiently(fun) do
      {:answer, answer} -> answer
      {:failed, reason} -> unavailable(what, %RuntimeError{message: reason})
    end
  end

  defp do_query(sql, params, what) do
    case Repo.query(sql, params, timeout: @timeout) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, error} -> unavailable(what, error)
    end
  rescue
    error -> unavailable(what, error)
  catch
    :exit, reason -> unavailable(what, reason)
  end

  defp do_execute(sql, params, what) do
    case Repo.query(sql, params, timeout: @timeout) do
      {:ok, %{num_rows: count}} -> {:ok, count}
      {:error, error} -> unavailable(what, error)
    end
  rescue
    error -> unavailable(what, error)
  catch
    :exit, reason -> unavailable(what, reason)
  end

  defp query!(sql, params), do: Repo.query!(sql, params, timeout: @timeout).rows

  defp transaction({tenant, name}, what, fun),
    do: unless_offline({tenant, name, what}, fn -> do_transaction({tenant, name}, what, fun) end)

  defp do_transaction({tenant, name}, what, fun) do
    Repo.transaction(fun, timeout: @timeout)
  rescue
    error -> unavailable({tenant, name, what}, error)
  catch
    :exit, reason -> unavailable({tenant, name, what}, reason)
  end

  defp store_what({tenant, name}, what), do: {tenant, name, what}

  defp unavailable({tenant, name, what}, error) do
    Logger.error(
      "Pipeline store: could not #{what} in persistent store #{name} of tenant #{tenant}: " <>
        Exception.format_banner(:error, error)
    )

    {:error, :store_unavailable}
  end

  # -- values and times -----------------------------------------------------

  defp decode(bin, {tenant, name}) do
    # Plain data only: no new atoms, and no funs a damaged or hostile row
    # could carry.
    {:ok, Plug.Crypto.non_executable_binary_to_term(bin, [:safe])}
  rescue
    ArgumentError ->
      Logger.error(
        "Pipeline store: a value of persistent store #{name} of tenant #{tenant} " <>
          "could not be read back (unknown atoms or a damaged row)"
      )

      {:error, :store_unavailable}
  end

  defp decode!(bin, store) do
    case decode(bin, store) do
      {:ok, value} -> value
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # The row key's first two columns for a store key (`Store.Scope`): the
  # tenant and the environment, the nil UUID for the default one.
  defp uuid(tenant) do
    {tenant_id, environment_id} = Scope.split(tenant)

    with {:ok, tenant_uuid} <- Ecto.UUID.dump(tenant_id),
         {:ok, environment_uuid} <- Ecto.UUID.dump(environment_id || @default_environment) do
      {:ok, [tenant_uuid, environment_uuid]}
    else
      :error -> {:error, :store_invalid_value}
    end
  end

  defp ttl_ms(0, _limits), do: nil
  defp ttl_ms(nil, %{ttl_ms: :infinity}), do: nil
  defp ttl_ms(nil, %{ttl_ms: ms}), do: ms
  defp ttl_ms(ms, _limits), do: ms

  defp age_s(written_ms), do: div(max(now_ms() - written_ms, 0), 1000)

  defp now_ms, do: System.os_time(:millisecond)
end

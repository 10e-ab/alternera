defmodule AlterneraProxy.Pipelines.Store do
  @moduledoc """
  The pipeline store (spec 062): named key-value stores per tenant, kept
  in memory on this proxy instance. They are not shared with other
  instances and are empty after a restart (D1). Store steps
  (`Plugins.Store`), Lua `store.*` (`Plugins.Script.Lua`), cache
  containers, the stores view and the MCP store tools all go through this
  module; nothing else touches its tables (`Store.Table`).

  A store is addressed by a `store_ref`:

    * `{:named, name}`: a tenant-wide store, `name` matching
      `^[A-Za-z0-9_.-]{1,64}$`;
    * `{:private, pipeline_id, pipeline_version, container_id}`: a cache
      container's own entries (spec 062 S2).

  **Keys** are text. A key over #{1024} bytes is stored under
  `"sha256:" <> hex` of it; its first 4 KiB stay readable in
  `list_keys/3`.

  **Values** are plain data: strings, numbers, booleans, nil, lists, maps
  with string keys and `Jason.OrderedObject`s of the same. Anything else
  is `:store_invalid_value`. An entry of kind `:response` (a cached
  response, S3) may hold a `Pipelines.Body` file under `"body"`; the
  store removes the file when the entry goes.

  **Reads** (`get/4`, `lookup/3`) run in the caller's process, straight
  from ETS: an expired entry is absent from the moment it expires.
  **Writes** go to the tenant's `Store.Writer`, which makes every update
  atomic per key and keeps the limits (`Store.Limits`), evicting the
  entries read least recently first.

  A pipeline test run passes a **scoped tenant** (`Store.Scope`): the same
  store under a key of its own, with its tenant's limits (spec 067).

  Errors are atoms: `:store_key_not_found`, `:store_key_exists`,
  `:store_value_too_large`, `:store_invalid_value`,
  `:store_type_mismatch` and `:store_unavailable` (a writer that did not
  answer; logged).
  """

  require Logger

  alias AlterneraProxy.Pipelines.Store.Limits
  alias AlterneraProxy.Pipelines.Store.Ops
  alias AlterneraProxy.Pipelines.Store.ResponseFill
  alias AlterneraProxy.Pipelines.Store.Scope
  alias AlterneraProxy.Pipelines.Store.Table
  alias AlterneraProxy.Pipelines.Store.Writer
  alias AlterneraProxy.Settings

  @writers AlterneraProxy.Pipelines.Store.Writers
  @max_key_bytes 1024
  @readable_key_bytes 4096
  @name ~r/\A[A-Za-z0-9_.-]{1,64}\z/
  @call_timeout 5_000
  # A row's last read time is refreshed at most once a second.
  @read_refresh System.convert_time_unit(1, :second, :native)

  @type tenant :: binary()
  @type store_ref ::
          {:named, String.t()} | {:private, String.t(), String.t(), String.t()}
  @type error ::
          :store_key_not_found
          | :store_key_exists
          | :store_value_too_large
          | :store_invalid_value
          | :store_type_mismatch
          | :store_unavailable
  @type update_mode :: {:replace, term()} | {:increment, number()} | {:merge, map()}

  @doc "The error atoms, in the order `Pipelines.Runner.Error` documents them."
  @spec errors() :: [error()]
  def errors,
    do: [
      :store_key_not_found,
      :store_key_exists,
      :store_value_too_large,
      :store_invalid_value,
      :store_type_mismatch,
      :store_unavailable
    ]

  @doc "Whether `name` is a valid store name."
  @spec valid_name?(term()) :: boolean()
  def valid_name?(name), do: is_binary(name) and Regex.match?(@name, name)

  @doc "The supervisor spec of the writers (a `PartitionSupervisor`)."
  def writers_child_spec,
    do: {PartitionSupervisor, child_spec: Writer, name: @writers}

  # -- reads ----------------------------------------------------------------

  @doc """
  The value of `key`: `{:ok, value, %{age_s: seconds}}` or `:miss`.
  Counts a hit or a miss on the store's stats. A cached response whose
  body is kept in a file shows the body as nil and its size as
  `"body_bytes"` (`ResponseFill.plain/1`): the file is not read.
  """
  @spec get(tenant(), store_ref(), String.t(), keyword()) ::
          {:ok, term(), %{age_s: non_neg_integer()}} | :miss | {:error, :store_invalid_value}
  def get(tenant, store_ref, key, _opts \\ []) do
    case lookup(tenant, store_ref, key) do
      {:ok, entry} -> {:ok, ResponseFill.plain(entry.value), %{age_s: entry.age_s}}
      other -> other
    end
  end

  @doc """
  The entry of `key`, `{:ok, %{value, kind, age_s, bytes}}` or `:miss`:
  `get/4` with the entry's metadata, for the cache containers.
  """
  @spec lookup(tenant(), store_ref(), String.t()) ::
          {:ok, map()} | :miss | {:error, :store_invalid_value}
  def lookup(tenant, store_ref, key) do
    with {:ok, ets_key} <- ets_key(tenant, store_ref, key) do
      now_ms = System.monotonic_time(:millisecond)

      case :ets.lookup(Table.entries(), ets_key) do
        [{^ets_key, entry, last_read, _seq, expires_at, indexed_at}] when expires_at >= now_ms ->
          touch(ets_key, last_read, indexed_at)
          Table.bump({tenant, store_ref}, hits: 1)

          {:ok,
           %{
             value: entry.value,
             kind: entry.kind,
             bytes: entry.bytes,
             age_s: div(max(now_ms - entry.written_at, 0), 1000)
           }}

        _absent_or_expired ->
          Table.bump({tenant, store_ref}, misses: 1)
          :miss
      end
    end
  end

  # Marks the row as read. Only when it was not read since it was indexed,
  # or more than a second ago: a hot key does not turn every read into a
  # write.
  defp touch(ets_key, last_read, indexed_at) do
    now = System.monotonic_time()

    if last_read <= indexed_at or now - last_read > @read_refresh,
      do: :ets.update_element(Table.entries(), ets_key, {3, now})
  end

  @doc "Counts a cache bypass on the store's stats (spec 062 S2)."
  @spec count_bypass(tenant(), store_ref()) :: :ok
  def count_bypass(tenant, store_ref), do: Table.bump({tenant, store_ref}, bypasses: 1)

  # -- writes ---------------------------------------------------------------

  @doc """
  Writes `value` under `key`. Options:

    * `:ttl` (seconds; 0 never expires) or `:ttl_ms`; neither: the
      store's default lifetime;
    * `:if_absent`: refuse a key that is there (`:store_key_exists`);
    * `:kind`: `:value` (default), `:cache` or `:response`;
    * `:limits`: a `Store.Limits`; default `Limits.resolve/2`;
    * `:age_ms`: the entry is written as that old, its lifetime counted
      from then (default 0): a pipeline test's seed (spec 067).
  """
  @spec put(tenant(), store_ref(), String.t(), term(), keyword()) :: :ok | {:error, error()}
  def put(tenant, store_ref, key, value, opts \\ []) do
    kind = Keyword.get(opts, :kind, :value)

    # A cache container's entry is the runner's own record of what its
    # steps did (`Store.Delta`), not a value a step or script gave.
    with {:ok, ets_key, readable} <- key_parts(tenant, store_ref, key),
         :ok <- if(kind == :cache, do: :ok, else: plain(value)),
         {:ok, ttl_ms} <- ttl_ms(opts),
         {:ok, age_ms} <- age_ms(opts) do
      entry = entry(ets_key, readable, kind, value)

      write_opts = %{
        if_absent: Keyword.get(opts, :if_absent, false),
        ttl_ms: ttl_ms,
        age_ms: age_ms
      }

      call(tenant, {:put, ets_key, entry, write_opts, limits(tenant, store_ref, opts)})
    end
  end

  @doc """
  Updates `key` atomically with `mode`:

    * `{:replace, value}`: only a key that is there, else `:store_key_not_found`;
    * `{:increment, by}`: a number;
    * `{:merge, map}`: into a stored map.

  Increment and merge take `create_if_missing: true` with an `:initial`
  value (0 and `%{}` by default); without it a missing key is
  `:store_key_not_found`. A value of the wrong type is
  `:store_type_mismatch`. `:ttl`/`:ttl_ms` set a new lifetime; without
  one an existing key keeps its expiry. Returns the new value.
  """
  @spec update(tenant(), store_ref(), String.t(), update_mode(), keyword()) ::
          {:ok, term(), %{created: boolean()}} | {:error, error()}
  def update(tenant, store_ref, key, mode, opts \\ []) do
    with {:ok, ets_key, readable} <- key_parts(tenant, store_ref, key),
         :ok <- valid_mode(mode),
         :ok <- plain(Keyword.get(opts, :initial)),
         {:ok, ttl_ms} <- ttl_ms(opts) do
      write_opts = %{
        create_if_missing: Keyword.get(opts, :create_if_missing, false),
        initial: Keyword.get(opts, :initial),
        ttl_ms: ttl_ms
      }

      build = fn value -> entry(ets_key, readable, :value, value) end
      call(tenant, {:update, ets_key, mode, write_opts, limits(tenant, store_ref, opts), build})
    end
  end

  @doc """
  What `update/5` would return, computed from the value stored now
  without writing: a dry run's answer (FR-047). Not atomic, and it need
  not be: nothing is written.
  """
  @spec preview_update(tenant(), store_ref(), String.t(), update_mode(), keyword()) ::
          {:ok, term(), %{created: boolean()}} | {:error, error()}
  def preview_update(tenant, store_ref, key, mode, opts \\ []) do
    with :ok <- valid_mode(mode),
         {:ok, _ets_key, _readable} <- key_parts(tenant, store_ref, key) do
      current =
        case get(tenant, store_ref, key) do
          {:ok, value, _meta} -> {:ok, value}
          :miss -> :none
        end

      ops = %{
        create_if_missing: Keyword.get(opts, :create_if_missing, false),
        initial: Keyword.get(opts, :initial)
      }

      case Ops.apply(current, mode, ops) do
        {:ok, value, created} -> {:ok, value, %{created: created}}
        {:error, _reason} = error -> error
      end
    end
  end

  @doc "Removes `key`: `{:ok, true}` when it was there, `{:ok, false}` when not."
  @spec delete(tenant(), store_ref(), String.t()) :: {:ok, boolean()} | {:error, error()}
  def delete(tenant, store_ref, key) do
    with {:ok, ets_key, _readable} <- key_parts(tenant, store_ref, key) do
      call(tenant, {:delete, ets_key})
    end
  end

  @doc "Removes every entry of one store: `{:ok, count}`."
  @spec clear(tenant(), store_ref()) :: {:ok, non_neg_integer()} | {:error, error()}
  def clear(tenant, store_ref) do
    with :ok <- valid_ref(store_ref), do: call(tenant, {:clear, tenant, store_ref})
  end

  @doc """
  Removes one store with its counters, so it is not listed any more: a
  cache container's entries of a pipeline version that is not the current
  one (`Store.Sweeper`).
  """
  @spec drop_store(tenant(), store_ref()) :: :ok | {:error, error()}
  def drop_store(tenant, store_ref) do
    with :ok <- valid_ref(store_ref), do: call(tenant, {:drop_store, tenant, store_ref})
  end

  @doc """
  The store settings of `tenant` (`Settings.store_settings/1`); a pipeline
  test run's scoped tenant reads its tenant's (`Store.Scope`).
  """
  @spec settings(tenant() | nil) :: map()
  def settings(tenant), do: Settings.store_settings(Scope.config_tenant(tenant))

  @doc "Removes every entry and counter of `tenant` (tenant deletion, a test run's scope)."
  @spec drop_tenant(tenant()) :: :ok | {:error, error()}
  def drop_tenant(tenant), do: call(tenant, {:drop_tenant, tenant})

  @doc false
  # The Sweeper's removal of expired rows, through their tenant's writer.
  def expire(tenant, ets_keys, now_ms), do: call(tenant, {:expire, ets_keys, now_ms})

  # -- listing --------------------------------------------------------------

  @doc "The counters of one store."
  @spec stats(tenant(), store_ref()) :: map()
  def stats(tenant, store_ref), do: Table.read_stats({tenant, store_ref})

  @doc "The counters of the whole tenant (no hit or miss counts)."
  @spec tenant_stats(tenant()) :: map()
  def tenant_stats(tenant), do: Table.read_stats({tenant, :tenant})

  @doc "The tenant's stores that hold entries or have counters, with their counters."
  @spec list_stores(tenant()) :: [%{ref: store_ref(), stats: map()}]
  def list_stores(tenant) do
    Table.stats()
    |> :ets.select([
      {{{tenant, :"$1"}, :_, :_, :_, :_, :_, :_, :_}, [{:"=/=", :"$1", :tenant}], [:"$1"]}
    ])
    |> Enum.sort()
    |> Enum.map(&%{ref: &1, stats: stats(tenant, &1)})
  end

  @doc """
  Removes every key that starts with `prefix`: `{:ok, count}`. A key
  longer than 1 KiB, stored by its hash, is compared by its readable
  first 4 KiB, as `entries/3` does. A response cache's invalidate uses
  it to remove each Accept-Encoding variant of one key.
  """
  @spec delete_prefix(tenant(), store_ref(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, error()}
  def delete_prefix(tenant, store_ref, prefix)
      when is_binary(tenant) and is_binary(prefix) and prefix != "" do
    with :ok <- valid_ref(store_ref),
         do: call(tenant, {:delete_prefix, tenant, store_ref, prefix})
  end

  def delete_prefix(_tenant, _store_ref, _prefix), do: {:error, :store_invalid_value}

  @doc """
  The keys of one store, oldest first. Options: `:limit` (default 100,
  at most 1000) and `:after`, the `next` cursor of a previous page.
  Each key: `key` (readable), `stored_key`, `kind`, `bytes`,
  `disk_bytes`, `age_s` and `ttl_s` (nil: never expires).
  """
  @spec list_keys(tenant(), store_ref(), keyword()) :: %{keys: [map()], next: term() | nil}
  def list_keys(tenant, store_ref, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 100) |> max(1) |> min(1000)

    from =
      case Keyword.get(opts, :after) do
        seq when is_integer(seq) -> seq
        _none_or_bad -> 0
      end

    now_ms = System.monotonic_time(:millisecond)

    spec = [{{{tenant, store_ref, :"$1"}, :"$2"}, [{:>, :"$1", from}], [{{:"$1", :"$2"}}]}]

    {rows, more?} =
      case :ets.select(Table.by_store(), spec, limit) do
        {rows, :"$end_of_table"} -> {rows, false}
        {rows, _continuation} -> {rows, true}
        :"$end_of_table" -> {[], false}
      end

    keys =
      for {_seq, k} <- rows,
          [{_key, entry, _read, _s, expires_at, _indexed}] <- [
            :ets.lookup(Table.entries(), {tenant, store_ref, k})
          ] do
        %{
          key: entry.readable_key,
          stored_key: k,
          kind: entry.kind,
          bytes: entry.bytes,
          disk_bytes: entry.disk_bytes,
          age_s: div(max(now_ms - entry.written_at, 0), 1000),
          ttl_s:
            if(expires_at == :infinity, do: nil, else: max(div(expires_at - now_ms, 1000), 0))
        }
      end

    next = if more? and rows != [], do: rows |> List.last() |> elem(0), else: nil
    %{keys: keys, next: next}
  end

  @doc """
  The lifetime `key` was written with, in ms (nil: it never expires;
  `:miss` when absent): what a pipeline test run records of a write, which
  does not change while the entry ages (spec 067).
  """
  @spec lifetime_ms(tenant(), store_ref(), String.t()) ::
          {:ok, non_neg_integer() | nil} | :miss | {:error, :store_invalid_value}
  def lifetime_ms(tenant, store_ref, key) do
    with {:ok, ets_key} <- ets_key(tenant, store_ref, key) do
      case :ets.lookup(Table.entries(), ets_key) do
        [{^ets_key, _entry, _read, _seq, :infinity, _indexed}] ->
          {:ok, nil}

        [{^ets_key, entry, _read, _seq, expires_at, _indexed}] ->
          {:ok, expires_at - entry.written_at}

        [] ->
          :miss
      end
    end
  end

  @max_entries_listed 1000

  @doc """
  The live entries of one store, in the order eviction considers them
  (oldest written first; an entry read while its store was full moves to
  the back when it is given a second chance), for a Store step's
  `list` and Lua's `store.list`: `[%{key, value, age_s}]`. Options:
  `:prefix` (only keys that start with it; the readable key is compared,
  so a hashed long key matches on its first 4 KiB) and `:limit` (default
  100, at most #{@max_entries_listed}). Expired entries are left out.
  `{:ok, entries, %{truncated: boolean}}`: `truncated` says more entries
  matched than the limit took.
  """
  @spec entries(tenant(), store_ref(), keyword()) ::
          {:ok, [%{key: String.t(), value: term(), age_s: non_neg_integer()}],
           %{truncated: boolean()}}
          | {:error, :store_invalid_value}
  def entries(tenant, store_ref, opts \\ []) do
    prefix = Keyword.get(opts, :prefix) || ""
    limit = opts |> Keyword.get(:limit, 100) |> max(1) |> min(@max_entries_listed)

    with :ok <- valid_ref(store_ref),
         true <- is_binary(tenant) and is_binary(prefix) do
      now_ms = System.monotonic_time(:millisecond)
      spec = [{{{tenant, store_ref, :_}, :"$1"}, [], [:"$1"]}]

      {found, truncated} =
        Table.by_store()
        |> :ets.select(spec)
        |> Enum.reduce_while({[], 0}, fn k, {acc, count} ->
          case :ets.lookup(Table.entries(), {tenant, store_ref, k}) do
            [{_key, entry, _read, _seq, expires_at, _indexed}] when expires_at >= now_ms ->
              cond do
                not String.starts_with?(entry.readable_key, prefix) -> {:cont, {acc, count}}
                count == limit -> {:halt, {acc, :more}}
                true -> {:cont, {[listed(entry, now_ms) | acc], count + 1}}
              end

            _expired_or_gone ->
              {:cont, {acc, count}}
          end
        end)
        |> then(fn
          {acc, :more} -> {acc, true}
          {acc, _count} -> {acc, false}
        end)

      Table.bump({tenant, store_ref}, hits: 1)
      {:ok, Enum.reverse(found), %{truncated: truncated}}
    else
      _invalid -> {:error, :store_invalid_value}
    end
  end

  defp listed(entry, now_ms),
    do: %{
      key: entry.readable_key,
      value: entry.value,
      age_s: div(max(now_ms - entry.written_at, 0), 1000)
    }

  # -- internals ------------------------------------------------------------

  defp call(tenant, message) do
    GenServer.call({:via, PartitionSupervisor, {@writers, tenant}}, message, @call_timeout)
  catch
    :exit, reason ->
      Logger.error(
        "Pipeline store: the writer of tenant #{tenant} did not answer: #{inspect(reason)}"
      )

      {:error, :store_unavailable}
  end

  defp limits(tenant, store_ref, opts) do
    case Keyword.get(opts, :limits) do
      %Limits{} = limits -> limits
      nil -> Limits.resolve(tenant, store_ref, Keyword.get(opts, :overrides, %{}))
    end
  end

  defp entry({_tenant, _ref, stored_key}, readable, kind, value) do
    bytes = :erlang.external_size(value) + byte_size(stored_key)

    disk_bytes =
      case Writer.entry_file(%{value: value}) do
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

  defp ets_key(tenant, store_ref, key) do
    case key_parts(tenant, store_ref, key) do
      {:ok, ets_key, _readable} -> {:ok, ets_key}
      error -> error
    end
  end

  defp key_parts(tenant, store_ref, key)
       when is_binary(tenant) and is_binary(key) and key != "" do
    with :ok <- valid_ref(store_ref) do
      stored = if byte_size(key) > @max_key_bytes, do: "sha256:" <> hash(key), else: key
      {:ok, {tenant, store_ref, stored}, readable(key)}
    end
  end

  defp key_parts(_tenant, _store_ref, _key), do: {:error, :store_invalid_value}

  defp hash(key), do: :sha256 |> :crypto.hash(key) |> Base.encode16(case: :lower)

  defp readable(key) when byte_size(key) <= @readable_key_bytes, do: key

  defp readable(key) do
    prefix = binary_part(key, 0, @readable_key_bytes)
    if String.valid?(prefix), do: prefix, else: String.slice(prefix, 0, @readable_key_bytes - 4)
  end

  defp valid_ref({:named, name}),
    do: if(valid_name?(name), do: :ok, else: {:error, :store_invalid_value})

  defp valid_ref({:private, pipeline_id, version, container_id})
       when is_binary(pipeline_id) and is_binary(version) and is_binary(container_id),
       do: :ok

  defp valid_ref(_ref), do: {:error, :store_invalid_value}

  defp valid_mode({:replace, value}), do: plain(value)
  defp valid_mode({:increment, by}) when is_number(by), do: :ok
  defp valid_mode({:increment, _by}), do: {:error, :store_type_mismatch}
  defp valid_mode({:merge, %{} = map}) when not is_struct(map), do: plain(map)
  defp valid_mode({:merge, _other}), do: {:error, :store_type_mismatch}
  defp valid_mode(_mode), do: {:error, :store_invalid_value}

  defp age_ms(opts) do
    case Keyword.get(opts, :age_ms, 0) do
      ms when is_integer(ms) and ms >= 0 -> {:ok, ms}
      _other -> {:error, :store_invalid_value}
    end
  end

  defp ttl_ms(opts) do
    case {Keyword.get(opts, :ttl_ms), Keyword.get(opts, :ttl)} do
      {nil, nil} -> {:ok, nil}
      {ms, _ttl} when is_integer(ms) and ms >= 0 -> {:ok, ms}
      {nil, seconds} when is_integer(seconds) and seconds >= 0 -> {:ok, seconds * 1000}
      _other -> {:error, :store_invalid_value}
    end
  end

  @doc false
  # Plain data only (see the moduledoc); a cached response's body handle
  # is allowed in a map's `"body"`.
  def plain(value) do
    if plain?(value), do: :ok, else: {:error, :store_invalid_value}
  end

  defp plain?(value)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value),
       do: true

  defp plain?(list) when is_list(list), do: Enum.all?(list, &plain?/1)

  defp plain?(%Jason.OrderedObject{values: values}),
    do: Enum.all?(values, fn {k, v} -> is_binary(k) and plain?(v) end)

  defp plain?(%{} = map) when not is_struct(map),
    do: Enum.all?(map, fn {k, v} -> is_binary(k) and (plain?(v) or body_handle?(k, v)) end)

  defp plain?(_other), do: false

  defp body_handle?("body", {:file, path, size}) when is_binary(path) and is_integer(size),
    do: true

  defp body_handle?("body", {:inline, bin}) when is_binary(bin), do: true
  defp body_handle?(_key, _value), do: false
end

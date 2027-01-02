defmodule Alternera.Pipelines.Store do
  @moduledoc """
  The pipeline store (spec 062): named key-value stores per tenant, kept
  in memory and empty after a restart (D1). A store is local (each proxy
  instance keeps its own entries) unless its `StoreConfig` row makes it
  synchronized or persistent (see the sections below). Store steps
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
  response, S3) may hold a `Plugin.Body` file under `"body"`; the
  store removes the file when the entry goes.

  **Reads** (`get/4`, `lookup/3`) run in the caller's process, straight
  from ETS: an expired entry is absent from the moment it expires.
  **Writes** go to the tenant's `Store.Writer`, which makes every update
  atomic per key and keeps the limits (`Store.Limits`), evicting the
  entries read least recently first.

  A pipeline test run passes a **scoped tenant** (`Store.Scope`): the same
  store under a key of its own, with its tenant's limits (spec 067).

  ## Synchronized stores

  A named store whose mode is `{:synchronized, on_unavailable}`
  (`Store.Limits.mode/2`) has one owner node per key (`Store.Ring`). An
  operation on one key runs on its owner: here when this node owns it,
  else through one `:erpc.call/5` to the same function on the owner (the
  `*_here` functions below), with the 5 s timeout of a local call. The
  owner's writer serialises the key as it does a local one. What crosses
  the wire is data: the entry, the write options and the resolved
  `Store.Limits`. Limits are resolved in the caller, where the database
  and a test's sandbox are, and apply per owner, so a store holds up to
  its limits on each node.

  An owner that cannot be reached is logged and marked
  (`Store.Ring.mark_unreachable/1`); for 2 s after, calls for its keys do
  not try it. With `on_unavailable: :fail` they answer
  `:store_unavailable`; with `:local` they run here instead, so the key
  is counted per node until the owner is back, and the sweeper keeps
  those rows while the owner stays marked. A timeout marks the owner but
  always answers `:store_unavailable`, since the call may have run
  there; a call that fails on an owner that answered is not the owner's
  failure and is neither retried here nor marked.

  Some things stay on this node whatever the mode: a cache container's
  or a response cache's entries (keys under `$cache/`, kinds `:cache` and
  `:response`, which may hold a body file on this node's disk), a
  pipeline test run's scoped tenant, and the counters a read bumps on
  the node that answers it. Operations on many keys (`clear/2`,
  `drop_store/2`, `drop_tenant/1`, `entries/3`, `list_keys/3`,
  `stats/2`) ask every member node and merge the answers; a node that
  does not answer is logged and left out.

  ## Persistent stores

  A named store whose mode is `{:persistent, settings}` keeps its entries
  in the database (`Store.Persistent`): every operation on a key, and
  `clear/2`, `entries/3`, `list_keys/3`, `delete_prefix/3` and the entry
  counts of `stats/2`, go there instead of to ETS. Its `$cache/` keys
  (a response cache's entries) and a cache container's private entries
  stay in memory on this node, as above. Hits and misses are counted on
  the node that answers.

  Errors are atoms: `:store_key_not_found`, `:store_key_exists`,
  `:store_value_too_large`, `:store_full` (a persistent store that refuses
  new keys when full), `:store_invalid_value`,
  `:store_type_mismatch` and `:store_unavailable` (a writer that did not
  answer; logged).
  """

  require Logger

  alias Alternera.Pipelines.Store.CacheKey
  alias Alternera.Pipelines.Store.Limits
  alias Alternera.Pipelines.Store.Ops
  alias Alternera.Pipelines.Store.Persistent
  alias Alternera.Pipelines.Store.Readable
  alias Alternera.Pipelines.Store.ReadCache
  alias Alternera.Pipelines.Store.Ring
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Pipelines.Store.Table
  alias Alternera.Pipelines.Store.Writer
  alias Alternera.Settings
  alias Alternera.StepWait

  @writers Alternera.Pipelines.Store.Writers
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
          | :store_full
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
      :store_full,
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
  Counts a hit or a miss on the store's stats. An entry a cache keeps
  under `$cache/` is given as plain data (`Store.Readable.plain/2`): a
  cache container's replayed edits with lists for tuples, a cached
  response whose body is kept in a file with the body as nil and its size
  as `"body_bytes"` (the file is not read).
  """
  @spec get(tenant(), store_ref(), String.t(), keyword()) ::
          {:ok, term(), %{age_s: non_neg_integer()}} | :miss | {:error, :store_invalid_value}
  def get(tenant, store_ref, key, _opts \\ []) do
    case lookup(tenant, store_ref, key) do
      {:ok, entry} -> {:ok, Readable.plain(entry.kind, entry.value), %{age_s: entry.age_s}}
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
    with {:ok, {_t, _r, stored} = ets_key} <- ets_key(tenant, store_ref, key) do
      case persistent(tenant, store_ref, key) do
        {:persistent, name, settings} ->
          tenant |> Persistent.lookup(name, stored, settings) |> counted(tenant, store_ref)

        :memory ->
          on_owner(tenant, store_ref, key, :lookup_here, [tenant, store_ref, ets_key])
      end
    end
  end

  defp counted({:ok, _entry} = hit, tenant, store_ref) do
    Table.bump({tenant, store_ref}, hits: 1)
    hit
  end

  defp counted(:miss, tenant, store_ref) do
    Table.bump({tenant, store_ref}, misses: 1)
    :miss
  end

  defp counted(error, _tenant, _store_ref), do: error

  @doc """
  The entry of `key` as `lookup/3` gives it, for a viewer rather than the
  traffic (the flow's In the cache now, `PipelinesLive.FlowCacheEntry`):
  no hit or miss is counted and the entry is not marked read, so looking
  at it changes neither the store's counters nor what eviction picks.
  """
  @spec peek(tenant(), store_ref(), String.t()) ::
          {:ok, map()} | :miss | {:error, :store_invalid_value | :store_unavailable}
  def peek(tenant, store_ref, key) do
    with {:ok, {_t, _r, stored} = ets_key} <- ets_key(tenant, store_ref, key) do
      case persistent(tenant, store_ref, key) do
        {:persistent, name, settings} -> Persistent.lookup(tenant, name, stored, settings)
        :memory -> on_owner(tenant, store_ref, key, :peek_here, [ets_key])
      end
    end
  end

  @doc false
  # `peek/3` on the node that owns the key.
  def peek_here(ets_key) do
    now_ms = System.monotonic_time(:millisecond)

    case :ets.lookup(Table.entries(), ets_key) do
      [{^ets_key, entry, _last_read, _seq, expires_at, _indexed_at}] when expires_at >= now_ms ->
        {:ok,
         %{
           value: entry.value,
           kind: entry.kind,
           bytes: entry.bytes,
           age_s: div(max(now_ms - entry.written_at, 0), 1000)
         }}

      _absent_or_expired ->
        :miss
    end
  end

  @doc false
  # `lookup/3` on the node that owns the key.
  def lookup_here(tenant, store_ref, ets_key) do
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
         :ok <- if(kind == :value, do: kept_here(tenant, store_ref, key, [value]), else: :ok),
         {:ok, ttl_ms} <- ttl_ms(opts),
         {:ok, age_ms} <- age_ms(opts) do
      entry = Writer.entry(ets_key, readable, kind, value)

      write_opts = %{
        if_absent: Keyword.get(opts, :if_absent, false),
        ttl_ms: ttl_ms,
        age_ms: age_ms
      }

      limits = limits(tenant, store_ref, opts)
      message = {:put, ets_key, entry, write_opts, limits}

      # A cache's entry may hold a body file on this node's disk
      # (`kept_here/4` refuses a value holding one outside a local store).
      case {kind, persistent(tenant, store_ref, key)} do
        {:value, {:persistent, name, settings}} ->
          stored = elem(ets_key, 2)

          StepWait.run(fn ->
            Persistent.put(
              tenant,
              name,
              stored,
              readable,
              value,
              write_opts,
              limits,
              settings
            )
          end)

        {:value, :memory} ->
          on_owner(tenant, store_ref, key, :call, [tenant, message])

        {_cache, _where} ->
          call(tenant, message)
      end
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
         :ok <- kept_here(tenant, store_ref, key, [mode_value(mode), Keyword.get(opts, :initial)]),
         {:ok, ttl_ms} <- ttl_ms(opts) do
      write_opts = %{
        create_if_missing: Keyword.get(opts, :create_if_missing, false),
        initial: Keyword.get(opts, :initial),
        ttl_ms: ttl_ms
      }

      limits = limits(tenant, store_ref, opts)

      case persistent(tenant, store_ref, key) do
        {:persistent, name, settings} ->
          {_t, _r, stored} = ets_key

          StepWait.run(fn ->
            Persistent.update(tenant, name, stored, readable, mode, write_opts, limits, settings)
          end)

        :memory ->
          message = {:update, ets_key, mode, write_opts, limits, {readable, :value}}
          on_owner(tenant, store_ref, key, :call, [tenant, message])
      end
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
    ops = %{
      create_if_missing: Keyword.get(opts, :create_if_missing, false),
      initial: Keyword.get(opts, :initial)
    }

    with :ok <- valid_mode(mode),
         {:ok, _ets_key, _readable} <- key_parts(tenant, store_ref, key),
         {:ok, current} <- current(tenant, store_ref, key),
         {:ok, value, created} <- Ops.apply(current, mode, ops),
         do: {:ok, value, %{created: created}}
  end

  defp current(tenant, store_ref, key) do
    case get(tenant, store_ref, key) do
      {:ok, value, _meta} -> {:ok, {:ok, value}}
      :miss -> {:ok, :none}
      {:error, _reason} = error -> error
    end
  end

  @doc "Removes `key`: `{:ok, true}` when it was there, `{:ok, false}` when not."
  @spec delete(tenant(), store_ref(), String.t()) :: {:ok, boolean()} | {:error, error()}
  def delete(tenant, store_ref, key) do
    with {:ok, {_t, _r, stored} = ets_key, _readable} <- key_parts(tenant, store_ref, key) do
      case persistent(tenant, store_ref, key) do
        {:persistent, name, settings} ->
          limits = limits(tenant, store_ref, [])
          StepWait.run(fn -> Persistent.delete(tenant, name, stored, limits, settings) end)

        :memory ->
          on_owner(tenant, store_ref, key, :call, [tenant, {:delete, ets_key}])
      end
    end
  end

  @doc "Removes every entry of one store: `{:ok, count}`."
  @spec clear(tenant(), store_ref()) :: {:ok, non_neg_integer()} | {:error, error()}
  def clear(tenant, store_ref) do
    with :ok <- valid_ref(store_ref),
         {:ok, in_memory} <-
           tenant
           |> everywhere(store_ref, :call, [tenant, {:clear, tenant, store_ref}])
           |> sum_counts() do
      case persistent_store(tenant, store_ref) do
        {:persistent, name, _settings} ->
          with {:ok, rows} <- Persistent.clear(tenant, name), do: {:ok, in_memory + rows}

        :memory ->
          {:ok, in_memory}
      end
    end
  end

  @doc """
  Removes every entry of one store on every member node and in the
  database, whatever its mode: a store whose kind changed starts empty in
  the new one (`StoreConfig`), so no node's old rows, and no persistent
  rows, become values of the new kind.
  """
  @spec clear_on_every_node(tenant(), store_ref()) ::
          {:ok, non_neg_integer()} | {:error, error()}
  def clear_on_every_node(tenant, store_ref) do
    with :ok <- valid_ref(store_ref),
         {:ok, in_memory} <-
           Ring.members()
           |> on_nodes(:call, [tenant, {:clear, tenant, store_ref}])
           |> sum_counts(),
         {:ok, rows} <- clear_rows(tenant, store_ref) do
      {:ok, in_memory + rows}
    end
  end

  defp clear_rows(tenant, {:named, name}) do
    if Scope.scoped?(tenant), do: {:ok, 0}, else: Persistent.clear(tenant, name)
  end

  defp clear_rows(_tenant, _private), do: {:ok, 0}

  @doc """
  Removes one store with its counters, so it is not listed any more: a
  cache container's entries of a pipeline version that is not the current
  one (`Store.Sweeper`).
  """
  @spec drop_store(tenant(), store_ref()) :: :ok | {:error, error()}
  def drop_store(tenant, store_ref) do
    with :ok <- valid_ref(store_ref) do
      tenant
      |> everywhere(store_ref, :call, [tenant, {:drop_store, tenant, store_ref}])
      |> all_ok()
    end
  end

  @doc """
  The store settings of `tenant` (`Settings.store_settings/1`); a pipeline
  test run's scoped tenant reads its tenant's (`Store.Scope`).
  """
  @spec settings(tenant() | nil) :: map()
  def settings(tenant), do: Settings.store_settings(Scope.config_tenant(tenant))

  @doc "Removes every entry and counter of `tenant` (tenant deletion, a test run's scope)."
  @spec drop_tenant(tenant()) :: :ok | {:error, error()}
  def drop_tenant(tenant) do
    # A synchronized store's keys may live on any member; a test run's
    # scope never leaves this node.
    nodes = if Scope.scoped?(tenant), do: [node()], else: Ring.members()

    # A persistent store's rows go with the tenant's row (a foreign key);
    # the nodes' read copies are dropped here. A tenant's own key takes its
    # environments' keys with it (`Store.Scope`): its environments are
    # deleted with it, by the database, and no environment's destroy runs.
    # Each part runs whatever the others answer, so a node that cannot be
    # reached leaves only its own copies behind; the first error is returned.
    dropped = nodes |> on_nodes(:call, [tenant, {:drop_tenant, tenant}]) |> all_ok()
    environments = drop_environment_keys(tenant)
    ReadCache.drop_tenant(tenant)
    first_error([dropped, environments])
  end

  defp first_error(results), do: Enum.find(results, :ok, &(&1 != :ok))

  defp drop_environment_keys(tenant) do
    if Scope.split(tenant) == {tenant, nil} and not Scope.scoped?(tenant),
      do: Ring.members() |> on_nodes(:drop_environments_here, [tenant]) |> all_ok(),
      else: :ok
  end

  @doc false
  # This node's entries, counters and read copies of every environment of
  # `tenant_id` (`drop_tenant/1`), each from its own writer. It runs on
  # every node, so each drops its own read copies and tells no other.
  def drop_environments_here(tenant_id) do
    stats = :ets.select(Table.stats(), [{{{:"$1", :_}, :_, :_, :_, :_, :_, :_, :_}, [], [:"$1"]}])
    indexed = :ets.select(Table.by_tenant(), [{{{:"$1", :_}, :_, :_}, [], [:"$1"]}])

    (stats ++ indexed ++ ReadCache.tenants_here())
    |> Enum.uniq()
    |> Enum.filter(fn key ->
      key != tenant_id and not Scope.scoped?(key) and Scope.config_tenant(key) == tenant_id
    end)
    |> Enum.map(fn key ->
      dropped = call(key, {:drop_tenant, key})
      ReadCache.drop_tenant_here(key)
      dropped
    end)
    |> all_ok()
  end

  @doc """
  Removes every store of environment `environment_id` in `tenant_id`
  (`Store.Scope.environment/2`): its entries and counters on every node
  and its persistent rows. Called when the environment is deleted.
  """
  @spec drop_environment(tenant(), binary()) :: :ok | {:error, error()}
  def drop_environment(tenant_id, environment_id) do
    key = Scope.environment(tenant_id, environment_id)

    # The rows go whatever the nodes answer: nothing else would delete them.
    dropped = drop_tenant(key)

    rows =
      case Persistent.drop_environment(key) do
        {:ok, _count} -> :ok
        error -> error
      end

    first_error([dropped, rows])
  end

  @doc """
  Drops the rows of the synchronized store `store_ref` that this node
  holds but does not own: keys the ring moved to another node when a
  member joined, and rows a `:local` fallback wrote, once their owner has
  answered again (`Store.Ring.keep_fallback?/1`). Cache entries stay.
  `{:ok, count}`; a local store drops nothing.
  """
  @spec drop_unowned(tenant(), store_ref()) :: {:ok, non_neg_integer()} | {:error, error()}
  def drop_unowned(tenant, {:named, name} = store_ref) do
    case Limits.mode(tenant, store_ref) do
      {:synchronized, _on_unavailable} ->
        keys =
          for k <-
                :ets.select(Table.by_store(), [{{{tenant, store_ref, :_}, :"$1"}, [], [:"$1"]}]),
              [{_key, %{kind: :value} = entry, _r, seq, _e, _i}] <-
                [:ets.lookup(Table.entries(), {tenant, store_ref, k})],
              not CacheKey.reserved?(entry.readable_key),
              owner = Ring.owner({tenant, name, k}),
              owner != node() and not Ring.keep_fallback?(owner),
              do: {{tenant, store_ref, k}, seq}

        if keys == [], do: {:ok, 0}, else: call(tenant, {:drop_keys, keys})

      _local_or_persistent ->
        {:ok, 0}
    end
  end

  def drop_unowned(_tenant, _store_ref), do: {:ok, 0}

  @doc false
  # The Sweeper's removal of expired rows, through their tenant's writer.
  def expire(tenant, ets_keys, now_ms), do: call(tenant, {:expire, ets_keys, now_ms})

  # -- listing --------------------------------------------------------------

  @doc """
  The counters of one store: of every member node for a synchronized or
  persistent one, a persistent one's entries and bytes counted in the
  database.
  """
  @spec stats(tenant(), store_ref()) :: map()
  def stats(tenant, store_ref) do
    counters =
      tenant
      |> everywhere(store_ref, :stats_here, [tenant, store_ref])
      # Zeros to start from: no member may answer (this node is a member
      # while its ring runs, but not while it restarts).
      |> Enum.reduce(Table.zero_stats(), &add_counts/2)

    with {:persistent, name, settings} <- persistent_store(tenant, store_ref),
         {:ok, rows} <- Persistent.stats(tenant, name, settings) do
      add_counts(rows, counters)
    else
      _memory_or_unavailable -> counters
    end
  end

  defp add_counts(more, acc), do: Map.merge(acc, more, fn _k, a, b -> a + b end)

  @doc false
  def stats_here(tenant, store_ref), do: Table.read_stats({tenant, store_ref})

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
    |> Enum.map(&%{ref: &1, stats: stats_here(tenant, &1)})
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
    with :ok <- valid_ref(store_ref) do
      case persistent(tenant, store_ref, prefix) do
        {:persistent, name, settings} ->
          limits = limits(tenant, store_ref, [])
          StepWait.run(fn -> Persistent.delete_prefix(tenant, name, prefix, limits, settings) end)

        :memory ->
          call(tenant, {:delete_prefix, tenant, store_ref, prefix})
      end
    end
  end

  def delete_prefix(_tenant, _store_ref, _prefix), do: {:error, :store_invalid_value}

  @doc """
  The keys of one store, oldest first. Options: `:limit` (default 100,
  at most 1000) and `:after`, the `next` cursor of a previous page: a
  number for a local store, text for a synchronized or persistent one
  (persistent keys come in key order, not by age).
  Each key: `key` (readable), `stored_key`, `kind`, `bytes`,
  `disk_bytes`, `age_s` and `ttl_s` (nil: never expires).
  """
  @spec list_keys(tenant(), store_ref(), keyword()) :: %{keys: [map()], next: term() | nil}
  def list_keys(tenant, store_ref, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 100) |> max(1) |> min(1000)

    case Limits.mode(tenant, store_ref) do
      :local ->
        from = if is_integer(opts[:after]), do: opts[:after], else: 0
        page = list_keys_here(tenant, store_ref, from, limit)
        %{keys: Enum.map(page.keys, &Map.delete(&1, :seq)), next: page.next}

      {:synchronized, _on_unavailable} ->
        list_keys_everywhere(tenant, store_ref, opts[:after], limit)

      {:persistent, settings} ->
        {:named, name} = store_ref
        Persistent.list_keys(tenant, name, opts[:after], limit, settings)
    end
  end

  # A page of each member, oldest first by age, `limit` of them in all.
  # The cursor names, for each node, the last sequence number taken from
  # it (sequence numbers are per node), as text: `node=seq,node=seq`.
  defp list_keys_everywhere(tenant, store_ref, cursor, limit) do
    cursor = parse_cursor(cursor)

    pages =
      Ring.members()
      |> Enum.map(&{&1, [tenant, store_ref, Map.get(cursor, &1, 0), limit]})
      |> on_each_node(:list_keys_here)

    merge_pages(pages, cursor, limit)
  end

  @doc false
  # Merges the nodes' pages of `list_keys_here/4` into one page of at most
  # `limit` rows. Each node's page is in its `seq` order, and the cursor
  # keeps the last `seq` taken from each node, so the rows taken from a
  # node must be a prefix of its page: a row left behind before one taken
  # would never be listed. A read re-indexes its row under a new `seq`, so
  # age order is not `seq` order; the merge takes, row by row, the oldest
  # of the nodes' next rows, and only then sorts the page by age.
  def merge_pages(pages, cursor, limit) do
    queues = for {node, page} <- pages, do: {node, page.keys}
    {taken, queues} = take_oldest(queues, limit, [])
    taken = Enum.reverse(taken)
    left? = Enum.any?(queues, fn {_node, keys} -> keys != [] end)
    more? = left? or Enum.any?(pages, fn {_node, page} -> page.next != nil end)

    next =
      if more? and taken != [],
        do: taken |> Enum.reduce(cursor, &Map.put(&2, &1.node, &1.seq)) |> format_cursor(),
        else: nil

    keys =
      taken
      |> Enum.sort_by(& &1.age_s, :desc)
      |> Enum.map(&Map.drop(&1, [:seq, :node]))

    %{keys: keys, next: next}
  end

  # Builds `taken` last-taken first; `merge_pages/3` reverses it, so a
  # node's last row there is its highest `seq` taken.
  defp take_oldest(queues, 0, taken), do: {taken, queues}

  defp take_oldest(queues, left, taken) do
    case Enum.filter(queues, fn {_node, keys} -> keys != [] end) do
      [] ->
        {taken, queues}

      heads ->
        {node, [row | _rest]} = Enum.max_by(heads, fn {_node, [row | _rest]} -> row.age_s end)

        queues =
          Enum.map(queues, fn
            {^node, [_row | rest]} -> {node, rest}
            other -> other
          end)

        take_oldest(queues, left - 1, [Map.put(row, :node, node) | taken])
    end
  end

  defp format_cursor(cursor), do: Enum.map_join(cursor, ",", fn {n, seq} -> "#{n}=#{seq}" end)

  # A node that is not known here (an atom that does not exist) cannot be
  # a member, so its part of the cursor is dropped.
  defp parse_cursor(text) when is_binary(text) do
    for part <- String.split(text, ",", trim: true),
        [name, seq] <- [String.split(part, "=", parts: 2)],
        {seq, ""} <- [Integer.parse(seq)],
        n when n != nil <- [existing_node(name)],
        into: %{},
        do: {n, seq}
  end

  defp parse_cursor(_none), do: %{}

  defp existing_node(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end

  @doc false
  # One node's page of `list_keys/3`, each key with its `seq`.
  def list_keys_here(tenant, store_ref, from, limit) do
    now_ms = System.monotonic_time(:millisecond)

    spec = [{{{tenant, store_ref, :"$1"}, :"$2"}, [{:>, :"$1", from}], [{{:"$1", :"$2"}}]}]

    {rows, more?} =
      case :ets.select(Table.by_store(), spec, limit) do
        {rows, :"$end_of_table"} -> {rows, false}
        {rows, _continuation} -> {rows, true}
        :"$end_of_table" -> {[], false}
      end

    keys =
      for {seq, k} <- rows,
          [{_key, entry, _read, _s, expires_at, _indexed}] <- [
            :ets.lookup(Table.entries(), {tenant, store_ref, k})
          ] do
        %{
          seq: seq,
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
    with {:ok, {_t, _r, stored} = ets_key} <- ets_key(tenant, store_ref, key) do
      case persistent(tenant, store_ref, key) do
        {:persistent, name, settings} ->
          StepWait.run(fn -> Persistent.lifetime_ms(tenant, name, stored, settings) end)

        :memory ->
          on_owner(tenant, store_ref, key, :lifetime_here, [ets_key])
      end
    end
  end

  @doc false
  def lifetime_here(ets_key) do
    case :ets.lookup(Table.entries(), ets_key) do
      [{^ets_key, _entry, _read, _seq, :infinity, _indexed}] ->
        {:ok, nil}

      [{^ets_key, entry, _read, _seq, expires_at, _indexed}] ->
        {:ok, expires_at - entry.written_at}

      [] ->
        :miss
    end
  end

  @max_entries_listed 1000

  @doc """
  The live entries of one store, in the order eviction considers them
  (oldest written first; an entry read while its store was full moves to
  the back when it is given a second chance), for a Store step's
  `list` and Lua's `store.list`: `[%{key, value, age_s}]`, the values as
  `get/4` gives them. Options:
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
      case {CacheKey.reserved?(prefix), persistent_store(tenant, store_ref)} do
        {true, _mode} ->
          tenant |> entries_here(store_ref, prefix, limit) |> readable_entries()

        {false, {:persistent, name, settings}} ->
          Table.bump({tenant, store_ref}, hits: 1)
          StepWait.run(fn -> Persistent.entries(tenant, name, prefix, limit, settings) end)

        {false, :memory} ->
          tenant
          |> everywhere(store_ref, :entries_here, [tenant, store_ref, prefix, limit])
          |> merge_entries(limit)
          |> readable_entries()
      end
    else
      _invalid -> {:error, :store_invalid_value}
    end
  end

  # Oldest written first across the nodes, cut at `limit`.
  defp merge_entries([one], _limit), do: one

  defp merge_entries(answers, limit) do
    {found, truncated} =
      Enum.reduce(answers, {[], false}, fn {:ok, found, meta}, {acc, truncated} ->
        {found ++ acc, truncated or meta.truncated}
      end)

    {taken, rest} = found |> Enum.sort_by(& &1.age_s, :desc) |> Enum.split(limit)
    {:ok, taken, %{truncated: truncated or rest != []}}
  end

  # The values as `get/4` gives them, made here rather than on each node
  # so that an answer from a node that sends the stored value (and no
  # kind) is made plain too: with no kind the value is walked whole.
  defp readable_entries({:ok, found, meta}) do
    {:ok,
     Enum.map(found, fn entry ->
       {kind, entry} = Map.pop(entry, :kind, :unknown)
       %{entry | value: Readable.plain(kind, entry.value)}
     end), meta}
  end

  @doc false
  # One node's `entries/3`, with each entry's kind and its value as stored.
  def entries_here(tenant, store_ref, prefix, limit) do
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
  end

  defp listed(entry, now_ms),
    do: %{
      key: entry.readable_key,
      value: entry.value,
      kind: entry.kind,
      age_s: div(max(now_ms - entry.written_at, 0), 1000)
    }

  # -- where an operation runs ---------------------------------------------

  # Runs `fun(args)` of this module on the node that owns `key` of
  # `store_ref` (see the moduledoc).
  defp on_owner(tenant, store_ref, key, fun, args) do
    case place(tenant, store_ref, key) do
      :here ->
        apply(__MODULE__, fun, args)

      {:owner, owner, on_unavailable} ->
        remote(owner, fun, args, on_unavailable)

      {:unreachable, :local} ->
        apply(__MODULE__, fun, args)

      {:unreachable, :fail} ->
        {:error, :store_unavailable}
    end
  end

  defp place(tenant, store_ref, key) do
    with {:synchronized, on_unavailable} <- Limits.mode(tenant, store_ref),
         false <- CacheKey.reserved?(key),
         {:named, name} = store_ref,
         {_t, _r, stored} = stored_key(tenant, store_ref, key),
         owner when owner != node() <- Ring.owner({tenant, name, stored}) do
      if Ring.reachable?(owner),
        do: {:owner, owner, on_unavailable},
        else: {:unreachable, on_unavailable}
    else
      _local_or_here -> :here
    end
  end

  # Whether `key` of `store_ref` lives in the database: a persistent
  # store's, except its `$cache/` keys.
  # A value whose body is a file (`{:file, path, size}`) names a file on
  # this node's disk. Only a local store keeps it here: a synchronized
  # key's owner may be another node, which has no such file and would
  # release it on eviction, and a persistent store's row is read on every
  # node. Those refuse it.
  defp kept_here(tenant, store_ref, key, values) do
    if Enum.any?(values, &Writer.entry_file(%{value: &1})) and not CacheKey.reserved?(key) and
         Limits.mode(tenant, store_ref) != :local,
       do: {:error, :store_invalid_value},
       else: :ok
  end

  defp mode_value({:replace, value}), do: value
  defp mode_value({:merge, map}), do: map
  defp mode_value(_increment), do: nil

  defp persistent(tenant, store_ref, key) do
    if CacheKey.reserved?(key), do: :memory, else: persistent_store(tenant, store_ref)
  end

  defp persistent_store(tenant, {:named, name} = store_ref) when is_binary(tenant) do
    case Limits.mode(tenant, store_ref) do
      {:persistent, settings} -> {:persistent, name, settings}
      _in_memory -> :memory
    end
  end

  defp persistent_store(_tenant, _store_ref), do: :memory

  defp stored_key(tenant, store_ref, key) do
    {:ok, ets_key, _readable} = key_parts(tenant, store_ref, key)
    ets_key
  end

  # Only a failure to reach the owner marks it unreachable, and only one
  # that says the call never ran there (no connection, no `:erpc` on the
  # node) may run the call here instead. A timeout marks the owner but
  # fails the call: it may have been applied there, and an increment
  # applied twice would count twice. An exception, a throw or an exit
  # raised on a healthy owner is that call's failure, not the owner's.
  defp remote(owner, fun, args, on_unavailable) do
    StepWait.erpc(owner, __MODULE__, fun, args, @call_timeout)
  rescue
    # The step's own time was up: its owner may be well.
    error in StepWait.TimeoutError -> reraise error, __STACKTRACE__
  catch
    :error, {:erpc, reason} when reason in [:noconnection, :notsup] ->
      Ring.mark_unreachable(owner)

      Logger.error(
        "Pipeline store: the owner #{owner} of a synchronized key could not be reached " <>
          "(#{reason}; #{if on_unavailable == :local, do: "keeping the key on this node", else: "failing the call"})"
      )

      if on_unavailable == :local,
        do: apply(__MODULE__, fun, args),
        else: {:error, :store_unavailable}

    :error, {:erpc, :timeout} ->
      Ring.mark_unreachable(owner)

      Logger.error(
        "Pipeline store: the owner #{owner} of a synchronized key did not answer #{fun} " <>
          "within #{@call_timeout} ms; failing the call, which may have been applied there"
      )

      {:error, :store_unavailable}

    class, reason ->
      Logger.error(
        "Pipeline store: #{fun} failed on #{owner}, the owner of a synchronized key: " <>
          Exception.format_banner(class, reason)
      )

      {:error, :store_unavailable}
  end

  # Runs `fun(args)` here, and on every other member node for a
  # synchronized store: the answers of the nodes that answered.
  defp everywhere(tenant, store_ref, fun, args) do
    nodes =
      case Limits.mode(tenant, store_ref) do
        :local -> [node()]
        # A persistent store's counters and `$cache/` rows are per node.
        _synchronized_or_persistent -> Ring.members()
      end

    on_nodes(nodes, fun, args)
  end

  defp on_nodes(nodes, fun, args) do
    nodes |> Enum.map(&{&1, args}) |> on_each_node(fun) |> Enum.map(&elem(&1, 1))
  end

  # `[{node, args}]` → `[{node, answer}]`, this node in-process and the
  # others in parallel; a node that fails is logged and left out.
  defp on_each_node(calls, fun) do
    {here, others} = Enum.split_with(calls, fn {n, _args} -> n == node() end)
    local = for {n, args} <- here, do: {n, apply(__MODULE__, fun, args)}

    remote = if others == [], do: [], else: StepWait.run(fn -> on_others(others, fun) end)
    local ++ remote
  end

  defp on_others(others, fun) do
    others
    |> Enum.map(fn {n, args} -> {n, :erpc.send_request(n, __MODULE__, fun, args)} end)
    |> Enum.flat_map(fn {n, request} ->
      try do
        [{n, :erpc.receive_response(request, @call_timeout)}]
      catch
        class, reason ->
          if transport_failure?(class, reason), do: Ring.mark_unreachable(n)

          Logger.error(
            "Pipeline store: node #{n} did not answer #{fun}, left out: " <>
              Exception.format_banner(class, reason)
          )

          []
      end
    end)
  end

  defp transport_failure?(:error, {:erpc, reason}),
    do: reason in [:noconnection, :notsup, :timeout]

  defp transport_failure?(_class, _reason), do: false

  defp sum_counts(answers) do
    Enum.reduce_while(answers, {:ok, 0}, fn
      {:ok, n}, {:ok, total} -> {:cont, {:ok, total + n}}
      {:error, _reason} = error, _acc -> {:halt, error}
    end)
  end

  defp all_ok(answers), do: Enum.find(answers, :ok, &(&1 != :ok))

  # -- internals ------------------------------------------------------------

  @doc false
  # A call to this node's writer of `tenant`; the owner side of a
  # synchronized write.
  def call(tenant, message) do
    StepWait.call({:via, PartitionSupervisor, {@writers, tenant}}, message, @call_timeout)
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

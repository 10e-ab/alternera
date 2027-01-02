defmodule Alternera.Pipelines.Store.Copies do
  @moduledoc """
  This node's copies of persistent stores (`Store.Persistent`), each a whole
  store in memory with all its environments. A copy answers two things:

    * the reads of a store whose `reads` is `:memory`, while the database is
      there;
    * in an outage, the reads of a store whose `during_outage` is `:read_only`
      or `:read_write`, and the writes of the latter. That needs the
      installation's Database offline mode, without which no node knows that
      the database is away.

  A store that has neither has no copy. The database decides every write while
  it is there.

  ## Keeping a copy right

  A write that the database took is put in the writer's own copy before the
  write is answered, and sent to the other nodes with its value and its number
  (`Copies.Entry`). What is missed is found in three ways:

    1. each node numbers what it sends, and a node that sees a number left out
       compares its copies with the database;
    2. every 30 seconds each copy is compared with the database
       (`Copies.Sync`), and what differs is read;
    3. so it is when a node is connected again, and when the database is back.

  A copy that may have missed something (1 and 3) is not trusted: reads go to
  the database until it has been compared. So it is when the comparison fails.

  ## Its size

  At most #{100_000} entries and #{50} MB for a store, and for all the copies of a tenant no more
  than the tenant's stores may have in memory (`Store.Limits`), where they
  count: the tenant's other entries make room (`Store.Writer`). A store over it
  is read from the database and refuses in an outage, which a notification
  says, until it fits.

  ## In an outage

  A write is made in the copy by this process, one at a time, and sent to the
  nodes that can be reached and are without the database too. It is kept, and
  when the database is back it is stored (`Copies.WriteBack`): of two writes of
  one key the later wins, and increments are added up. Two nodes can both find
  a key absent, which is why this is no place for a lock.

  ## The file

  While the offline mode is on, the copies that an outage needs and the kept
  writes are in a file of this node's, encrypted as what it starts from is
  (`Proxy.NodeSnapshot`, `Proxy.SealedTerm`): written when the database goes
  away, when the node stops, and otherwise at most once a minute when something
  changed, every ten seconds while writes are kept. A node that is killed in an
  outage loses what came after.

  The test suite has this process do nothing by itself (`follow: false`): it
  has no connection of a test's. A test calls `Copies.Sync` and
  `Copies.WriteBack`.
  """

  # Time to write the file when the node stops.
  use GenServer, shutdown: 60_000

  require Logger

  alias Alternera.DatabaseOfflineMode
  alias Alternera.InstanceIdentity
  alias Alternera.Licensing
  alias Alternera.Pipelines.Store.Copies.Entry
  alias Alternera.Pipelines.Store.Copies.Rows
  alias Alternera.Pipelines.Store.Copies.Sync
  alias Alternera.Pipelines.Store.Copies.Table
  alias Alternera.Pipelines.Store.Copies.WriteBack
  alias Alternera.Pipelines.Store.Limits
  alias Alternera.Pipelines.Store.Ops
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.SealedTerm
  alias Alternera.Settings
  alias Alternera.StepWait
  alias Alternera.StorageLimits

  @topic "pipeline_store_copies"
  @max_entries 100_000
  @max_bytes 50 * 1024 * 1024
  @look_ms 1_000
  @compare_ms 30_000
  @reconnected_ms 2_000
  @call_ms 5_000
  @evict 10
  @format 1
  @what "the copies of persistent stores"
  @write_file_ms 60_000
  @write_kept_ms 10_000
  # Longer than the health check takes to call the database away.
  @early_ms 30_000
  @unreadable Entry.unreadable()
  @early_most 10_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # -- what a store needs ------------------------------------------------------

  @doc "Whether a store with these settings has a copy on each node."
  @spec needed?(map()) :: boolean()
  def needed?(settings) do
    Map.get(settings, :reads) == :memory or
      (Map.get(settings, :during_outage, :refuse) != :refuse and DatabaseOfflineMode.enabled?())
  end

  @doc "The most that one store of `tenant_id` may take in memory."
  @spec limits(String.t()) :: %{entries: pos_integer(), bytes: pos_integer()}
  def limits(tenant_id) do
    settings = Settings.store_settings(tenant_id)
    config = Application.get_env(:alternera, __MODULE__, [])

    %{
      entries: min(Keyword.get(config, :max_entries, @max_entries), settings.tenant_max_entries),
      bytes: min(Keyword.get(config, :max_bytes, @max_bytes), settings.tenant_max_bytes),
      tenant_entries: settings.tenant_max_entries,
      tenant_bytes: settings.tenant_max_bytes
    }
  end

  @doc "Whether the store fits in memory as it is in the database now, or why not."
  @spec fits?(String.t(), String.t()) :: :ok | {:error, String.t()}
  def fits?(tenant_id, name) do
    case Rows.summary({tenant_id, name}) do
      {:ok, summary} ->
        too_large({tenant_id, name}, summary.entries, summary.bytes, limits(tenant_id))

      {:error, error} ->
        Logger.error(
          "Pipeline store: could not read the size of #{name} (tenant #{tenant_id}): " <>
            inspect(error)
        )

        :ok
    end
  end

  @doc false
  # Against the store's own limit, and the tenant's less its other copies.
  def too_large({tenant_id, _name} = store, entries, bytes, limits) do
    {own_entries, own_bytes} = Table.usage(store)
    {all_entries, all_bytes} = Table.usage({:tenant, tenant_id})

    cond do
      entries > limits.entries or bytes > limits.bytes ->
        {:error,
         "it has #{number(entries)} entries of #{StorageLimits.said(bytes)} in all, and an " <>
           "instance holds at most #{number(limits.entries)} entries and " <>
           "#{StorageLimits.said(limits.bytes)} of one store"}

      all_entries - own_entries + entries > limits.tenant_entries or
          all_bytes - own_bytes + bytes > limits.tenant_bytes ->
        {:error,
         "with the tenant's other stores it would take more than the " <>
           "#{number(limits.tenant_entries)} entries and #{StorageLimits.said(limits.tenant_bytes)} " <>
           "that the tenant's stores may have in memory"}

      true ->
        :ok
    end
  end

  defp number(n),
    do: n |> Integer.to_string() |> String.replace(~r/(?<=\d)(?=(\d{3})+$)/, ",")

  # -- reads -------------------------------------------------------------------

  @doc """
  The live entry of `key` in this node's copy, `:miss` when the store has none,
  or `:none` without a copy. `:trusted` takes only a copy that has missed
  nothing that is known of; an outage takes what there is (`:any`).
  """
  @spec read(String.t(), String.t(), String.t(), :trusted | :any) ::
          {:ok, Entry.t()} | :miss | :none
  def read(store_key, name, key, how) do
    with {:ok, table} <- table(store_key, name, how) do
      case Table.entry(table, {store_key, key}) do
        # The database says what is wrong with it.
        %{value: value} when value == @unreadable -> :none
        %{} = entry -> if Entry.live(entry, now_ms()), do: {:ok, entry}, else: :miss
        _gone_or_none -> :miss
      end
    end
  rescue
    # The copy was dropped meanwhile.
    ArgumentError -> :none
  end

  @doc "The live entries of `store_key`, `{stored_key, entry}`, or `:none`."
  @spec entries(String.t(), String.t(), :trusted | :any) ::
          {:ok, [{String.t(), Entry.t()}]} | :none
  def entries(store_key, name, how) do
    with {:ok, table} <- table(store_key, name, how) do
      now_ms = now_ms()

      {:ok,
       for(
         {{_store_key, key}, entry} <- Table.entries(table, store_key),
         entry.value != @unreadable and Entry.live(entry, now_ms) != nil,
         do: {key, entry}
       )}
    end
  rescue
    ArgumentError -> :none
  end

  defp table(store_key, name, how) do
    case Table.copy({Scope.config_tenant(store_key), name}) do
      %{state: :ready, table: table, trusted?: trusted?} when trusted? or how == :any ->
        {:ok, table}

      _not_usable ->
        :none
    end
  end

  @doc "The live entries of `store_key` and their bytes, or `:none`."
  @spec stats(String.t(), String.t()) ::
          {:ok, %{entries: non_neg_integer(), bytes: non_neg_integer()}} | :none
  def stats(store_key, name) do
    with {:ok, table} <- table(store_key, name, :any) do
      live = Table.outlines(table, now_ms(), store_key)
      {:ok, %{entries: length(live), bytes: Enum.sum_by(live, &elem(&1, 4))}}
    end
  rescue
    ArgumentError -> :none
  end

  @doc "Whether writes to the store made in an outage wait to be stored."
  @spec kept?(String.t(), String.t()) :: boolean()
  def kept?(store_key, name), do: Table.kept?() and Table.kept_count(store(store_key, name)) > 0

  @doc "How many writes made in an outage wait to be stored, in all stores."
  @spec kept_count() :: non_neg_integer()
  defdelegate kept_count, to: Table

  @doc "What the copies take of the memory of `store_key`'s stores."
  @spec usage(String.t()) :: {non_neg_integer(), non_neg_integer()}
  def usage(store_key), do: Table.usage(store_key)

  @doc "The state of a store's copy on this node, with its entries and bytes; nil for a store this node does not know as persistent."
  @spec status(String.t(), String.t()) :: map() | nil
  def status(tenant_id, name) do
    with %{} = copy <- Table.copy({tenant_id, name}), do: described({tenant_id, name}, copy)
  end

  @doc "Every persistent store this node knows, with its settings and the state of its copy."
  @spec all() :: [{Rows.store(), map()}]
  def all, do: for({store, copy} <- Table.all(), do: {store, described(store, copy)})

  defp described(store, copy) do
    {entries, bytes} = Table.usage(store)
    copy |> Map.drop([:table, :generation]) |> Map.merge(%{entries: entries, bytes: bytes})
  end

  # -- writes ------------------------------------------------------------------

  @doc "The database took a write: `key` is `entry` now."
  @spec wrote(map(), String.t(), String.t(), String.t(), Entry.t()) :: :ok
  def wrote(settings, store_key, name, key, entry) do
    if needed?(settings), do: tell({:wrote, store(store_key, name), {store_key, key}, entry})
    :ok
  end

  @doc "The database removed keys, each `{key, number}` with the number that the entry had."
  @spec removed(map(), String.t(), String.t(), [{String.t(), non_neg_integer()}]) :: :ok
  def removed(_settings, _store_key, _name, []), do: :ok

  def removed(settings, store_key, name, keys) do
    if needed?(settings) do
      keys = for {key, number} <- keys, do: {{store_key, key}, Entry.version(number)}
      tell({:removed, store(store_key, name), keys})
    end

    :ok
  end

  @doc "Many entries of a store were changed at once: its copies are compared before they are used."
  @spec changed(String.t(), String.t()) :: :ok
  def changed(store_key, name) do
    tell({:changed, store(store_key, name)})
    :ok
  end

  @doc """
  Entries were deleted in the database: the ones of `store_key` whose readable
  key starts with `prefix`. Writes kept for them on any node are not to be stored
  any more. The keys that this node is storing at the moment are answered.
  """
  @spec forget(String.t(), String.t(), String.t()) :: [String.t()]
  def forget(store_key, name, prefix) do
    case tell({:forget, store(store_key, name), store_key, prefix}) do
      :error -> []
      busy -> busy
    end
  end

  @doc """
  Makes a write in this node's copy, the database being away, and keeps it for
  the database. `limits` are the store's (`Store.Limits`). `:none` without a
  copy.
  """
  @spec write(String.t(), String.t(), String.t(), Entry.operation(), map(), map()) ::
          term() | {:error, atom()} | :none
  def write(store_key, name, key, operation, limits, settings) do
    message =
      {:write, store(store_key, name), {store_key, key}, operation, limits, settings.when_full}

    case tell(message) do
      :error -> {:error, :store_unavailable}
      answer -> answer
    end
  end

  defp store(store_key, name), do: {Scope.config_tenant(store_key), name}

  # A copy that could not be told is found to differ within 30 seconds.
  defp tell(message) do
    StepWait.call(__MODULE__, message, @call_ms)
  catch
    :exit, reason ->
      Logger.error(
        "Pipeline store: this node's copies were not told of a write: #{inspect(reason, limit: 5)}"
      )

      :error
  end

  # -- for Sync and WriteBack --------------------------------------------------

  @doc false
  def begin(store, settings), do: GenServer.call(__MODULE__, {:begin, store, settings})

  @doc false
  def take(store, generation, found, gone),
    do: GenServer.call(__MODULE__, {:take, store, generation, found, gone}, 30_000)

  @doc false
  def finished(store, generation, result),
    do: GenServer.call(__MODULE__, {:finished, store, generation, result})

  @doc false
  def reconcile(stores), do: GenServer.call(__MODULE__, {:stores, stores}, 30_000)

  @doc false
  def claim(key), do: GenServer.call(__MODULE__, {:claim, key})

  @doc false
  def settled(key, result), do: GenServer.call(__MODULE__, {:settled, key, result})

  @doc "For tests: as if this node had just lost the database, or had it back."
  @spec away(boolean()) :: :ok
  def away(away?), do: GenServer.call(__MODULE__, {:away, away?})

  @doc "For tests: writes the file to `path`."
  @spec save(Path.t()) :: :ok
  def save(path), do: GenServer.call(__MODULE__, {:save, path}, 60_000)

  @doc "For tests: takes up the file at `path`, as a node that starts does."
  @spec restore(Path.t()) :: :ok
  def restore(path), do: GenServer.call(__MODULE__, {:restore, path}, 60_000)

  # -- server ------------------------------------------------------------------

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    Table.init()
    follow? = Keyword.get(Application.get_env(:alternera, __MODULE__, []), :follow, true)

    state = %{
      follow?: Keyword.get(opts, :follow, follow?),
      path: opts[:path] || SealedTerm.path(InstanceIdentity.id(), "stores"),
      # What is to be done with the database, one at a time, in a task.
      queue: [],
      job: nil,
      waits_until: now(),
      compare_at: now(),
      away?: away_now?(),
      # Numbers what this node sends, and what it has had of each other node.
      run: System.unique_integer([:positive]) + System.os_time(),
      sent: 0,
      heard: %{},
      claims: %{},
      # Counts what changed since the file was written.
      changes: 0,
      written: 0,
      write_at: now(),
      file: nil,
      # Whether the file may list kept writes: it must not outlive them.
      kept_in_file?: false,
      # Outage writes of other nodes that came while this one had the database.
      early: []
    }

    Phoenix.PubSub.subscribe(Alternera.PubSub, @topic)
    Phoenix.PubSub.subscribe(Alternera.PubSub, Limits.invalidate_topic())
    :ok = DatabaseHealth.subscribe_local()
    :ok = DatabaseOfflineMode.subscribe_local()
    :net_kernel.monitor_nodes(true)
    # Before the listeners: an outage may have begun already.
    if state.follow?, do: restore_file(state.path)
    if state.follow?, do: send(self(), :look)
    {:ok, %{state | kept_in_file?: Table.kept?()}}
  end

  @impl true
  def handle_call({:wrote, store, key, entry}, _from, state) do
    send_others(state, {:wrote, store, key, entry})
    {:reply, :ok, state |> sent() |> apply_entry(store, key, entry)}
  end

  def handle_call({:removed, store, keys}, _from, state) do
    send_others(state, {:removed, store, keys})
    {:reply, :ok, state |> sent() |> apply_removed(store, keys)}
  end

  def handle_call({:changed, store}, _from, state) do
    send_others(state, {:changed, store})
    {:reply, :ok, state |> sent() |> doubt([store])}
  end

  def handle_call({:forget, store, store_key, prefix}, _from, state) do
    ms = now_ms()
    send_others(state, {:forget, store, store_key, prefix, ms})
    {:reply, forget_kept(store, store_key, prefix, ms), state |> sent() |> changed_state()}
  end

  def handle_call({:write, store, key, operation, limits, when_full}, _from, state) do
    case Table.copy(store) do
      %{state: :ready, table: table} ->
        {answer, state} = write_here(state, {store, table, key}, operation, limits, when_full)
        {:reply, answer, state}

      _no_copy ->
        {:reply, :none, state}
    end
  end

  def handle_call({:begin, store, settings}, _from, state) do
    copy = Table.copy(store) || blank(settings)
    copy = %{copy | settings: settings}

    copy =
      if copy.table,
        do: copy,
        else: %{copy | table: Table.new(), state: :loading, trusted?: false}

    Table.put(store, copy)
    {:reply, {copy.table, copy.generation}, state}
  end

  def handle_call({:take, store, generation, found, gone}, _from, state) do
    case Table.copy(store) do
      %{table: table, generation: ^generation} when table != nil ->
        for {key, entry, listed} <- found,
            takes?(Table.version(table, key), listed, entry),
            do: Table.set(store, table, key, entry)

        for {key, listed} <- gone,
            Table.version(table, key) == listed,
            do: Table.remove(store, table, key, nil)

        {:reply, :ok, changed_state(state)}

      _dropped_or_doubted ->
        {:reply, :stop, state}
    end
  end

  def handle_call({:finished, store, generation, result}, _from, state) do
    {:reply, :ok, finish(state, store, generation, result)}
  end

  def handle_call({:stores, stores}, _from, state) do
    {:reply, :ok, take_stores(state, stores)}
  end

  def handle_call({:claim, key}, {pid, _tag}, state) do
    case Table.kept(key) do
      nil ->
        {:reply, :none, state}

      {_later, :claimed} ->
        {:reply, :busy, state}

      {write, :waiting} ->
        Table.keep(key, nil, :claimed)
        ref = Process.monitor(pid)
        {:reply, {:ok, write}, put_in(state.claims[key], {ref, write})}
    end
  end

  def handle_call({:settled, key, result}, _from, state) do
    {:reply, :ok, settle(state, key, result)}
  end

  def handle_call({:away, away?}, _from, state), do: {:reply, :ok, turn(state, away?)}

  def handle_call({:save, path}, _from, state) do
    write_file(path, contents())
    {:reply, :ok, state}
  end

  def handle_call({:restore, path}, _from, state) do
    restore_file(path)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:look, state) do
    Process.send_after(self(), :look, @look_ms)
    {:noreply, state |> compare_when_due() |> store_kept() |> next_job() |> save_when_due()}
  end

  # From another node. Its numbers run on from 1 in each run of it.
  def handle_info({:store_copies, node, run, number, message}, state) do
    state =
      case state.heard[node] do
        {^run, last} when number == last + 1 -> state
        nil -> state
        _left_out_or_restarted -> doubt(state, :all)
      end

    {:noreply, state |> put_in([:heard, node], {run, number}) |> hear(message)}
  end

  def handle_info({:store_configs_changed, _tenant_id, _node}, state),
    do: {:noreply, state |> enqueue(:stores, :first) |> next_job()}

  def handle_info({:database_health, _status}, state), do: {:noreply, turn(state, away_now?())}

  def handle_info({:database_offline_mode, _settings}, state) do
    # What is kept is stored all the same, and the file with it until then.
    if DatabaseOfflineMode.enabled?() or Table.kept?(),
      do: :ok,
      else: SealedTerm.save(state.path, nil, @what)

    {:noreply, state |> changed_state() |> enqueue(:stores, :first) |> next_job()}
  end

  def handle_info({:nodeup, _node}, state) do
    Process.send_after(self(), :reconnected, @reconnected_ms)
    {:noreply, state |> doubt(:all) |> next_job()}
  end

  # What was sent between the connection and the topic's own is missed too.
  def handle_info(:reconnected, state),
    do: {:noreply, state |> doubt(:all) |> next_job()}

  def handle_info({:nodedown, node}, state),
    do: {:noreply, %{state | heard: Map.delete(state.heard, node)}}

  def handle_info({ref, result}, %{job: {%{ref: ref}, _job}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, state |> job_done(result) |> next_job()}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{job: {%{ref: ref}, job}} = state) do
    Logger.error(
      "Pipeline store: #{inspect(job)} of the copies failed: #{inspect(reason, limit: 5)}"
    )

    {:noreply, job_done(state, {:wait, 5_000})}
  end

  def handle_info({ref, _written}, %{file: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | file: nil}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{file: %{ref: ref}} = state) do
    Logger.error("Pipeline store: could not write the copies' file: #{inspect(reason, limit: 5)}")
    {:noreply, %{state | file: nil, written: -1}}
  end

  # Whoever was storing a kept write is gone. It may have been stored: for an
  # increment that is the one way to count it twice.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Enum.find(state.claims, fn {_key, {claimed, _write}} -> claimed == ref end) do
      {key, _claim} -> {:noreply, settle(state, key, :again)}
      nil -> {:noreply, state}
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(message, state) do
    Logger.warning("[Store.Copies] unexpected message ignored: #{inspect(message, limit: 5)}")
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    state = await_file(state)

    cond do
      not state.follow? -> :ok
      not file_wanted?() -> remove_kept_file(state)
      state.written != state.changes -> write_file(state.path, contents())
      true -> :ok
    end
  end

  # Not when the copy was written since `listed`, unless the row is the later.
  defp takes?(held, listed, entry),
    do: held == listed or held == nil or elem(entry.version, 0) > elem(held, 0)

  # -- what was written --------------------------------------------------------

  defp hear(state, {:wrote, store, key, entry}), do: apply_entry(state, store, key, entry)
  defp hear(state, {:removed, store, keys}), do: apply_removed(state, store, keys)
  defp hear(state, {:changed, store}), do: doubt(state, [store])

  defp hear(state, {:forget, store, store_key, prefix, ms}) do
    forget_kept(store, store_key, prefix, ms)
    changed_state(state)
  end

  # Made without the database: of no interest to a node that has it, which is
  # told again when the write is stored. But this node may be about to find
  # that it has lost it too (`turn/2`).
  defp hear(%{away?: false} = state, {:outage, _store, _key, _change} = message) do
    since = now() - @early_ms
    early = Enum.take_while(state.early, fn {at, _message} -> at > since end)
    %{state | early: Enum.take([{now(), message} | early], @early_most)}
  end

  defp hear(state, {:outage, store, key, change}) do
    case Table.copy(store) do
      %{state: :ready, table: table} ->
        hear_outage(store, table, key, change)
        changed_state(state)

      _no_copy ->
        state
    end
  end

  # An increment is added to what this node has, whose own may be in it.
  defp hear_outage(store, table, key, {:added, by, entry}) do
    case Table.entry(table, key) do
      %{value: value, version: {_n, time, origin}} = held when is_number(value) ->
        {number, later, _origin} = entry.version

        Table.set(store, table, key, %{
          held
          | value: value + by,
            written_ms: max(held.written_ms, entry.written_ms),
            version: {number, max(time, later), origin || :add}
        })

      _none_or_no_number ->
        newer(store, table, key, entry)
    end
  rescue
    ArithmeticError -> :ok
  end

  defp hear_outage(store, table, key, {:set, entry}) do
    newer(store, table, key, entry)
    superseded({store, key}, entry.written_ms)
  end

  defp hear_outage(store, table, key, {:deleted, version, ms}) do
    if above?(version, Table.version(table, key)), do: Table.remove(store, table, key, version)
    superseded({store, key}, ms)
  end

  # The keys of those that are being stored this moment are answered: the caller
  # waits for them.
  defp forget_kept(store, store_key, prefix, ms) do
    for {{^store, {^store_key, key}} = kept_key, write, state} <- Table.all_kept(),
        state == :claimed or (Entry.kept_ms(write) <= ms and begins?(write, prefix)),
        reduce: [] do
      busy when state == :claimed ->
        [key | busy]

      busy ->
        Table.forget(kept_key)
        busy
    end
  end

  defp begins?(_write, ""), do: true
  # The delete of a key that is deleted now changes nothing.
  defp begins?({:delete, _ms}, _prefix), do: false
  defp begins?({:set, entry}, prefix), do: String.starts_with?(entry.readable, prefix)
  defp begins?({:add, %{entry: entry}}, prefix), do: String.starts_with?(entry.readable, prefix)

  # This node's own earlier write of the key is not to be stored any more.
  defp superseded(key, ms) do
    with {write, :waiting} when write != nil <- Table.kept(key),
         true <- Entry.kept_ms(write) < ms,
         do: Table.forget(key)
  end

  defp newer(store, table, key, entry) do
    if above?(entry.version, Table.version(table, key)), do: Table.set(store, table, key, entry)
  end

  defp above?(_version, nil), do: true
  defp above?({n, t, _}, {held_n, held_t, _}), do: {n, t} > {held_n, held_t}

  # A delete has the number of the entry that it deleted.
  defp removes?(version, held), do: version == held or above?(version, held)

  defp apply_entry(state, {tenant_id, name} = store, key, entry) do
    case Table.copy(store) do
      %{table: table} when table != nil ->
        newer(store, table, key, entry)
        {entries, bytes} = Table.usage(store)

        case too_large(store, entries, bytes, limits(tenant_id)) do
          :ok ->
            changed_state(state)

          {:error, why} ->
            Logger.warning(
              "Pipeline store: #{name} (tenant #{tenant_id}) has become too large to hold in " <>
                "memory: #{why}"
            )

            # The next comparison tells the tenant.
            state |> give_up(store, why) |> enqueue({:sync, store}, :last)
        end

      _no_copy ->
        state
    end
  end

  defp apply_removed(state, store, keys) do
    with %{table: table} when table != nil <- Table.copy(store) do
      for {key, version} <- keys,
          removes?(version, Table.version(table, key)),
          do: Table.remove(store, table, key, version)
    end

    changed_state(state)
  end

  defp give_up(state, store, why) do
    Table.drop_entries(store)

    with %{} = copy <- Table.copy(store),
         do:
           Table.put(store, %{
             copy
             | state: :too_large,
               why: why,
               trusted?: false,
               generation: copy.generation + 1
           })

    changed_state(state)
  end

  # -- a write without the database --------------------------------------------

  defp write_here(state, {store, table, key}, operation, limits, when_full) do
    now_us = System.os_time(:microsecond)
    held = Table.entry(table, key)
    current = if is_map(held), do: Entry.live(held, div(now_us, 1000))
    above = Table.version(table, key) || {0, 0, nil}

    with {:ok, answer, made, kept} <-
           Entry.write(operation, elem(key, 1), current, above, limits, now_us),
         :ok <- room(store, table, key, current, made, limits, when_full) do
      {answer, keep(state, store, table, key, made, kept)}
    else
      {:error, _reason} = error -> {error, state}
    end
  end

  defp keep(state, _store, _table, _key, :same, nil), do: state

  defp keep(state, store, table, key, made, write) do
    change =
      case {made, write} do
        {{:deleted, version}, {:delete, ms}} ->
          Table.remove(store, table, key, version)
          {:deleted, version, ms}

        {entry, {:add, %{by: by}}} ->
          Table.set(store, table, key, entry)
          {:added, by, entry}

        {entry, {:set, _entry}} ->
          Table.set(store, table, key, entry)
          {:set, entry}
      end

    case Table.kept({store, key}) do
      nil -> Table.keep({store, key}, write, :waiting)
      {earlier, held} -> Table.keep({store, key}, Entry.keep(earlier, write), held)
    end

    send_others(state, {:outage, store, key, change})
    state |> sent() |> changed_state()
  end

  # Only a new key needs room.
  defp room(_store, _table, _key, current, _made, _limits, _when_full) when current != nil,
    do: :ok

  defp room(_store, _table, _key, _current, :same, _limits, _when_full), do: :ok

  defp room({tenant_id, _name} = store, table, {store_key, _key} = key, nil, made, limits, full) do
    {all, all_bytes} = Table.usage(store)
    own = limits(tenant_id)
    now_ms = now_ms()

    # The store's limits are for each environment apart.
    {entries, bytes} =
      if all + 1 > limits.max_entries or all_bytes + made.bytes > limits.max_bytes do
        outlines = Table.outlines(table, now_ms, store_key)
        {length(outlines), Enum.sum_by(outlines, &elem(&1, 4))}
      else
        {all, all_bytes}
      end

    cond do
      # A key that comes and goes leaves its write here.
      Table.kept_count(store) >= 2 * own.entries or
          too_large(store, all + 1, all_bytes + made.bytes, own) != :ok ->
        {:error, :store_full}

      entries + 1 <= limits.max_entries and bytes + made.bytes <= limits.max_bytes ->
        :ok

      full == :evict ->
        evict(store, table, key, now_ms)

      true ->
        {:error, :store_full}
    end
  end

  # As the database does it: those that end soonest, then the oldest. They are
  # only out of this copy, and are there again when the database is.
  defp evict(store, table, {store_key, _key}, now_ms) do
    table
    |> Table.outlines(now_ms, store_key)
    |> Enum.sort_by(fn {_key, _version, written_ms, expires_ms, _bytes} ->
      {expires_ms || :never, written_ms}
    end)
    |> Enum.take(@evict)
    |> Enum.each(fn {key, version, _written, _expires, _bytes} ->
      Table.remove(store, table, key, version)
    end)
  end

  # -- storing what was kept ---------------------------------------------------

  defp settle(state, {store, entry_key} = key, result) do
    {claim, claims} = Map.pop(state.claims, key)
    with {ref, _write} <- claim, do: Process.demonitor(ref, [:flush])
    state = changed_state(%{state | claims: claims})
    later = with {later, _held} <- Table.kept(key), do: later

    case {result, claim, later} do
      {:again, {_ref, write}, nil} -> Table.keep(key, write, :waiting)
      {:again, {_ref, write}, later} -> Table.keep(key, Entry.keep(write, later), :waiting)
      {_stored, _claim, nil} -> Table.forget(key)
      {_stored, _claim, later} -> Table.keep(key, later, :waiting)
    end

    # An increment that the file still lists would be added again after a kill.
    state = if Table.kept?(), do: state, else: %{state | write_at: now()}

    case result do
      %{} = entry ->
        send_others(state, {:wrote, store, entry_key, entry})
        state |> sent() |> apply_entry(store, entry_key, entry)

      # The database has something else than the copy.
      :other ->
        doubt(state, [store])

      :again ->
        state
    end
  end

  # -- following the database --------------------------------------------------

  defp away_now?, do: DatabaseHealth.offline?() or DatabaseHealth.cannot_save?()

  defp turn(%{away?: away?} = state, away?), do: state |> store_kept() |> next_job()

  # What the copies are now is what the outage has: in the file at once.
  defp turn(state, true) do
    since = now() - @early_ms
    state = doubt_only(%{state | away?: true, queue: []}, :all)

    state.early
    |> Enum.take_while(fn {at, _message} -> at > since end)
    |> List.foldr(%{state | early: []}, fn {_at, message}, state -> hear(state, message) end)
    |> Map.put(:write_at, now())
    |> save_when_due()
  end

  defp turn(state, false) do
    %{state | away?: false, waits_until: now(), compare_at: now() + @compare_ms}
    |> store_kept()
    |> enqueue(:stores, :last)
    |> doubt(:all)
    |> next_job()
  end

  # Reads go to the database until the copies have been compared with it.
  defp doubt(state, stores), do: state |> doubt_only(stores) |> compare(stores)

  defp doubt_only(state, stores) do
    for {store, copy} <- Table.all(),
        stores == :all or store in stores,
        do: Table.put(store, %{copy | trusted?: false, generation: copy.generation + 1})

    state
  end

  defp compare(state, stores) do
    for(
      {store, copy} <- Table.all(),
      stores == :all or store in stores,
      needed?(copy.settings),
      do: store
    )
    |> Enum.reduce(state, &enqueue(&2, {:sync, &1}, :last))
  end

  defp compare_when_due(%{away?: false} = state) do
    if now() >= state.compare_at do
      %{sweep(state) | compare_at: now() + @compare_ms}
      |> enqueue(:stores, :last)
      |> compare(:all)
    else
      state
    end
  end

  defp compare_when_due(state) do
    if now() >= state.compare_at,
      do: %{sweep(state) | compare_at: now() + @compare_ms},
      else: state
  end

  defp sweep(state) do
    for {store, %{table: table}} <- Table.all(),
        table != nil,
        do: Table.sweep(store, table, state.away?)

    state
  end

  defp store_kept(%{away?: false} = state) do
    if Table.kept?() and now() >= state.waits_until,
      do: enqueue(state, :write_back, :first),
      else: state
  end

  defp store_kept(state), do: state

  defp take_stores(state, stores) do
    licensed? = Licensing.feature_enabled?(:persistent_store)
    stores = if licensed?, do: Map.new(stores), else: %{}

    state =
      for {store, _copy} <- Table.all(), not is_map_key(stores, store), reduce: state do
        state ->
          Table.drop(store)
          enqueue(state, {:no_notice, store}, :last)
      end

    Enum.reduce(stores, state, fn {store, settings}, state ->
      copy = Table.copy(store) || blank(settings)
      Table.put(store, %{copy | settings: settings})

      cond do
        not needed?(settings) ->
          Table.drop_entries(store)

          Table.put(store, %{
            Table.copy(store)
            | state: :none,
              trusted?: false,
              why: nil,
              told: :fits,
              generation: copy.generation + 1
          })

          # The first time too: an earlier run of this node may have said it.
          if copy.told == :fits, do: state, else: enqueue(state, {:no_notice, store}, :last)

        copy.state == :none ->
          Table.put(store, %{copy | settings: settings, state: :loading})
          enqueue(state, {:sync, store}, :last)

        true ->
          state
      end
    end)
  end

  defp blank(settings) do
    %{
      table: nil,
      state: :none,
      trusted?: false,
      generation: 0,
      settings: settings,
      synced_at: nil,
      why: nil,
      told: nil
    }
  end

  defp finish(state, store, generation, result) do
    case {Table.copy(store), result} do
      {%{generation: ^generation} = copy, :same} ->
        Table.put(store, %{
          copy
          | state: :ready,
            trusted?: not state.away?,
            synced_at: DateTime.utc_now(:second),
            why: nil,
            told: :fits
        })

        state

      {%{generation: ^generation} = copy, {:too_large, why}} ->
        Table.put(store, %{copy | told: :too_large})
        give_up(state, store, why)

      # Its kept writes come first: they are only in the copy.
      {%{generation: ^generation}, :later} ->
        state

      # While the database does not answer nothing is known to be wrong.
      {%{generation: ^generation} = copy, :failed} ->
        if DatabaseHealth.readable?(), do: Table.put(store, %{copy | trusted?: false})
        state

      # Something was missed while it was compared.
      {%{}, _result} ->
        enqueue(state, {:sync, store}, :last)

      {nil, _result} ->
        state
    end
  end

  # -- one thing at a time with the database -----------------------------------

  defp enqueue(%{follow?: false} = state, _job, _where), do: state

  defp enqueue(state, job, where) do
    cond do
      job in state.queue -> state
      where == :first -> %{state | queue: [job | state.queue]}
      true -> %{state | queue: state.queue ++ [job]}
    end
  end

  defp next_job(%{job: nil, away?: false, queue: [job | queue]} = state) do
    if DatabaseHealth.readable?() do
      task = Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn -> run(job) end)
      %{state | job: {task, job}, queue: queue}
    else
      state
    end
  end

  defp next_job(state), do: state

  defp run(:stores), do: Sync.stores()
  defp run({:sync, store}), do: Sync.run(store)
  defp run({:no_notice, store}), do: Sync.withdraw_notice(store)
  defp run(:write_back), do: WriteBack.run()

  defp job_done(%{job: {_task, :write_back}} = state, {:wait, ms}),
    do: %{state | job: nil, waits_until: now() + ms}

  defp job_done(%{job: {_task, :write_back}} = state, _done),
    do: compare(%{state | job: nil}, :all)

  defp job_done(state, _result), do: %{state | job: nil}

  # -- to the other nodes ------------------------------------------------------

  defp send_others(state, message) do
    Phoenix.PubSub.broadcast_from(
      Alternera.PubSub,
      self(),
      @topic,
      {:store_copies, node(), state.run, state.sent + 1, message}
    )
  end

  defp sent(state), do: %{state | sent: state.sent + 1}
  defp changed_state(state), do: %{state | changes: state.changes + 1}

  # -- the file ----------------------------------------------------------------

  defp file_wanted?, do: DatabaseOfflineMode.enabled?() or Table.kept?()

  defp save_when_due(%{follow?: true, file: nil} = state) do
    if file_wanted?(), do: save_changes(state), else: remove_kept_file(state)
  end

  defp save_when_due(state), do: state

  # The mode is off and the last kept write is stored.
  defp remove_kept_file(%{kept_in_file?: true} = state) do
    case SealedTerm.save(state.path, nil, @what) do
      :ok -> %{state | kept_in_file?: false}
      # Logged, and tried again in a second.
      {:error, _reason} -> state
    end
  end

  defp remove_kept_file(state), do: state

  defp save_changes(state) do
    if state.written != state.changes and now() >= state.write_at do
      path = state.path
      kept? = Table.kept?()

      task =
        Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn ->
          write_file(path, contents())
        end)

      wait = if kept?, do: @write_kept_ms, else: @write_file_ms

      %{
        state
        | file: task,
          written: state.changes,
          write_at: now() + wait,
          kept_in_file?: kept?
      }
    else
      state
    end
  end

  defp await_file(%{file: nil} = state), do: state

  defp await_file(%{file: task} = state) do
    Task.yield(task, 30_000) || Task.shutdown(task)
    %{state | file: nil}
  end

  # A claimed write counts as not stored: the one who stores it may not get to.
  defp contents do
    %{
      format: @format,
      copies:
        for {store, copy} <- Table.all() do
          entries =
            if copy.state == :ready and copy.settings.during_outage != :refuse,
              do: entries_of(copy.table),
              else: []

          {store, Map.drop(copy, [:table, :generation, :trusted?]), entries}
        end,
      kept: for({key, write, _state} <- Table.all_kept(), write != nil, do: {key, write})
    }
  end

  defp entries_of(table) do
    Table.entries(table)
  rescue
    ArgumentError -> []
  end

  defp write_file(path, contents), do: SealedTerm.save(path, contents, @what)

  defp restore_file(path) do
    # A value's structs are known by their names, which have to be there.
    Enum.each([Ops, Jason.OrderedObject], &Code.ensure_loaded!/1)

    case SealedTerm.read(path, @what) do
      %{format: @format, copies: copies, kept: kept} ->
        for {store, copy, entries} <- copies, do: restore_copy(store, copy, entries)
        for {key, write} <- kept, do: Table.keep(key, write, :waiting)

        if kept != [],
          do:
            Logger.warning(
              "Pipeline store: #{length(kept)} writes made without the database are to be stored"
            )

      nil ->
        :ok

      _other ->
        Logger.error("Pipeline store: #{path} has a format this version does not know: not used")
    end
  end

  # Without its entries (a store that refuses in an outage) it is loaded anew.
  defp restore_copy(store, copy, entries) do
    held? = copy.state == :ready and copy.settings.during_outage != :refuse
    state = if copy.state == :too_large or held?, do: copy.state, else: :none
    table = if held?, do: Table.new()

    Table.put(store, %{
      blank(copy.settings)
      | table: table,
        state: state,
        synced_at: copy.synced_at,
        why: copy.why
    })

    for {key, entry} <- entries, do: Table.set(store, table, key, entry)
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp now_ms, do: System.os_time(:millisecond)
end

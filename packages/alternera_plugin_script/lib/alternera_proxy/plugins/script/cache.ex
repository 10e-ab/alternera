defmodule AlterneraProxy.Plugins.Script.Cache do
  @moduledoc """
  Prepared Lua states of Script steps (`Script.Lua.prepare/1`), keyed by
  the hash of the source `init/1` computed.

  Preparing a state (a fresh Luerl VM, the globals removed, the helpers
  installed, the chunk compiled) costs far more than a call, so it is done
  once per script. A Luerl state is an immutable term: a call runs on it
  and drops what it leaves behind, so nothing carries over between calls.

  The states are kept in `:persistent_term`, which a call reads without
  copying: from an ETS table, every call copied the whole state (about 25
  KB for a short script) into its fresh process, and under load that copy
  took a millisecond or more of the call's time. The price is paid when a
  state goes: replacing or erasing a persistent term makes the VM scan
  every process's heap, so it happens only when a script is evicted or the
  cache cleared. A tenant that runs more distinct scripts than its limit
  evicts on most of its misses, so each such call costs a scan of every
  process on the node; `script_cache_max_entries` is the remedy, and the
  user guide says to raise it in that case.

  An ETS table owned by this process keeps the bookkeeping per tenant, a
  row per tenant and hash with the time that tenant last used it, and this
  process evicts a tenant's least recently used entries above its limit:
  the tenant's `script_cache_max_entries` (256 by default), so one tenant's
  scripts never push out another's. Calls without a tenant (a preview, a
  step run by hand) share one more set of rows under the default limit. A
  state is kept while any tenant's row names it: two tenants running the
  same source share one state, and it is erased only when the last row
  naming it goes. A hit stamps its row at most once per `stamp_interval_ms`
  (1 s by default): every call to a script reads the same row, and a write
  on each one queued them all on it. A miss is prepared by the caller
  (inside the sandboxed call process, under its limits) and stored.

  A tenant that lowers its limit is trimmed to it the next time it adds a
  script.

  Without this process (before it has started) a state is prepared per
  call and not kept.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.Plugin.Provisional.Reads
  alias AlterneraProxy.Plugins.Script.Lua
  alias AlterneraProxy.Plugins.Script.Memo

  @default_stamp_interval_ms 1_000

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    # So `terminate/2` runs when the supervisor stops it, and the states go
    # with the table that names them.
    Process.flag(:trap_exit, true)

    _ =
      :ets.new(name, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])

    # What scripts' sources give (`Script.Memo`) lives as long as the
    # application's Cache; one under another name (a test's) makes none.
    if name == __MODULE__, do: :ok = Memo.create()

    # States a previous incarnation left behind (it crashed before
    # `terminate/2`) are named by no row any more: they go now.
    erase_all(name)

    interval =
      System.convert_time_unit(
        Keyword.get(opts, :stamp_interval_ms, @default_stamp_interval_ms),
        :millisecond,
        :native
      )

    :persistent_term.put(interval_key(name), interval)

    # A fixed limit, or a function of the owner (tests); otherwise the
    # tenant's setting.
    {:ok, %{table: name, max_entries: Keyword.get(opts, :max_entries)}}
  end

  @impl true
  def terminate(_reason, %{table: table}) do
    erase_all(table)
    :ok
  end

  @doc """
  The prepared state for `source`, whose hash is `hash`, for `owner` (a
  tenant id, or nil): from the cache, or prepared now and cached.
  `{:error, message}` when the source does not compile. Without the cache
  process the state is prepared and not kept.
  """
  @spec fetch(String.t(), String.t(), atom(), String.t() | nil) ::
          {:ok, Lua.prepared()} | {:error, String.t()}
  def fetch(hash, source, cache \\ __MODULE__, owner \\ nil) do
    case lookup(hash, cache, owner) do
      {:ok, prepared} ->
        {:ok, prepared}

      :miss ->
        with {:ok, prepared} <- Lua.prepare(source) do
          put(hash, prepared, cache, owner)
          {:ok, prepared}
        end
    end
  end

  @doc """
  The cached state for `hash`, its use by `owner` noted, or `:miss`. A
  state another tenant cached is a hit, and gets a row of `owner`'s.
  """
  @spec lookup(String.t(), atom(), String.t() | nil) :: {:ok, Lua.prepared()} | :miss
  def lookup(hash, cache \\ __MODULE__, owner \\ nil) do
    case :persistent_term.get(key(cache, hash), nil) do
      nil ->
        :miss

      prepared ->
        stamp({owner, hash}, cache)
        {:ok, prepared}
    end
  end

  # The row's time of last use, rewritten only once it is older than the
  # interval; added when the owner has none.
  defp stamp(row, cache) do
    now = System.monotonic_time()

    case :ets.lookup(cache, row) do
      [{^row, used}] ->
        if now - used >= :persistent_term.get(interval_key(cache), 0),
          do: :ets.update_element(cache, row, {2, now})

      [] ->
        if :ets.insert_new(cache, {row, now}), do: GenServer.cast(cache, {:evict, elem(row, 0)})
    end
  rescue
    ArgumentError ->
      Logger.warning("Script cache #{inspect(cache)} is not running; a use was not noted")
      :ok
  end

  @doc "The hashes in the cache, of every owner."
  @spec hashes(atom()) :: [String.t()]
  def hashes(cache \\ __MODULE__) do
    cache |> :ets.select([{{{:_, :"$1"}, :_}, [], [:"$1"]}]) |> Enum.uniq()
  rescue
    ArgumentError ->
      Logger.warning("Script cache #{inspect(cache)} is not running")
      []
  end

  @doc "The hashes `owner` has in the cache."
  @spec hashes(atom(), String.t() | nil) :: [String.t()]
  def hashes(cache, owner) do
    :ets.select(cache, [{{{owner, :"$1"}, :_}, [], [:"$1"]}])
  rescue
    ArgumentError ->
      Logger.warning("Script cache #{inspect(cache)} is not running")
      []
  end

  @doc "Empties the cache."
  @spec clear(atom()) :: :ok
  def clear(cache \\ __MODULE__) do
    erase_all(cache)

    try do
      :ets.delete_all_objects(cache)
    rescue
      ArgumentError ->
        Logger.warning("Script cache #{inspect(cache)} is not running; nothing to clear")
        :ok
    end

    :ok
  end

  @doc false
  # Where the state for `hash` of `cache` is kept.
  def key(cache, hash), do: {__MODULE__, cache, hash}

  defp interval_key(cache), do: {__MODULE__, cache, :stamp_interval}

  defp put(hash, prepared, cache, owner) do
    # Only with the bookkeeping row: a state no row names could never be
    # evicted.
    if :ets.whereis(cache) == :undefined do
      Logger.warning("Script cache #{inspect(cache)} is not running; the script is not cached")
    else
      key = key(cache, hash)
      # Another call put it since this one missed: replacing it would make
      # the VM scan every process for nothing.
      if :persistent_term.get(key, nil) == nil, do: :persistent_term.put(key, prepared)
      :ets.insert(cache, {{owner, hash}, System.monotonic_time()})
      GenServer.cast(cache, {:evict, owner})
    end
  end

  # Every state of `cache`, whatever its rows say.
  defp erase_all(cache) do
    for {{__MODULE__, ^cache, hash} = key, _state} <- :persistent_term.get(),
        hash != :stamp_interval,
        do: :persistent_term.erase(key)

    :ok
  end

  @impl true
  def handle_cast({:evict, owner}, %{table: table} = state) do
    rows = :ets.select(table, [{{{owner, :"$1"}, :"$2"}, [], [{{:"$2", :"$1"}}]}])
    excess = length(rows) - max_entries(state, owner)

    if excess > 0 do
      rows
      |> Enum.sort()
      |> Enum.take(excess)
      |> Enum.each(fn {_used, hash} ->
        :ets.delete(table, {owner, hash})

        # Kept while another owner's row names it.
        if :ets.select_count(table, [{{{:_, hash}, :_}, [], [true]}]) == 0,
          do: :persistent_term.erase(key(table, hash))
      end)
    end

    {:noreply, state}
  end

  defp max_entries(%{max_entries: max}, _owner) when is_integer(max), do: max
  defp max_entries(%{max_entries: max}, owner) when is_function(max, 1), do: max.(owner)
  defp max_entries(_state, tenant_id), do: Reads.script_cache_max_entries(tenant_id)
end

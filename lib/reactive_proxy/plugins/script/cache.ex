defmodule ReactiveProxy.Plugins.Script.Cache do
  @moduledoc """
  Prepared Lua states of Script steps (`Script.Lua.prepare/1`), keyed by
  the hash of the source `init/1` computed.

  Preparing a state (a fresh Luerl VM, the globals removed, the helpers
  installed, the chunk compiled) costs far more than a call, so it is done
  once per script. A Luerl state is an immutable term: a call copies the
  prepared one out of the table, runs on the copy and drops what it leaves
  behind, so nothing carries over between calls.

  One public ETS table owned by this process, so it outlives the call
  processes that fill it. A miss is prepared by the caller (inside the
  sandboxed call process, under its limits) and inserted; this process then
  evicts the least recently used entries above `max_entries` (256 by
  default). A hit stamps the entry with the time it was used.
  """

  use GenServer

  require Logger

  alias ReactiveProxy.Plugins.Script.Lua

  @default_max_entries 256

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)

    _ =
      :ets.new(name, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])

    {:ok, %{table: name, max_entries: Keyword.get(opts, :max_entries, @default_max_entries)}}
  end

  @doc """
  The prepared state for `source`, whose hash is `hash`: from the table, or
  prepared now and cached. `{:error, message}` when the source does not
  compile. Without the table (before this process has started) the state is
  prepared and not kept.
  """
  @spec fetch(String.t(), String.t(), atom()) :: {:ok, Lua.prepared()} | {:error, String.t()}
  def fetch(hash, source, cache \\ __MODULE__) do
    case lookup(hash, cache) do
      {:ok, prepared} ->
        {:ok, prepared}

      :miss ->
        with {:ok, prepared} <- Lua.prepare(source) do
          put(hash, prepared, cache)
          {:ok, prepared}
        end
    end
  end

  @doc "The cached state for `hash`, stamped as used, or `:miss`."
  @spec lookup(String.t(), atom()) :: {:ok, Lua.prepared()} | :miss
  def lookup(hash, cache \\ __MODULE__) do
    case :ets.lookup(cache, hash) do
      [{^hash, prepared, _used}] ->
        :ets.update_element(cache, hash, {3, System.monotonic_time()})
        {:ok, prepared}

      [] ->
        :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @doc "The hashes in the cache."
  @spec hashes(atom()) :: [String.t()]
  def hashes(cache \\ __MODULE__) do
    :ets.select(cache, [{{:"$1", :_, :_}, [], [:"$1"]}])
  rescue
    ArgumentError -> []
  end

  @doc "Empties the cache."
  @spec clear(atom()) :: :ok
  def clear(cache \\ __MODULE__) do
    :ets.delete_all_objects(cache)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp put(hash, prepared, cache) do
    :ets.insert(cache, {hash, prepared, System.monotonic_time()})
    GenServer.cast(cache, :evict)
  rescue
    ArgumentError ->
      Logger.warning("Script cache #{inspect(cache)} is not running; the script is not cached")
  end

  @impl true
  def handle_cast(:evict, %{table: table, max_entries: max} = state) do
    excess = :ets.info(table, :size) - max

    if excess > 0 do
      table
      |> :ets.select([{{:"$1", :_, :"$2"}, [], [{{:"$2", :"$1"}}]}])
      |> Enum.sort()
      |> Enum.take(excess)
      |> Enum.each(fn {_used, hash} -> :ets.delete(table, hash) end)
    end

    {:noreply, state}
  end
end

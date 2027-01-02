defmodule Alternera.Pipelines.Store.Copies.Table do
  @moduledoc """
  The ETS tables behind a node's copies of persistent stores (`Store.Copies`),
  and nothing about when they are right. Only the process of `Store.Copies`
  writes them; everyone reads.

    * one row for each persistent store, with its settings and the state of its
      copy;
    * a table for each copy, its entries by store key and key. An entry that
      was removed leaves its version for a minute, so that an older write that
      comes late is known for what it is;
    * what the copies take, for a store, a tenant and a store key;
    * the writes made in an outage that are not stored yet.
  """

  alias Alternera.Pipelines.Store.Copies.Entry
  alias Alternera.Pipelines.Store.Copies.Rows

  @copies :pipeline_store_copies
  @usage :pipeline_store_copies_usage
  @kept :pipeline_store_kept_writes
  @gone_ms 60_000

  @type copy :: %{
          table: :ets.tid() | nil,
          state: :none | :loading | :ready | :too_large,
          trusted?: boolean(),
          generation: non_neg_integer(),
          settings: map(),
          synced_at: DateTime.t() | nil,
          why: String.t() | nil,
          told: :fits | :too_large | nil
        }

  @spec init() :: :ok
  def init do
    :ets.new(@copies, [:set, :protected, :named_table, read_concurrency: true])
    :ets.new(@usage, [:set, :protected, :named_table, read_concurrency: true])
    :ets.new(@kept, [:ordered_set, :protected, :named_table, read_concurrency: true])
    :ok
  end

  # -- the copies --------------------------------------------------------------

  @spec copy(Rows.store()) :: copy() | nil
  def copy(store) do
    case lookup(@copies, store) do
      [{_store, copy}] -> copy
      [] -> nil
    end
  end

  @spec all() :: [{Rows.store(), copy()}]
  def all, do: if(:ets.whereis(@copies) == :undefined, do: [], else: :ets.tab2list(@copies))

  @spec put(Rows.store(), copy()) :: true
  def put(store, copy), do: :ets.insert(@copies, {store, copy})

  @spec new() :: :ets.tid()
  def new, do: :ets.new(:pipeline_store_copy, [:set, :protected, read_concurrency: true])

  @doc "Forgets the store."
  @spec drop(Rows.store()) :: :ok
  def drop(store) do
    drop_entries(store)
    :ets.delete(@copies, store)
    :ok
  end

  @spec drop_entries(Rows.store()) :: :ok
  def drop_entries({tenant_id, _name} = store) do
    with %{table: table} = copy when table != nil <- copy(store) do
      for {{store_key, _key}, _version, _written, _expires, bytes, _readable, _value} <-
            :ets.select(table, [
              {{:"$1", :"$2", :"$3", :"$4", :"$5", :_, :_}, [],
               [{{:"$1", :"$2", :"$3", :"$4", :"$5", nil, nil}}]}
            ]),
          do: use_more(store_key, -1, -bytes)

      {entries, bytes} = usage(store)
      use_more({:tenant, tenant_id}, -entries, -bytes)
      :ets.delete(@usage, store)
      put(store, %{copy | table: nil})
      :ets.delete(table)
    end

    :ok
  end

  # -- the entries of one ------------------------------------------------------

  @doc "The entry of `key`, live or not, `{:gone, version}`, or nil."
  @spec entry(:ets.tid(), Rows.key()) :: Entry.t() | {:gone, Entry.version()} | nil
  def entry(table, key) do
    case :ets.lookup(table, key) do
      [{_key, version, _gone_at}] -> {:gone, version}
      [row] -> to_entry(row)
      [] -> nil
    end
  end

  @spec version(:ets.tid(), Rows.key()) :: Entry.version() | nil
  def version(table, key) do
    case entry(table, key) do
      %{version: version} -> version
      {:gone, version} -> version
      nil -> nil
    end
  end

  @spec set(Rows.store(), :ets.tid(), Rows.key(), Entry.t()) :: :ok
  def set(store, table, key, entry) do
    {was, was_bytes} = weight(table, key)

    :ets.insert(
      table,
      {key, entry.version, entry.written_ms, entry.expires_ms, entry.bytes, entry.readable,
       entry.value}
    )

    count(store, key, 1 - was, entry.bytes - was_bytes)
  end

  @doc "Removes `key`, leaving `version` for a minute (nil: nothing)."
  @spec remove(Rows.store(), :ets.tid(), Rows.key(), Entry.version() | nil) :: :ok
  def remove(store, table, key, version) do
    {was, was_bytes} = weight(table, key)

    if version,
      do: :ets.insert(table, {key, version, System.monotonic_time(:millisecond)}),
      else: :ets.delete(table, key)

    count(store, key, -was, -was_bytes)
  end

  defp weight(table, key) do
    case :ets.lookup(table, key) do
      [{_key, _version, _written, _expires, bytes, _readable, _value}] -> {1, bytes}
      _gone_or_none -> {0, 0}
    end
  end

  @doc "Every entry, or those of one store key."
  @spec entries(:ets.tid(), String.t() | :_) :: [{Rows.key(), Entry.t()}]
  def entries(table, store_key \\ :_) do
    for row <- :ets.match_object(table, {{store_key, :_}, :_, :_, :_, :_, :_, :_}),
        do: {elem(row, 0), to_entry(row)}
  end

  @doc "`{key, version, written_ms, expires_ms, bytes}` of every live entry at `now_ms`, or of one store key's."
  @spec outlines(:ets.tid(), integer(), String.t() | :_) :: [tuple()]
  def outlines(table, now_ms, store_key \\ :_) do
    :ets.select(table, [
      {{{store_key, :_}, :"$2", :"$3", :"$4", :"$5", :_, :_},
       [{:orelse, {:==, :"$4", nil}, {:>, :"$4", now_ms}}],
       [{{{:element, 1, :"$_"}, :"$2", :"$3", :"$4", :"$5"}}]}
    ])
  end

  @doc "The versions of what was removed."
  @spec gone(:ets.tid()) :: %{Rows.key() => Entry.version()}
  def gone(table),
    do: table |> :ets.select([{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}]) |> Map.new()

  @doc """
  Frees what has ended, and what was removed more than a minute ago. In an
  outage the versions stay, which say what an increment goes on from, and a write
  that is kept for an entry that has ended and that the database never had is
  forgotten.
  """
  @spec sweep(Rows.store(), :ets.tid(), boolean()) :: :ok
  def sweep(store, table, away?) do
    now_ms = System.os_time(:millisecond)

    ended =
      :ets.select(table, [
        {{:"$1", :"$2", :_, :"$3", :_, :_, :_}, [{:"=/=", :"$3", nil}, {:"=<", :"$3", now_ms}],
         [{{:"$1", :"$2"}}]}
      ])

    for {key, version} <- ended do
      if away? and elem(version, 0) > 0 do
        remove(store, table, key, version)
      else
        remove(store, table, key, nil)
        if away?, do: forget_ended({store, key})
      end
    end

    unless away? do
      before = System.monotonic_time(:millisecond) - @gone_ms
      :ets.select_delete(table, [{{:_, :_, :"$1"}, [{:<, :"$1", before}], [true]}])
    end

    :ok
  end

  defp forget_ended(key) do
    with {write, :waiting} when write != nil <- kept(key), do: forget(key)
  end

  defp to_entry({_key, version, written_ms, expires_ms, bytes, readable, value}) do
    %{
      version: version,
      readable: readable,
      value: value,
      bytes: bytes,
      written_ms: written_ms,
      expires_ms: expires_ms
    }
  end

  # -- what they take ----------------------------------------------------------

  @doc "`{entries, bytes}` of a store, `{:tenant, id}` or a store key."
  @spec usage(term()) :: {non_neg_integer(), non_neg_integer()}
  def usage(of) do
    case lookup(@usage, of) do
      [{_of, entries, bytes}] -> {entries, bytes}
      [] -> {0, 0}
    end
  end

  defp count(_store, _key, 0, 0), do: :ok

  defp count({tenant_id, _name} = store, {store_key, _key}, entries, bytes) do
    use_more(store, entries, bytes)
    use_more({:tenant, tenant_id}, entries, bytes)
    use_more(store_key, entries, bytes)
  end

  defp use_more(of, entries, bytes) do
    if :ets.update_counter(@usage, of, [{2, entries}, {3, bytes}], {of, 0, 0}) == [0, 0],
      do: :ets.delete(@usage, of)

    :ok
  end

  # -- the writes that are kept ------------------------------------------------

  @typedoc "A kept write's key: the store, then the entry's key."
  @type kept_key :: {Rows.store(), Rows.key()}

  @spec kept?() :: boolean()
  def kept?, do: :ets.whereis(@kept) != :undefined and :ets.info(@kept, :size) > 0

  @doc """
  What is kept for `key`: the write, or nil when the one there was is being
  stored, and whether one is.
  """
  @spec kept(kept_key()) :: {Entry.kept() | nil, :waiting | :claimed} | nil
  def kept(key) do
    case lookup(@kept, key) do
      [{_key, write, state}] -> {write, state}
      [] -> nil
    end
  end

  @spec all_kept() :: [{kept_key(), Entry.kept() | nil, :waiting | :claimed}]
  def all_kept, do: if(kept?(), do: :ets.tab2list(@kept), else: [])

  @spec kept_count() :: non_neg_integer()
  def kept_count, do: if(kept?(), do: :ets.info(@kept, :size), else: 0)

  @doc "The keys of at most `limit` writes that wait, after `key`."
  @spec kept_keys(kept_key() | nil, pos_integer()) :: [kept_key()]
  def kept_keys(previous, limit) do
    guard = if previous, do: [{:>, :"$1", {:const, previous}}], else: []

    case :ets.select(@kept, [{{:"$1", :_, :waiting}, guard, [:"$1"]}], limit) do
      {keys, _more} -> keys
      :"$end_of_table" -> []
    end
  end

  @doc "How many writes are kept for `store`."
  @spec kept_count(Rows.store()) :: non_neg_integer()
  def kept_count(store), do: {:kept, store} |> usage() |> elem(0)

  @spec keep(kept_key(), Entry.kept() | nil, :waiting | :claimed) :: true
  def keep({store, _key} = key, write, state) do
    if not :ets.member(@kept, key), do: use_more({:kept, store}, 1, 0)
    :ets.insert(@kept, {key, write, state})
  end

  @spec forget(kept_key()) :: true
  def forget({store, _key} = key) do
    if :ets.member(@kept, key), do: use_more({:kept, store}, -1, 0)
    :ets.delete(@kept, key)
  end

  # A node that runs without the process has no copies.
  defp lookup(table, key) do
    if :ets.whereis(table) == :undefined, do: [], else: :ets.lookup(table, key)
  end
end

defmodule Alternera.Proxy.TtlCache do
  @moduledoc """
  The ETS cache under the authentication caches that `Authenticator.init_cache/0`
  creates (`ClientGroups`, `ClientNetworks`, `GrantedClients`,
  `ApiKeySignIn`, `JwtSignIn`): one named table each, rows
  `{key, value, expires_at}` read until `expires_at`
  (`System.monotonic_time(:millisecond)`), and dropped by the write hooks
  that change what they were read from.

  A read can race a drop: a process reads the database, a write commits and
  drops the entry (finding nothing to drop), and the process then stores
  what it read before the write, which would stand for the whole TTL. Each
  table therefore keeps a generation, a row `{#{inspect(__MODULE__)}, n}`
  that every drop bumps before it deletes. `fetch/4` reads the generation
  before it loads, stores, and then reads the generation again: if a drop
  bumped it in between, the row it stored goes again. A drop that bumps
  after that second read deletes after it too, so it removes the row
  itself. Any drop in the table counts, whichever keys it touched: the
  entry is then read again on the next call, which costs one read.

  Every function works without the table, and then caches nothing.
  """

  @generation __MODULE__

  @doc "Creates `table` if it does not exist."
  @spec init(atom()) :: :ok
  def init(table) do
    if :ets.whereis(table) == :undefined do
      :ets.new(table, [:set, :public, :named_table, {:read_concurrency, true}])
    end

    :ok
  rescue
    # Two callers racing to create the table: the loser finds it made.
    ArgumentError -> :ok
  end

  @doc """
  The cached value of `key`, else `load.()`'s: an `{:ok, value}` it returns
  is stored for `ttl_ms` (unless a drop came in while it ran) and returned;
  anything else is returned as it is and not stored.
  """
  @spec fetch(atom(), term(), pos_integer(), (-> {:ok, term()} | term())) ::
          {:ok, term()} | term()
  def fetch(table, key, ttl_ms, load) do
    now = System.monotonic_time(:millisecond)

    case lookup(table, key) do
      [{^key, value, expires_at}] when expires_at > now ->
        {:ok, value}

      _ ->
        generation = generation(table)

        case load.() do
          {:ok, value} = loaded ->
            store(table, generation, {key, value, System.monotonic_time(:millisecond) + ttl_ms})
            loaded

          other ->
            other
        end
    end
  end

  @doc """
  Whether `key` has a row, expired or not: a value `fetch/4` stored once
  and no drop has removed since.
  """
  @spec member?(atom(), term()) :: boolean()
  def member?(table, key), do: lookup(table, key) != []

  @doc """
  The value of `key`'s row, expired or not: what stood when it was last
  read, for a caller whose read just failed. `:none` when a drop removed it
  or nothing was stored.
  """
  @spec last(atom(), term()) :: {:ok, term()} | :none
  def last(table, key) do
    case lookup(table, key) do
      [{^key, value, _expires_at}] -> {:ok, value}
      [] -> :none
    end
  end

  @doc "Drops the entry under `key`."
  @spec delete(atom(), term()) :: :ok
  def delete(table, key), do: drop(table, &:ets.delete(&1, key))

  @doc "Drops the entries matching `pattern`, a match pattern over `{key, value, expires_at}`."
  @spec match_delete(atom(), tuple()) :: :ok
  def match_delete(table, pattern), do: drop(table, &:ets.match_delete(&1, pattern))

  @doc "Drops every entry."
  @spec clear(atom()) :: :ok
  def clear(table), do: drop(table, &:ets.match_delete(&1, {:_, :_, :_}))

  defp lookup(table, key) do
    if :ets.whereis(table) == :undefined, do: [], else: :ets.lookup(table, key)
  end

  defp generation(table) do
    case lookup(table, @generation) do
      [{_, n}] -> n
      [] -> 0
    end
  end

  defp store(table, generation, row) do
    if :ets.whereis(table) != :undefined do
      :ets.insert(table, row)
      if generation(table) != generation, do: :ets.delete_object(table, row)
    end

    :ok
  end

  # Bump first, then delete: see the moduledoc.
  defp drop(table, delete) do
    if :ets.whereis(table) != :undefined do
      :ets.update_counter(table, @generation, 1, {@generation, 0})
      delete.(table)
    end

    :ok
  end
end

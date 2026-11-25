defmodule AlterneraProxy.Plugins.Script.Memo do
  @moduledoc """
  What a Script step's source gives, kept by the SHA-256 of the source:
  its parse (`Script.Reads`' `parse/1`), its analysis (`Reads.analyse/1`)
  and a compile check that passed (`Script.Settings`, `Lua.check/1`).

  A pipeline is prepared on every test run, every preview and every
  cache fill, and each time its Script steps' sources were scanned and
  parsed again, by `Settings.init/1` and again by each hook that reads
  the source (the signature, the pipelines it calls, the stores it
  names): most of a pipeline test run's time for a pipeline of several
  scripts. All of it is pure, so the same source always gives the same
  result. Only per-source work is kept: settings filled per request
  (`Runner.Fill`) share their source with the stored ones and add
  nothing here.

  The table is owned by the application's `Script.Cache` (`create/0` on
  its start; a Cache under another name, a test's, makes none). It holds
  at most 256 entries and 64 MiB:
  past either, it is emptied and refills with what is used next. Without
  the table every call computes.
  """

  @table __MODULE__
  @max_entries 256
  @max_bytes 64 * 1024 * 1024

  @doc false
  @spec create() :: :ok
  def create do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

    :ok
  end

  @doc """
  `fun.()`'s result for `{kind, term}`, kept for the next call when
  `keep?` says so of it (every result by default).
  """
  @spec fetch(atom(), term(), (-> result), (result -> boolean())) :: result when result: term()
  def fetch(kind, term, fun, keep? \\ fn _result -> true end) do
    key = {kind, :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))}

    case lookup(key) do
      {:ok, value} ->
        value

      :none ->
        value = fun.()
        if keep?.(value), do: keep(key, value)
        value
    end
  end

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, value}] -> {:ok, value}
      [] -> :none
    end
  rescue
    # No table: the Cache has not started (a script checked at compile
    # time, a test without it). Not an error: every call computes.
    ArgumentError -> :none
  end

  defp keep(key, value) do
    if full?(), do: :ets.delete_all_objects(@table)
    :ets.insert(@table, {key, value})
  rescue
    ArgumentError -> false
  end

  defp full? do
    case {:ets.info(@table, :size), :ets.info(@table, :memory)} do
      {size, words} when is_integer(size) and is_integer(words) ->
        size >= @max_entries or words * :erlang.system_info(:wordsize) >= @max_bytes

      _no_table ->
        false
    end
  end
end

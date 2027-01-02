defmodule Alternera.KeptReads do
  @moduledoc """
  The rows behind what this node has read into its caches, so that the same
  read can be made again without the database: by a node that starts while the
  database is away, and by a cache that is asked for something it dropped.

  A cache holds what was made of the rows, and that often cannot be written to
  a file: a prepared pipeline has functions in it. So it is the rows that are
  kept, and the code that makes something of them runs again. A cache wraps its
  read:

      KeptReads.read({:tenant_settings}, fn -> load_from_database() end)

  While the function runs, every query that it makes of `Alternera.Repo` is
  kept with its answer under the scope, in place of what the scope held before,
  unless one of them failed: a database that is shutting down answers some of a
  read's queries and not the others. While the database is away the function
  runs all the same, and its queries are answered from what was kept. A query
  that was not made then fails, as every query does without a database.

  A query is known by its SQL and its parameters, in any order. Times among them
  are left out, since a query for what is valid now has another every time.

  Scopes are tuples: a name, then the tenant's id when it is a tenant's, by
  which `forget_other_tenants/1` finds them.

  Nothing is kept while the installation's Database offline mode is off.
  Before the setting has been read at start it counts as on, since the first
  reads are made before it is known. `Alternera.Proxy.NodeSnapshot` writes what
  is held here to disk.
  """

  require Logger

  @table :kept_reads
  @keep {__MODULE__, :keep}
  @scope {__MODULE__, :scope}
  @version {__MODULE__, :version}

  @type scope :: tuple()

  @doc "Creates the table. Called before the supervision tree, whose first children read."
  @spec init() :: :ok
  def init do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
      :persistent_term.put(@version, :atomics.new(1, signed: false))
    end

    :ok
  end

  @doc "Whether reads are kept. Turned off, what was kept is dropped."
  @spec keep(boolean()) :: :ok
  def keep(keep?) when is_boolean(keep?) do
    if keeping?() != keep?, do: :persistent_term.put(@keep, keep?)
    if not keep? and exists?(), do: :ets.delete_all_objects(@table)
    :ok
  end

  # Off in tests until one turns the mode on (`config/test.exs`).
  @at_first Application.compile_env(:alternera, :keep_reads_at_first, true)
  @doc "Whether reads are kept now."
  @spec keeping?() :: boolean()
  def keeping?, do: :persistent_term.get(@keep, @at_first)
  defp exists?, do: :ets.whereis(@table) != :undefined

  @doc """
  `fun.()`, whose queries are kept under `scope`, or answered from there while
  the database is away. One that finds the database gone half-way is run again
  from what was kept. Within another `read/2` it belongs to that one.
  """
  @spec read(scope(), (-> result)) :: result when result: term()
  def read(scope, fun) when is_tuple(scope) do
    cond do
      not keeping?() or not exists?() or Process.get(@scope) != nil -> fun.()
      away?() and kept?(scope) -> replay(scope, fun)
      true -> record(scope, fun)
    end
  end

  # Set while the health check says so, and by a node that starts without it.
  defp away?, do: not Alternera.Repo.waits_for_connection?()

  @doc """
  Has `scope` kept, for what a cache holds from before reads were kept:
  `fun.()` runs when it is not.
  """
  @spec have(scope(), (-> term())) :: :ok
  def have(scope, fun) do
    if keeping?() and not kept?(scope), do: read(scope, fun)
    :ok
  end

  @doc """
  Of the scopes `{kind, tenant_id, …}` keeps those whose last elements are in
  `tails`, as lists: the version in use, and not those before it.
  """
  @spec retain(atom(), String.t(), [[term()]]) :: :ok
  def retain(kind, tenant_id, tails) do
    for scope <- scopes(),
        [^kind, ^tenant_id | [_ | _] = tail] <- [Tuple.to_list(scope)],
        tail not in tails,
        do: drop(scope)

    :ok
  end

  @doc "Whether `scope` has been read."
  @spec kept?(scope()) :: boolean()
  def kept?(scope), do: exists?() and :ets.member(@table, scope)

  defp record(scope, fun) do
    began = System.monotonic_time()
    answers = :ets.new(:kept_answers, [:set, :public])

    try do
      outcome = within({:record, answers}, fun)

      cond do
        not :ets.member(answers, :lost) ->
          with {:ok, _result} <- outcome, do: store(scope, answers, began)
          give(outcome)

        # The database went away meanwhile. One that is only slow is not
        # replaced by what it said before.
        away?() and kept?(scope) ->
          Logger.warning(
            "[KeptReads] the database did not answer for #{inspect(scope)}: " <>
              "answered as it was last read"
          )

          replay(scope, fun)

        true ->
          give(outcome)
      end
    after
      :ets.delete(answers)
    end
  end

  defp replay(scope, fun) do
    [{_scope, kept, _began}] = :ets.lookup(@table, scope)
    {:replay, decode(kept)} |> within(fun) |> give()
  end

  defp within({way, answers}, fun) do
    Process.put(@scope, {way, answers, monitored(self())})
    {:ok, fun.()}
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  after
    Process.delete(@scope)
  end

  defp give({:ok, result}), do: result
  defp give({:raised, kind, reason, stack}), do: :erlang.raise(kind, reason, stack)

  # A read that began before the one that is held may have older rows.
  defp store(scope, answers, began) do
    kept =
      encode(
        for {digest, _exact, answer} <- :ets.tab2list(answers), into: %{}, do: {digest, answer}
      )

    case :ets.lookup(@table, scope) do
      [{_scope, ^kept, _began}] -> :ok
      [{_scope, _kept, later}] when later > began -> :ok
      _older_or_none -> put(scope, kept, began)
    end
  end

  defp put(scope, kept, began) do
    :ets.insert(@table, {scope, kept, began})
    changed()
  end

  defp changed, do: :atomics.add(:persistent_term.get(@version), 1, 1)

  @doc "A number that is another after every change of what is kept."
  @spec version() :: non_neg_integer()
  def version, do: :atomics.get(:persistent_term.get(@version), 1)

  # -- the queries -------------------------------------------------------------

  @doc """
  `run.()`, which asks the database, unless this process is in a `read/2` that
  is answered from what was kept. `key` is called for what names the query. For
  `Alternera.Repo`.
  """
  @spec through((-> term()), (-> answer)) :: answer when answer: term()
  def through(key, run) do
    case keeping?() && way() do
      {:record, answers, _before} -> record_query(answers, key, run)
      {:replay, kept, _before} -> replay_query(kept, key)
      _none -> run.()
    end
  end

  @doc "Whether the queries of this process are answered from what was kept."
  @spec replaying?() :: boolean()
  def replaying?, do: match?({:replay, _kept, _before}, way())

  # A read's relationships may be loaded by tasks of their own.
  defp way, do: Process.get(@scope) || way_of_caller(self(), Process.get(:"$callers", []))

  # Only a task that the read waits for is part of it: one that was started
  # before the read, or that nobody waits for, asks for something else.
  defp way_of_caller(task, [caller | callers]) when node(caller) == node() do
    with {_key, {_way, _answers, before} = way} <- Process.info(caller, {:dictionary, @scope}),
         true <- task in monitored(caller) and task not in before do
      way
    else
      _no_read_or_not_its_task -> way_of_caller(caller, callers)
    end
  end

  defp way_of_caller(_task, _none_or_elsewhere), do: nil

  defp monitored(pid) do
    case Process.info(pid, :monitors) do
      {:monitors, monitors} -> for {:process, monitored} <- monitors, do: monitored
      nil -> []
    end
  end

  defp record_query(answers, key, run) do
    case run.() do
      {:error, _reason} = failed ->
        note(answers, {:lost, true})
        failed

      answer ->
        query = key.()
        keep_answer(answers, digest(query), :erlang.phash2(timeless(query)), answer)
        answer
    end
  rescue
    error ->
      note(answers, {:lost, true})
      reraise error, __STACKTRACE__
  end

  # The table is gone when the read gave its task up.
  defp note(answers, entry) do
    :ets.insert(answers, entry)
  rescue
    ArgumentError -> false
  end

  # Two queries of one read that only the order tells apart have one digest. With
  # different answers, neither is given: no answer is better than the other's.
  defp keep_answer(answers, digest, exact, answer) do
    case held_answer(answers, digest) do
      [{_digest, other, {:ok, kept}}] when other != exact and kept != answer ->
        note(answers, {digest, other, :ambiguous})

      [{_digest, _other, :ambiguous}] ->
        true

      _first_or_again ->
        note(answers, {digest, exact, {:ok, answer}})
    end
  end

  defp held_answer(answers, digest) do
    :ets.lookup(answers, digest)
  rescue
    ArgumentError -> []
  end

  defp replay_query(kept, key) do
    digest = digest(key.())

    case kept do
      %{^digest => {:ok, answer}} ->
        answer

      _not_kept ->
        raise DBConnection.ConnectionError,
              "the database is away, and this was not read while it was there"
    end
  end

  # The columns of a query come in the order of a map's keys, and so do its
  # conditions at times. That order is another in every run of the VM: a query
  # is known by its words and its parameters in any order.
  defp digest({way, prefix, {sql, params}}) do
    words =
      sql
      |> IO.iodata_to_binary()
      |> String.split([" ", ",", "(", ")"], trim: true)
      |> Enum.sort()

    params = params |> Enum.map(&(&1 |> without_time() |> encode())) |> Enum.sort()
    :crypto.hash(:sha256, encode({way, prefix, words, params}))
  end

  defp timeless({way, prefix, {sql, params}}),
    do: {way, prefix, IO.iodata_to_binary(sql), Enum.map(params, &without_time/1)}

  defp without_time(%kind{}) when kind in [DateTime, NaiveDateTime], do: :time
  defp without_time(other), do: other

  # -- to and from a file ------------------------------------------------------

  @doc "All that is kept, as `restore/1` takes it."
  @spec dump() :: [{scope(), binary()}]
  def dump, do: for({scope, kept, _began} <- :ets.tab2list(@table), do: {scope, kept})

  @doc "Takes what `dump/0` gave on an earlier run of this node."
  @spec restore([{scope(), binary()}]) :: :ok
  def restore(dumped) do
    began = System.monotonic_time()
    Enum.each(dumped, fn {scope, kept} -> put(scope, kept, began) end)
  end

  @doc "Drops what is kept of tenants that are not among `ids`."
  @spec forget_other_tenants(MapSet.t(String.t())) :: :ok
  def forget_other_tenants(ids) do
    for scope <- scopes(),
        tuple_size(scope) > 1,
        tenant_id = elem(scope, 1),
        is_binary(tenant_id) and not MapSet.member?(ids, tenant_id),
        do: drop(scope)

    :ok
  end

  defp scopes, do: :ets.select(@table, [{{:"$1", :_, :_}, [], [:"$1"]}])

  defp drop(scope) do
    :ets.delete(@table, scope)
    changed()
  end

  defp encode(term), do: :erlang.term_to_binary(term, [:deterministic, compressed: 1])

  # Not `:safe`: at start the modules that own the atoms may not be loaded. It
  # comes from this node's memory, or from a file sealed with the
  # installation's key.
  defp decode(binary), do: Plug.Crypto.non_executable_binary_to_term(binary)
end

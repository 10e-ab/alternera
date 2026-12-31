defmodule Alternera.Testing.Simulator.Links do
  @moduledoc """
  What a run's requests hand on to later ones: the values a pipeline
  remembered from an answer, for the pipeline of a later request to recall.

  A client creates an order and then reads it. In a run the read must ask for
  the order the run created, not the recorded one. The pipeline of the create
  runs on its answer and remembers the new number under the recorded one
  (`remember/6`); the pipeline of the read recalls it (`recall/5`).

  ## Which copy

  A recorded request is sent as many times as its row's Volume says. Each
  copy has a place: the pass through the window and its number among the
  copies of that request (`"1.2"`: second pass, third copy). A value is
  remembered for the copy that made it and recalled by the same copy of the
  later request, so the third read follows the third order. A read with more
  copies than the order has falls back on the order's first copy of the pass.

  ## Who makes what

  A read waits for the request that makes its value, and for no other, so the
  run must know what a request makes before it is answered. The first time a
  kept row is sent, its pipeline's After runs on the *recorded* answer, as a
  dry run in which `remember` only says what it would remember (`claim/2`,
  `declare/4`, `declared/2`). From then on the row is the maker of those
  names and recorded values, in every copy.

  ## Waiting and skipping

  The sender says which requests with an After are coming, as the loader hands
  them over (`expect/2`), and the connection says when each is over
  (`finish/4`). A `recall/5` that finds no value answers by what became of
  its maker in this copy: still on its way is `:wait`, failed is `:failed`
  (the read is skipped), and no maker at all is `:none` (the read goes out as
  recorded: its order was created before the window). While an earlier
  request of the copy has not said what it makes, the answer is `:wait` too.

  The table is kept on the run's node, which a load node asks, and dropped
  with the run (`drop/1`).

  ## The place a script names

  A script reaches the run with a key that starts with its request's place
  (`place/5`): the run, the copy, the kept row, when it is due and how to
  recall. The place is signed with a secret of this node, which is where the
  pipeline runs and where the key is read (`parse/1`), so a pipeline outside
  the run cannot make one.
  """

  alias Alternera.Testing.Simulator.Counts
  alias Alternera.Testing.Simulator.Registry, as: Runs

  @table :simulator_links
  @poll_ms 25
  # One value, and all of a run's, in bytes of the external term format.
  @max_value_bytes 65_536
  @max_run_bytes 67_108_864
  # A name, and a recorded value, which may be a token.
  @max_name_bytes 256
  @max_recorded_bytes 8_192
  # What the table holds of an entry beside its name and values.
  @entry_bytes 128

  @type copy :: String.t()
  @type recalled :: {:ok, term()} | :failed | :wait | :none
  @type place :: %{
          run_id: String.t(),
          copy: copy(),
          source: String.t() | nil,
          due: integer(),
          mode: String.t(),
          row: String.t(),
          name: String.t()
        }

  @doc "Creates the table; its owner is `Simulator.Registry`."
  @spec create_table() :: :ok
  def create_table do
    if :ets.whereis(@table) == :undefined do
      # Ordered, with the run first in every key: a lookup of one run's
      # entries reads those and no other run's.
      :ets.new(@table, [
        :named_table,
        :ordered_set,
        :public,
        read_concurrency: true,
        write_concurrency: :auto
      ])
    end

    if :persistent_term.get({__MODULE__, :secret}, nil) == nil,
      do: :persistent_term.put({__MODULE__, :secret}, :crypto.strong_rand_bytes(32))

    :ok
  end

  # -- the place ----------------------------------------------------------------

  @doc """
  The place of a request in its run, signed. `mode` is `"run"`, `"nowait"`
  (a recall never waits) or `"declare"` (see the module documentation).
  `row` is the send row's id: two rows may send at the same moment.
  """
  @spec place(String.t(), copy(), String.t() | nil, integer(), String.t(), String.t()) ::
          String.t()
  def place(run_id, copy, source, due, mode, row \\ "") do
    text = Enum.join([run_id, copy, source || "", due, mode, row], "|")
    text <> "|" <> signature(text)
  end

  @doc "The key a script's `remember` and `recall` use: a place, the name and the recorded value."
  @spec key(String.t(), String.t(), term()) :: String.t()
  def key(place, name, recorded), do: Enum.join([place, name, to_string(recorded)], "|")

  @doc """
  A store key taken apart, or `:error` for one whose place this node did not
  sign, or whose name or recorded value is longer than one the run keeps.
  """
  @spec parse(term()) :: {:ok, place(), String.t()} | :error
  def parse(key) when is_binary(key) do
    with [run_id, copy, source, due, mode, row, signature, name, recorded]
         when run_id != "" and name != "" and byte_size(name) <= @max_name_bytes and
                byte_size(recorded) <= @max_recorded_bytes <- String.split(key, "|", parts: 9),
         true <- signed?(Enum.join([run_id, copy, source, due, mode, row], "|"), signature),
         {due, ""} <- Integer.parse(due) do
      source = if source == "", do: nil, else: source

      {:ok,
       %{
         run_id: run_id,
         copy: copy,
         source: source,
         due: due,
         mode: mode,
         row: row,
         name: name
       }, recorded}
    else
      _other -> :error
    end
  end

  def parse(_key), do: :error

  defp signature(text) do
    secret = :persistent_term.get({__MODULE__, :secret})
    :hmac |> :crypto.mac(:sha256, secret, text) |> binary_part(0, 16) |> Base.url_encode64()
  end

  defp signed?(text, signature) do
    :persistent_term.get({__MODULE__, :secret}, nil) != nil and
      Plug.Crypto.secure_compare(signature(text), signature)
  end

  # -- who is coming, and what became of them -------------------------------------

  @doc "Says which requests whose pipeline runs on the answer are coming: `{source, copy, due_us}`."
  @spec expect(String.t(), [{String.t(), copy(), integer()}]) :: :ok
  def expect(run_id, coming) do
    # One that already ended as failed stays ended: from another node the
    # word of its end can come before the word that it is coming.
    :ets.insert(
      @table,
      for(
        {source, copy, due} <- coming,
        not :ets.member(@table, {run_id, :failed, source, copy}),
        do: {{run_id, :pending, source, copy}, due}
      )
    )

    :ok
  rescue
    # The run ended and the table went with the node's registry.
    ArgumentError -> :ok
  end

  @doc "Says that the request is over; one that failed is remembered as such."
  @spec finish(String.t(), copy(), String.t(), boolean()) :: :ok
  def finish(run_id, copy, source, ok?) do
    if not ok?, do: :ets.insert(@table, {{run_id, :failed, source, copy}, true})
    :ets.delete(@table, {run_id, :pending, source, copy})
    :ok
  end

  @doc "Whether the caller is the one to find out what the kept row `source` makes: the first to ask."
  @spec claim(String.t(), String.t()) :: boolean()
  def claim(run_id, source), do: :ets.insert_new(@table, {{run_id, :makes, source}, :asked})

  @doc """
  Says that `source` makes the value of `name` for `recorded`. It counts
  against the run's limit as a value does: a script says it, as often as it
  likes.
  """
  @spec declare(String.t(), String.t(), String.t(), term()) :: :ok | {:error, :store_full}
  def declare(run_id, source, name, recorded) do
    recorded = to_string(recorded)
    key = {run_id, :maker, name, recorded}
    bytes = byte_size(name) + byte_size(recorded) + @entry_bytes

    cond do
      :ets.update_element(@table, key, {2, source}) ->
        :ok

      not reserve(run_id, bytes) ->
        {:error, :store_full}

      # Another connection said it meanwhile.
      not :ets.insert_new(@table, {key, source}) ->
        give_back(run_id, bytes)
        :ok

      true ->
        :ok
    end
  end

  # Takes `bytes` of the run's room, or none of it.
  defp reserve(run_id, bytes) do
    counter = {run_id, :bytes}

    if :ets.update_counter(@table, counter, bytes, {counter, 0}) > @max_run_bytes do
      give_back(run_id, bytes)
      false
    else
      true
    end
  end

  defp give_back(run_id, bytes) do
    counter = {run_id, :bytes}
    :ets.update_counter(@table, counter, -bytes, {counter, 0})
  end

  @doc "Says that all `source` makes has been declared."
  @spec declared(String.t(), String.t()) :: :ok
  def declared(run_id, source) do
    :ets.insert(@table, {{run_id, :makes, source}, :known})
    :ok
  end

  # -- values -------------------------------------------------------------------

  @doc """
  Remembers `value` under `name` and the recorded value, for this copy. A nil
  value says that the request made none, and fails the copies that recall it.
  A value, or a run's values together, over the limit is refused.
  """
  @spec remember(String.t(), copy(), String.t() | nil, String.t(), term(), term()) ::
          :ok | {:error, :store_value_too_large | :store_full}
  def remember(run_id, copy, source, name, recorded, value) do
    recorded = to_string(recorded)
    key = {run_id, :value, copy, name, recorded}
    bytes = :erlang.external_size(value) + byte_size(name) + byte_size(recorded)

    kept = if is_nil(value), do: :failed, else: {:ok, value}

    with :ok <- if(bytes > @max_value_bytes, do: {:error, :store_value_too_large}, else: :ok),
         :ok <- keep(run_id, {key, kept, bytes}) do
      if source, do: declare(run_id, source, name, recorded), else: :ok
    end
  end

  # A value written again takes the room of the new one only: the entry
  # keeps its size. Connections write one value at once, so the entry is
  # replaced only while it has the size that was reckoned with; else the
  # count would drift from what is held.
  defp keep(run_id, {key, kept, bytes} = entry) do
    before =
      case :ets.lookup(@table, key) do
        [{_key, _kept, size}] -> size
        [] -> nil
      end

    added = bytes - (before || 0)

    cond do
      added > 0 and not reserve(run_id, added) ->
        {:error, :store_full}

      replaced?(entry, before) ->
        if added < 0, do: give_back(run_id, -added)
        :ok

      true ->
        if added > 0, do: give_back(run_id, added)
        keep(run_id, {key, kept, bytes})
    end
  end

  defp replaced?(entry, nil), do: :ets.insert_new(@table, entry)

  defp replaced?({key, _kept, _bytes} = entry, before) do
    :ets.select_replace(@table, [{{key, :_, before}, [], [{:const, entry}]}]) == 1
  end

  @doc """
  What the request at `place` recalls for the recorded value. A `:wait` is
  noted for `wait/4`, which the connection calls before it tries again.
  """
  @spec recall_at(place(), term()) :: recalled()
  def recall_at(%{mode: "declare"}, _recorded), do: :none

  def recall_at(%{run_id: run_id, copy: copy, name: name, due: due} = place, recorded) do
    case recall(run_id, copy, name, recorded, due) do
      :wait when place.mode == "nowait" or is_nil(place.source) ->
        note(place, recorded, :none)

      :wait ->
        :ets.insert(@table, {{run_id, :waits, place.source, copy}, {name, recorded, due}})
        :wait

      found ->
        note(place, recorded, found)
    end
  end

  # What a request recalled, until its pipeline has run for the last time:
  # one that waited runs again from its start, and recalls the same again.
  defp note(%{run_id: run_id, row: row, copy: copy, due: due, name: name}, recorded, found) do
    became =
      case found do
        {:ok, _value} -> :recalled
        :failed -> :skipped
        :none -> :fallback
      end

    :ets.insert(@table, {{run_id, :recalled, {row, copy, due}, name, recorded}, became, 0})
    found
  end

  @doc """
  Counts what the request recalled (`{row, copy, due_us}`), by name, for the
  run's result: the value of an earlier request, the recorded one because no
  request made it, or none because that request failed.
  """
  @spec settle(String.t(), {String.t(), copy(), integer()}) :: :ok
  def settle(run_id, request) do
    for [name, recorded, became] <-
          :ets.match(@table, {{run_id, :recalled, request, :"$1", :"$2"}, :"$3", :_}) do
      :ets.delete(@table, {run_id, :recalled, request, name, recorded})
      count(run_id, name, [{became, 1}])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp count(run_id, name, fields) do
    with %{} = head <- Runs.part(run_id, :head),
         do: Counts.add(run_id, Runs.second(head), :link, name, fields)

    :ok
  end

  @doc "What the copy recalls under `name` for the recorded value; `due_us` is the asking request's time."
  @spec recall(String.t(), copy(), String.t(), term(), integer()) :: recalled()
  def recall(run_id, copy, name, recorded, due_us) do
    recorded = to_string(recorded)
    first = first_of_pass(copy)
    maker = maker(run_id, name, recorded)

    with :none <- value(run_id, copy, name, recorded),
         :none <- became(run_id, maker, copy),
         :none <- value(run_id, first, name, recorded),
         :none <- became(run_id, maker, first) do
      if maker == nil and undeclared_earlier?(run_id, copy, due_us), do: :wait, else: :none
    end
  end

  defp value(run_id, copy, name, recorded) do
    case :ets.lookup(@table, {run_id, :value, copy, name, recorded}) do
      [{_key, kept, _bytes}] -> kept
      [] -> :none
    end
  end

  defp maker(run_id, name, recorded) do
    case :ets.lookup(@table, {run_id, :maker, name, recorded}) do
      [{_key, source}] -> source
      [] -> nil
    end
  end

  # What became of the maker's request in this copy, when it left no value.
  defp became(_run_id, nil, _copy), do: :none

  defp became(run_id, maker, copy) do
    cond do
      :ets.member(@table, {run_id, :pending, maker, copy}) -> :wait
      :ets.member(@table, {run_id, :failed, maker, copy}) -> :failed
      true -> :none
    end
  end

  # An earlier request of the copy that has not said what it makes may make
  # this value.
  defp undeclared_earlier?(run_id, copy, due_us) do
    @table
    |> :ets.select([
      {{{run_id, :pending, :"$1", copy}, :"$2"}, [{:<, :"$2", due_us}], [:"$1"]}
    ])
    |> Enum.any?(&(:ets.lookup(@table, {run_id, :makes, &1}) != [{{run_id, :makes, &1}, :known}]))
  end

  defp first_of_pass(copy) do
    case String.split(copy, ".", parts: 2) do
      [pass, _number] -> pass <> ".0"
      _other -> copy
    end
  end

  @doc """
  Waits until the recall that `recall_at/2` noted for the request no longer
  answers `:wait`, at most `max_ms`. `:ok`, or `:timeout`.
  """
  @spec wait(String.t(), String.t(), copy(), non_neg_integer()) :: :ok | :timeout
  def wait(run_id, source, copy, max_ms) do
    case :ets.take(@table, {run_id, :waits, source, copy}) do
      [{_key, {name, recorded, due}}] ->
        started = System.monotonic_time(:microsecond)
        waited = poll(run_id, copy, {name, recorded, due}, div(started, 1000) + max_ms)
        took = Counts.bucket(System.monotonic_time(:microsecond) - started)
        count(run_id, name, [{:waited, 1}, {{:us, took}, 1}])
        waited

      [] ->
        :ok
    end
  end

  defp poll(run_id, copy, {name, recorded, due} = asked, until) do
    cond do
      recall(run_id, copy, name, recorded, due) != :wait ->
        :ok

      System.monotonic_time(:millisecond) >= until ->
        :timeout

      true ->
        Process.sleep(@poll_ms)
        poll(run_id, copy, asked, until)
    end
  end

  # -- the end --------------------------------------------------------------------

  @doc "Forgets a run."
  @spec drop(String.t()) :: :ok
  def drop(run_id) do
    Enum.each(of_run(run_id), &:ets.match_delete(@table, &1))
  rescue
    ArgumentError -> :ok
  end

  @doc "How many entries the run holds on this node."
  @spec held(String.t()) :: non_neg_integer()
  def held(run_id) do
    run_id |> of_run() |> Enum.map(&:ets.select_count(@table, [{&1, [], [true]}])) |> Enum.sum()
  rescue
    ArgumentError -> 0
  end

  # A run's entries, by the sizes of their keys: the run is the first part
  # of each, so the ordered table reads only that run's.
  defp of_run(run_id) do
    [
      {{run_id, :_}, :_},
      {{run_id, :_, :_}, :_},
      {{run_id, :_, :_, :_}, :_},
      # A value, kept with its size, and what a request recalled.
      {{run_id, :_, :_, :_, :_}, :_, :_}
    ]
  end
end

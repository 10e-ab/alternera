defmodule Alternera.Testing.Simulator.Answers do
  @moduledoc """
  The recorded answers a run has in memory, as the doors look them up.

  A run's loader (`Simulator.Loader`) puts the answers of a flow here before
  the flow's request is sent, on every node, and they are dropped a while
  after the last copy of the request is out. The table therefore holds the
  answers of the stretch of the window the run is in, never the window.

  ## Which answer a call gets

  A call belongs to the request the run sent (`source`, the kept row of the
  client's request it stands for), and within its flow it is found by:

    * being the sent request itself: the answer the client got;
    * the number another system gave it, in the simulation's sequence
      header (`1`, `2`, `2.1`), when the recording has a call with that
      number;
    * else its place among the calls to the same method, host and path, in
      the order they arrive. Calls a pipeline makes go one after the other,
      so their order is the recording's. Another system may send two calls
      to one address at the same moment, in either order: such a call is
      still answered by its place, and marked `maybe_mismatched`.

  A call with no recorded call in its place has no answer: it fails, and
  the run counts a miss. The places are counted on the node a call arrives
  at.
  """

  alias Alternera.HeaderUtils
  alias Alternera.Testing.Simulator.Registry, as: Runs

  @table :simulator_answers
  @cluster_timeout_ms 5_000
  # How long the count of a sent request's calls to one place is kept: as
  # long as its trace id is known (`Simulator.Registry`).
  @counter_ms 600_000

  @type answer :: %{
          status: non_neg_integer() | nil,
          headers: map(),
          body: binary() | nil,
          time_us: non_neg_integer() | nil,
          problem: String.t() | nil,
          maybe_mismatched: boolean()
        }

  @doc "Creates the table; its owner is `Simulator.Registry`."
  @spec create_table() :: :ok
  def create_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [
        :named_table,
        :set,
        :public,
        read_concurrency: true,
        write_concurrency: :auto
      ])
    end

    :ok
  end

  @doc """
  The entries of the kept rows `rows` of one run (`Simulator.Kept.answers/2`),
  to be dropped after `until_ms` (monotonic).
  """
  @spec entries(String.t(), [map()], integer()) :: [tuple()]
  def entries(run_id, rows, until_ms) do
    crowded = crowded(rows)

    Enum.flat_map(rows, fn row ->
      answer = %{
        status: row.status_code,
        headers: row.response_headers || %{},
        body: row.response_body,
        time_us: row.response_time_us,
        problem: row.response_problem,
        maybe_mismatched: false
      }

      if row.client do
        [{{run_id, row.root_id, :self}, answer, until_ms}]
      else
        place = {row.method, row.host, row.path}

        by_place =
          {{run_id, row.root_id, {:place, place, row.ordinal}},
           %{answer | maybe_mismatched: MapSet.member?(crowded, {row.root_id, place})}, until_ms}

        if row.position,
          do: [{{run_id, row.root_id, {:number, row.position}}, answer, until_ms}, by_place],
          else: [by_place]
      end
    end)
  end

  # The places of a flow that hold more than one call not made by a pipeline.
  defp crowded(rows) do
    rows
    |> Enum.reject(&(&1.client or &1.by_pipeline))
    |> Enum.frequencies_by(&{&1.root_id, {&1.method, &1.host, &1.path}})
    |> Enum.filter(fn {_place, count} -> count > 1 end)
    |> MapSet.new(fn {place, _count} -> place end)
  end

  @doc "Puts `entries` on every node. `{:error, text}` when a node did not take them."
  @spec put([tuple()]) :: :ok | {:error, String.t()}
  def put([]), do: :ok

  def put(entries) do
    put_here(entries)

    case List.delete(Runs.nodes(), node()) do
      [] ->
        :ok

      nodes ->
        sent_ms = System.monotonic_time(:millisecond)

        results =
          :erpc.multicall(nodes, __MODULE__, :put_from, [entries, sent_ms], @cluster_timeout_ms)

        if Enum.all?(results, &(&1 == {:ok, :ok})),
          do: :ok,
          else: {:error, "a node of the cluster did not take the recorded answers"}
    end
  end

  @doc false
  # Another node's side of `put/1`. A monotonic clock is a node's own, so the
  # times the entries are dropped at are moved from the sender's clock
  # (`sent_ms` on it, now) to this node's.
  def put_from(entries, sent_ms) do
    shift = System.monotonic_time(:millisecond) - sent_ms
    put_here(for {key, answer, until_ms} <- entries, do: {key, answer, until_ms + shift})
  end

  @doc false
  def put_here(entries) do
    :ets.insert(@table, entries)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  The recorded answer of a request of a run: `source` is the kept row its
  flow belongs to, `trace` the sent request's trace, `sent?` whether it is
  the sent request itself. `sequence` is the lower-case name of the header
  another system numbers its calls in, or nil. `:miss` when the recording
  has no call in its place.
  """
  @spec find(String.t(), String.t() | nil, term(), boolean(), map(), String.t() | nil) ::
          {:ok, answer()} | :miss
  def find(_run_id, nil, _trace, _sent?, _request, _sequence), do: :miss

  def find(run_id, source, _trace, true, _request, _sequence),
    do: lookup({run_id, source, :self})

  def find(run_id, source, trace, false, request, sequence) do
    with number when is_binary(number) <- number(request, sequence),
         {:ok, answer} <- lookup({run_id, source, {:number, number}}) do
      {:ok, answer}
    else
      _no_number_or_unknown -> by_place(run_id, source, trace, request)
    end
  end

  defp by_place(run_id, source, trace, request) do
    place = {
      request |> Map.get(:method) |> to_string() |> String.upcase(),
      HeaderUtils.lower_value(to_string(Map.get(request, :host) || "")),
      Map.get(request, :path) || "/"
    }

    counter = {run_id, :arrived, trace, place}
    until = System.monotonic_time(:millisecond) + @counter_ms
    nth = :ets.update_counter(@table, counter, {2, 1}, {counter, 0, until})
    lookup({run_id, source, {:place, place, nth}})
  rescue
    ArgumentError -> :miss
  end

  defp number(_request, nil), do: nil

  defp number(request, sequence) do
    case Map.get(request, :headers) do
      %{^sequence => value} when is_binary(value) and value != "" -> HeaderUtils.trim(value)
      _none -> nil
    end
  end

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, answer, _until}] -> {:ok, answer}
      [] -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @doc """
  Drops, on this node, what the run holds whose time is out at `now_ms`
  (monotonic); `:_` for every run's.
  """
  @spec sweep(String.t() | :_, integer()) :: :ok
  def sweep(run_id, now_ms) do
    :ets.select_delete(@table, [
      {{{run_id, :_, :_}, :_, :"$1"}, [{:<, :"$1", now_ms}], [true]},
      {{{run_id, :arrived, :_, :_}, :_, :"$1"}, [{:<, :"$1", now_ms}], [true]}
    ])

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Drops everything of the run on this node."
  @spec drop(String.t()) :: :ok
  def drop(run_id) do
    :ets.match_delete(@table, {{run_id, :_, :_}, :_, :_})
    :ets.match_delete(@table, {{run_id, :arrived, :_, :_}, :_, :_})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "How many answers the run holds on this node."
  @spec held(String.t()) :: non_neg_integer()
  def held(run_id) do
    :ets.select_count(@table, [{{{run_id, :_, :_}, :_, :_}, [], [true]}])
  rescue
    ArgumentError -> 0
  end
end

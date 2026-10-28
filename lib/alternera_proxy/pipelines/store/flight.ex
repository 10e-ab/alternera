defmodule AlterneraProxy.Pipelines.Store.Flight do
  @moduledoc """
  The single flight of the cache containers (spec 062 R6): when several
  exchanges miss the same entry at once, the first fills it and the
  others wait for its entry instead of running the same steps again.

  `join/4` with a flight key (the entry's full key) and a leader id
  answers:

    * `:lead` — no flight for the key: the caller fills the entry and
      ends the flight with `complete/3` (waiters get the entry) or
      `abandon/2` (waiters run uncached);
    * `{:hit, entry}` — the leader completed while the caller waited;
    * `:go` — the leader abandoned, died or ran out of time: run the
      steps uncached, store nothing (FR-019);
    * `:wait_timeout` — the caller waited `wait_ms` (0: not at all) and
      runs uncached too.

  The fill runs in the leader's own process, in its exchange's frame, so
  it is not a task. A leader id is `{pid, ref}`: one HTTP/2 connection
  process serves many streams, so the `ref` tells its exchanges apart. A
  process never waits on a flight it leads under another ref: it would
  block the stream that must finish it, so it gets `:go` at once. The
  Flight monitors each leader process; a leader that dies ends its
  flights. A flight also ends after `lead_ms` (default: the wait
  bound, #{60_000} ms), so a leader whose exchange ended without
  completing (its connection lives on) does not keep later misses
  waiting. `release/1`, for a stream that ends, drops what a leader id
  leads; its lookup is one ETS read, so a stream that led nothing pays
  nothing more.

  A `PartitionSupervisor` of these servers, partitioned by flight key.
  """

  use GenServer

  require Logger

  @flights AlterneraProxy.Pipelines.Store.Flights
  @leaders :pipeline_store_flight_leaders
  @max_wait_ms 60_000

  @type leader :: {pid(), term()}
  @type answer :: :lead | {:hit, term()} | :go | :wait_timeout

  @doc "The supervisor spec of the flights (a `PartitionSupervisor`)."
  def child_spec_partitioned,
    do: {PartitionSupervisor, child_spec: __MODULE__, name: @flights}

  @doc "Creates the leader index. Called once from `Application.start/2`."
  @spec init_table() :: :ok
  def init_table do
    if :ets.whereis(@leaders) == :undefined do
      :ets.new(@leaders, [:bag, :public, :named_table, write_concurrency: true])
    end

    :ok
  end

  @doc """
  How long a waiter waits: the container's `wait_ms`, at most the time
  left of the request's deadline, and never over #{@max_wait_ms} ms.
  """
  @spec wait_ms(non_neg_integer(), non_neg_integer() | nil) :: non_neg_integer()
  def wait_ms(wait_ms, nil), do: wait_ms |> max(0) |> min(@max_wait_ms)

  def wait_ms(wait_ms, deadline_ms),
    do: wait_ms |> min(deadline_ms) |> max(0) |> min(@max_wait_ms)

  @doc "Joins the flight of `key` as `leader`; see the moduledoc. Option: `lead_ms`."
  @spec join(term(), leader(), non_neg_integer(), keyword()) :: answer()
  def join(key, {pid, _ref} = leader, wait_ms, opts \\ []) when is_pid(pid) do
    lead_ms = Keyword.get(opts, :lead_ms, @max_wait_ms)
    message = {:join, key, leader, wait_ms, lead_ms}

    # The server answers `:lead`, `:go` and a wait of 0 at once; only a
    # real wait parks the call, which then ends after `wait_ms`. A reply
    # that comes later is dropped (the call's alias is gone).
    timeout = if wait_ms <= 0, do: 5_000, else: wait_ms

    case GenServer.call(server(key), message, timeout) do
      :wait -> :wait_timeout
      answer -> answer
    end
  catch
    :exit, {:timeout, _call} ->
      :wait_timeout

    :exit, reason ->
      Logger.error("Pipeline cache: the flight of a key did not answer: #{inspect(reason)}")
      :go
  end

  @doc "Ends the flight `leader` leads for `key`: every waiter gets `{:hit, entry}`."
  @spec complete(term(), leader(), term()) :: :ok
  def complete(key, leader, entry), do: finish(key, leader, {:hit, entry})

  @doc "Ends the flight `leader` leads for `key` without an entry: every waiter gets `:go`."
  @spec abandon(term(), leader()) :: :ok
  def abandon(key, leader), do: finish(key, leader, :go)

  @doc "Abandons every flight `leader` leads (a stream that ended)."
  @spec release(leader()) :: :ok
  def release(leader) do
    if :ets.whereis(@leaders) != :undefined do
      for {_leader, key} <- :ets.lookup(@leaders, leader), do: abandon(key, leader)
    end

    :ok
  end

  @doc false
  # The number of callers waiting on `key` (tests).
  def waiters(key), do: GenServer.call(server(key), {:waiters, key})

  defp finish(key, leader, answer) do
    :ets.delete_object(@leaders, {leader, key})
    GenServer.cast(server(key), {:finish, key, leader, answer})
  end

  defp server(key), do: {:via, PartitionSupervisor, {@flights, key}}

  # ── the server ─────────────────────────────────────────────────────────

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(_opts), do: {:ok, %{flights: %{}, monitors: %{}}}

  @impl true
  def handle_call({:join, key, {pid, _ref} = leader, wait_ms, lead_ms}, from, state) do
    case Map.fetch(state.flights, key) do
      :error ->
        {:reply, :lead, lead(state, key, leader, lead_ms)}

      {:ok, %{leader: {^pid, _other}}} ->
        {:reply, :go, state}

      {:ok, _flight} when wait_ms <= 0 ->
        {:reply, :wait, state}

      {:ok, flight} ->
        {:noreply, put_in(state.flights[key], %{flight | waiters: [from | flight.waiters]})}
    end
  end

  def handle_call({:waiters, key}, _from, state) do
    count =
      case Map.fetch(state.flights, key) do
        {:ok, flight} -> length(flight.waiters)
        :error -> 0
      end

    {:reply, count, state}
  end

  @impl true
  def handle_cast({:finish, key, leader, answer}, state) do
    case Map.fetch(state.flights, key) do
      {:ok, %{leader: ^leader}} -> {:noreply, end_flight(state, key, answer)}
      _other -> {:noreply, state}
    end
  end

  @impl true
  def handle_info({:lead_timeout, key, token}, state) do
    case Map.fetch(state.flights, key) do
      {:ok, %{token: ^token, leader: leader}} ->
        :ets.delete_object(@leaders, {leader, key})
        {:noreply, end_flight(state, key, :go)}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    {keys, monitors} = Map.pop(state.monitors, monitor, [])
    state = %{state | monitors: monitors}

    state =
      Enum.reduce(keys, state, fn key, state ->
        case Map.fetch(state.flights, key) do
          {:ok, %{monitor: ^monitor, leader: leader}} ->
            :ets.delete_object(@leaders, {leader, key})
            end_flight(state, key, :go)

          _other ->
            state
        end
      end)

    {:noreply, state}
  end

  defp lead(state, key, {pid, _ref} = leader, lead_ms) do
    monitor = Process.monitor(pid)
    token = make_ref()
    timer = Process.send_after(self(), {:lead_timeout, key, token}, lead_ms)
    :ets.insert(@leaders, {leader, key})

    flight = %{
      leader: leader,
      monitor: monitor,
      token: token,
      timer: timer,
      waiters: [],
      started_at: System.monotonic_time(:millisecond)
    }

    %{
      state
      | flights: Map.put(state.flights, key, flight),
        monitors: Map.update(state.monitors, monitor, [key], &[key | &1])
    }
  end

  defp end_flight(state, key, answer) do
    {flight, flights} = Map.pop(state.flights, key)
    # The token makes a late timeout harmless; cancelling frees the timer.
    Process.cancel_timer(flight.timer)
    Enum.each(flight.waiters, &GenServer.reply(&1, answer))
    Process.demonitor(flight.monitor, [:flush])
    %{state | flights: flights, monitors: Map.delete(state.monitors, flight.monitor)}
  end
end

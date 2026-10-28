defmodule AlterneraProxy.Plugins.Script.Reaper do
  @moduledoc """
  Kills a Script call process (`Script.Sandbox`) whose caller has gone, or
  that has outlived its deadline, so no script outlives its request.

  The process that asked for a call waits for it and enforces its deadline
  and memory limit itself, but once it is gone (a closed connection) nobody
  is waiting: the call process would run on to the end of a loop that never
  ends. `watch/5` writes the call to the table `Script.ReaperTable` owns, a
  row `{worker, caller, deadline_ms}`, and hands the pair to this one
  long-lived process, which monitors both and kills the call process when
  its caller goes down first. When the call process ends first, the pair is
  forgotten and its row deleted.

  Two backstops keep the guarantee when this process is not keeping up or
  has lost a pair:

    * every second it kills the call processes whose deadline passed more
      than 2 s ago, read from the table, whether it monitors
      them or not. The caller stops its own call at the deadline, so a
      call still there by then has lost its caller and its pair.
    * at start it reads the table and monitors every pair in it again: a
      restart after a crash takes back the calls that were in flight
      instead of forgetting them.

  One process for every call on the node: a call costs it one cast, two
  monitors and one or two `:DOWN` messages, and the caller one table
  insert. It replaces a watchdog process per call, whose spawn and the
  extra hop of the result through it made every Script call wait twice for
  a scheduler on a busy node.

  Without this process (a test that never started the application), the
  pair gets a guard process of its own instead, with the same deadline, so
  the guarantee holds either way.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.Plugins.Script.ReaperTable

  @sweep_ms 1_000
  @grace_ms 2_000

  @doc "How long past its deadline the sweep lets a call run."
  @spec grace_ms() :: pos_integer()
  def grace_ms, do: @grace_ms

  @doc false
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    table = Keyword.get(opts, :table, ReaperTable.table())
    GenServer.start_link(__MODULE__, table, name: name)
  end

  @doc """
  Kills `worker` if `caller` goes down before it, or if it is still running
  #{@grace_ms} ms after `deadline` (monotonic milliseconds). Returns at once.
  """
  @spec watch(pid(), pid(), integer(), GenServer.name(), atom()) :: :ok
  def watch(caller, worker, deadline, reaper \\ __MODULE__, table \\ ReaperTable.table()) do
    case GenServer.whereis(reaper) do
      nil ->
        Logger.warning("Script.Reaper is not running: guarding a Script call on its own")
        _ = spawn(fn -> guard(caller, worker, deadline) end)
        :ok

      pid ->
        record(table, worker, caller, deadline)
        GenServer.cast(pid, {:watch, caller, worker})
    end
  end

  defp record(table, worker, caller, deadline) do
    :ets.insert(table, {worker, caller, deadline})
  rescue
    ArgumentError ->
      Logger.warning(
        "Script.Reaper table #{inspect(table)} is missing: the call is watched until a restart"
      )
  end

  # The same guarantee for one pair, when there is no reaper.
  defp guard(caller, worker, deadline) do
    caller_ref = Process.monitor(caller)
    worker_ref = Process.monitor(worker)
    wait = max(deadline + @grace_ms - System.monotonic_time(:millisecond), 0)

    receive do
      {:DOWN, ^caller_ref, :process, _caller, _reason} -> Process.exit(worker, :kill)
      {:DOWN, ^worker_ref, :process, _worker, _reason} -> :ok
    after
      wait -> kill_overdue(worker)
    end
  end

  @impl true
  def init(table) do
    state = %{table: table, callers: %{}, workers: %{}}
    schedule_sweep()

    # The calls in flight when a previous incarnation went down.
    rows =
      try do
        :ets.tab2list(table)
      rescue
        ArgumentError ->
          Logger.error(
            "Script.Reaper: table #{inspect(table)} is missing; calls in flight are not taken back"
          )

          []
      end

    {:ok,
     Enum.reduce(rows, state, fn {worker, caller, _deadline}, acc ->
       monitor(acc, caller, worker)
     end)}
  end

  @impl true
  # A pair whose processes are gone already gets `:noproc` downs at once
  # and is settled by them like any other.
  def handle_cast({:watch, caller, worker}, state) do
    {:noreply, monitor(state, caller, worker)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case state do
      %{callers: %{^ref => {worker, worker_ref}}} ->
        Process.exit(worker, :kill)
        Process.demonitor(worker_ref, [:flush])
        forget(state.table, worker)

        {:noreply,
         %{
           state
           | callers: Map.delete(state.callers, ref),
             workers: Map.delete(state.workers, worker_ref)
         }}

      %{workers: %{^ref => {worker, caller_ref}}} ->
        Process.demonitor(caller_ref, [:flush])
        forget(state.table, worker)

        {:noreply,
         %{
           state
           | callers: Map.delete(state.callers, caller_ref),
             workers: Map.delete(state.workers, ref)
         }}

      _unknown ->
        {:noreply, state}
    end
  end

  def handle_info(:sweep, state) do
    schedule_sweep()
    limit = System.monotonic_time(:millisecond) - @grace_ms

    overdue =
      try do
        :ets.select(state.table, [{{:"$1", :_, :"$2"}, [{:<, :"$2", limit}], [:"$1"]}])
      rescue
        ArgumentError ->
          Logger.error(
            "Script.Reaper: table #{inspect(state.table)} is missing; no call past its deadline is killed"
          )

          []
      end

    # A monitored one is forgotten by its `:DOWN`; one this process lost is
    # forgotten here.
    for worker <- overdue do
      kill_overdue(worker)
      forget(state.table, worker)
    end

    {:noreply, state}
  end

  def handle_info(message, state) do
    Logger.warning("Script.Reaper: unexpected message #{inspect(message, limit: 5)}")
    {:noreply, state}
  end

  defp monitor(state, caller, worker) do
    caller_ref = Process.monitor(caller)
    worker_ref = Process.monitor(worker)

    %{
      state
      | callers: Map.put(state.callers, caller_ref, {worker, worker_ref}),
        workers: Map.put(state.workers, worker_ref, {worker, caller_ref})
    }
  end

  defp kill_overdue(worker) do
    if Process.alive?(worker) do
      Logger.warning(
        "Script.Reaper killed a Script call #{@grace_ms} ms past its deadline: " <>
          "its caller was no longer stopping it"
      )

      Process.exit(worker, :kill)
    end
  end

  defp forget(table, worker) do
    :ets.delete(table, worker)
  rescue
    ArgumentError ->
      Logger.error(
        "Script.Reaper: table #{inspect(table)} is missing; a call's row was not deleted"
      )

      true
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_ms)
end

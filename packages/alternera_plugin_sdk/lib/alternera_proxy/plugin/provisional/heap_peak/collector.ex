defmodule AlterneraProxy.Plugin.Provisional.HeapPeak.Collector do
  @moduledoc """
  The one process the node's metered steps report their garbage
  collections to (`Plugin.Provisional.HeapPeak`). It owns one trace
  session for as long as it lives and is that session's tracer: putting a
  process under a meter turns the session's `:garbage_collection` trace on
  for that process, and stopping the meter turns it off, each a few
  microseconds. A session per meter cost about 15 ms a step to take down
  (`:trace.session_destroy/1`, measured with 5,300 modules loaded).

  It keeps, per meter, the process watched, the largest size a collection
  reported and a monitor of the meter's owner: a meter whose owner goes is
  dropped and its process's trace turned off. A watched process that goes
  keeps its meter, since the peak of a process killed at its limit is read
  after it died.

  Restarted, it has a new session and no meters: a meter started before
  reads 0, and its process, traced on a session that is gone, sends
  nothing.
  """
  use GenServer

  require Logger

  @gc_events [:gc_minor_start, :gc_minor_end, :gc_major_start, :gc_major_end]
  @gc_sizes [
    :heap_block_size,
    :old_heap_block_size,
    :mbuf_size,
    :bin_vheap_size,
    :bin_old_vheap_size
  ]

  @doc false
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Puts `pid` under the meter `ref` of `owner`, returning once its
  collections are traced.
  """
  @spec watch(reference(), pid(), pid()) :: :ok
  def watch(ref, owner, pid), do: call({:watch, ref, owner, pid}, :ok)

  @doc "Hands the meter `ref` a size of its process, in bytes."
  @spec now(reference(), non_neg_integer()) :: :ok
  def now(ref, bytes), do: call({:now, ref, bytes}, :ok)

  @doc """
  Ends the meter `ref`: the largest size it saw, in bytes, and the process
  it watched; `:none` for a meter that watched nothing.
  """
  @spec stop(reference()) :: {non_neg_integer(), pid()} | :none
  def stop(ref), do: call({:stop, ref}, :none)

  @doc "How many meters are watching a process now."
  @spec watching() :: non_neg_integer()
  def watching, do: call(:watching, 0)

  # A step runs whether its peak is metered or not: without the collector
  # the peak is missing, and the log says why.
  defp call(request, default) do
    GenServer.call(__MODULE__, request)
  catch
    :exit, reason ->
      Logger.warning(
        "HeapPeak.Collector did not answer (#{inspect(reason)}): a step's memory peak is not metered"
      )

      default
  end

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    session = :trace.session_create(__MODULE__, self(), [])
    # `meters`: ref => %{pid, peak, monitor}; `pids`: pid => [ref];
    # `owners`: the owner's monitor => ref.
    {:ok, %{session: session, meters: %{}, pids: %{}, owners: %{}}}
  end

  @impl true
  def handle_call({:watch, ref, owner, pid}, _from, state) do
    monitor = Process.monitor(owner)
    trace(state.session, pid, true)

    {:reply, :ok,
     %{
       state
       | meters: Map.put(state.meters, ref, %{pid: pid, peak: 0, monitor: monitor}),
         pids: Map.update(state.pids, pid, [ref], &[ref | &1]),
         owners: Map.put(state.owners, monitor, ref)
     }}
  end

  def handle_call({:now, ref, bytes}, _from, state) do
    {:reply, :ok, %{state | meters: raise_peak(state.meters, ref, bytes)}}
  end

  def handle_call({:stop, ref}, _from, state) do
    case state.meters do
      %{^ref => %{pid: pid, peak: peak, monitor: monitor}} ->
        Process.demonitor(monitor, [:flush])
        {:reply, {peak, pid}, drop(state, ref)}

      _unknown ->
        {:reply, :none, state}
    end
  end

  def handle_call(:watching, _from, state), do: {:reply, map_size(state.meters), state}

  @impl true
  def handle_info({:trace, pid, event, info}, state) when event in @gc_events do
    case state.pids do
      %{^pid => refs} ->
        bytes = gc_words(info) * :erlang.system_info(:wordsize)
        {:noreply, %{state | meters: Enum.reduce(refs, state.meters, &raise_peak(&2, &1, bytes))}}

      # A collection reported while its meter was being stopped.
      _unwatched ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _owner, _reason}, state) do
    case state.owners do
      %{^monitor => ref} -> {:noreply, drop(state, ref)}
      _unknown -> {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    :trace.session_destroy(state.session)
    :ok
  end

  defp raise_peak(meters, ref, bytes) do
    case meters do
      %{^ref => %{peak: peak} = meter} when bytes > peak ->
        %{meters | ref => %{meter | peak: bytes}}

      _lower_or_unknown ->
        meters
    end
  end

  # The meter forgotten, and its process's trace off when no other meter
  # watches it.
  defp drop(state, ref) do
    {%{pid: pid, monitor: monitor}, meters} = Map.pop!(state.meters, ref)

    pids =
      case List.delete(Map.fetch!(state.pids, pid), ref) do
        [] ->
          trace(state.session, pid, false)
          Map.delete(state.pids, pid)

        refs ->
          Map.put(state.pids, pid, refs)
      end

    %{state | meters: meters, pids: pids, owners: Map.delete(state.owners, monitor)}
  end

  # A process that has exited cannot be traced, and needs no turning off.
  defp trace(session, pid, on?) do
    :trace.process(session, pid, on?, [:garbage_collection])
    :ok
  rescue
    ArgumentError -> :ok
  end

  # What `max_heap_size` with `include_shared_binaries` counts, in words.
  defp gc_words(info),
    do: Enum.reduce(@gc_sizes, 0, fn key, sum -> sum + Keyword.get(info, key, 0) end)
end

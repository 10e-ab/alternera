defmodule AlterneraProxy.PluginWasmFramework.Runtime.Wasmex.Slots do
  @moduledoc """
  The node's limit on guests running at once, one less than wasmex's
  threads.

  wasmex runs every guest on one runtime whose thread count is the
  machine's available parallelism. A guest runs on its thread until the
  next epoch tick (every 10 ms), and the tick is a task on the same
  runtime: when every thread is inside a guest, nothing ticks, so no
  guest yields, and one that loops forever, or was interrupted at its
  deadline and waits for the tick to stop, holds its thread for good. On
  a two-thread node two endless scripts at once stopped every language
  step. A slot is therefore held while a guest may run, and one thread
  always stays free for the tick.

  The slot belongs to the call's worker process and is given back when it
  exits, so a killed worker cannot leak one. The calling process gives it
  back while the guest waits on a host call (the guest is off its thread
  then, and a `pipeline.call` into another language step needs a slot of
  its own) and takes one again before the guest resumes. A call that
  cannot get one before its deadline is a time-out: waiting counts
  against its time.

  The slots are shared fairly between tenants: when one frees, it goes to
  the waiting request whose tenant holds the fewest slots, and among
  equals to the one that waited longest. A lone tenant uses every slot;
  a second one gets the next slot to free, so one tenant's slow modules
  cannot queue every other tenant's steps. No slot is taken back. A call
  that names no tenant (a check on save or upload) counts under `nil`,
  a tenant of its own.

  On a one-thread node the limit is still one, and an endless script can
  hold that thread past its deadline; the application env's
  `:max_running_calls` replaces the computed limit.
  """

  use GenServer

  require Logger

  @doc """
  Starts the limit: `:name` (this module) and `:limit` (`limit/0`), which
  tests set for an instance of their own.
  """
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.get_lazy(opts, :limit, &limit/0), name: name)
  end

  @doc """
  Takes a slot for `owner`, running for `tenant`, waiting until
  `deadline` (monotonic milliseconds). Answers the slot, or `:busy` when
  none came in time.
  """
  @spec acquire(pid(), term(), integer(), GenServer.server()) :: {:ok, reference()} | :busy
  def acquire(owner, tenant, deadline, server \\ __MODULE__) do
    slot = make_ref()
    GenServer.cast(server, {:acquire, slot, owner, tenant, self()})

    receive do
      {^slot, :granted} -> {:ok, slot}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        # The server answers this after any grant it sent, so the flush
        # below finds a grant that crossed the cancel.
        :ok = GenServer.call(server, {:release, slot})

        receive do
          {^slot, :granted} -> :ok
        after
          0 -> :ok
        end

        :busy
    end
  end

  @doc "Gives a slot back, or withdraws a request still waiting."
  @spec release(reference(), GenServer.server()) :: :ok
  def release(slot, server \\ __MODULE__), do: GenServer.cast(server, {:release, slot})

  @doc """
  How many guests may run at once: the application env's
  `:max_running_calls`, else wasmex's thread count less one, and at
  least one.
  """
  @spec limit() :: pos_integer()
  def limit do
    case Application.get_env(:alternera_plugin_wasm_framework, :max_running_calls) do
      limit when is_integer(limit) and limit > 0 -> limit
      _unset -> max(runtime_threads() - 1, 1)
    end
  end

  # What wasmex sizes its runtime by: the processors this process may run
  # on, held to a container's CPU quota.
  defp runtime_threads do
    available =
      case :erlang.system_info(:logical_processors_available) do
        :unknown -> :erlang.system_info(:logical_processors)
        count -> count
      end

    case {available, :erlang.system_info(:cpu_quota)} do
      {:unknown, _quota} -> 1
      {count, :unknown} -> count
      {count, quota} -> min(count, max(trunc(quota), 1))
    end
  end

  @impl GenServer
  def init(limit) do
    if limit == 1 and runtime_threads() == 1 do
      Logger.warning(
        "Language steps run on one processor: a script that loops forever " <>
          "can stop every language step on this node"
      )
    end

    # `owners` and `slots` map each request's owner monitor and slot to
    # the other; `held` is the slots granted, each with its tenant, and
    # `holding` how many each tenant holds. `waiting` keeps each tenant's
    # waiting requests in a tree by arrival number (`seq`), and `pending`
    # each waiting slot's tenant and number, so a grant looks at one
    # request per tenant and a withdrawal finds its own at once.
    {:ok,
     %{
       free: limit,
       held: %{},
       holding: %{},
       waiting: %{},
       pending: %{},
       seq: 0,
       owners: %{},
       slots: %{}
     }}
  end

  @impl GenServer
  def handle_cast({:acquire, slot, owner, tenant, reply_to}, state) do
    monitor = Process.monitor(owner)
    seq = state.seq
    queue = Map.get(state.waiting, tenant, :gb_trees.empty())

    state = %{
      state
      | owners: Map.put(state.owners, monitor, slot),
        slots: Map.put(state.slots, slot, monitor),
        waiting: Map.put(state.waiting, tenant, :gb_trees.insert(seq, {slot, reply_to}, queue)),
        pending: Map.put(state.pending, slot, {tenant, seq}),
        seq: seq + 1
    }

    {:noreply, grant(state)}
  end

  def handle_cast({:release, slot}, state), do: {:noreply, release_slot(state, slot)}

  @impl GenServer
  def handle_call({:release, slot}, _from, state), do: {:reply, :ok, release_slot(state, slot)}

  # What each tenant holds, for a test.
  def handle_call(:holding, _from, state), do: {:reply, state.holding, state}

  @impl GenServer
  def handle_info({:DOWN, monitor, :process, _owner, _reason}, state) do
    case Map.pop(state.owners, monitor) do
      {nil, _owners} ->
        {:noreply, state}

      {slot, owners} ->
        {:noreply, free(%{state | owners: owners, slots: Map.delete(state.slots, slot)}, slot)}
    end
  end

  defp release_slot(state, slot) do
    case Map.pop(state.slots, slot) do
      {nil, _slots} ->
        state

      {monitor, slots} ->
        Process.demonitor(monitor, [:flush])
        free(%{state | slots: slots, owners: Map.delete(state.owners, monitor)}, slot)
    end
  end

  # A granted slot goes to the next waiting request; a request still
  # waiting leaves its tenant's queue.
  defp free(state, slot) do
    # A tenant may be nil: whether the slot was held is the key's presence.
    case Map.fetch(state.held, slot) do
      :error ->
        withdraw(state, slot)

      {:ok, tenant} ->
        held = Map.delete(state.held, slot)

        holding =
          case Map.fetch!(state.holding, tenant) do
            1 -> Map.delete(state.holding, tenant)
            count -> Map.put(state.holding, tenant, count - 1)
          end

        grant(%{state | held: held, holding: holding, free: state.free + 1})
    end
  end

  defp withdraw(state, slot) do
    case Map.pop(state.pending, slot) do
      {nil, _pending} ->
        state

      {{tenant, seq}, pending} ->
        queue = :gb_trees.delete_any(seq, Map.fetch!(state.waiting, tenant))
        %{state | pending: pending, waiting: put_queue(state.waiting, tenant, queue)}
    end
  end

  defp put_queue(waiting, tenant, queue) do
    if :gb_trees.is_empty(queue),
      do: Map.delete(waiting, tenant),
      else: Map.put(waiting, tenant, queue)
  end

  defp grant(%{free: 0} = state), do: state
  defp grant(%{waiting: waiting} = state) when map_size(waiting) == 0, do: state

  # The first waiting request of the tenant holding the fewest slots, the
  # one that came earliest among equals: one look per waiting tenant.
  defp grant(state) do
    {tenant, queue} =
      Enum.min_by(state.waiting, fn {tenant, queue} ->
        {seq, _request} = :gb_trees.smallest(queue)
        {Map.get(state.holding, tenant, 0), seq}
      end)

    {_seq, {slot, reply_to}, queue} = :gb_trees.take_smallest(queue)
    send(reply_to, {slot, :granted})

    grant(%{
      state
      | waiting: put_queue(state.waiting, tenant, queue),
        pending: Map.delete(state.pending, slot),
        held: Map.put(state.held, slot, tenant),
        holding: Map.update(state.holding, tenant, 1, &(&1 + 1)),
        free: state.free - 1
    })
  end
end

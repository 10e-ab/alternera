defmodule Alternera.PluginWasmFramework.Slots do
  @moduledoc """
  The node's limit on guests running at once, shared fairly between
  tenants. How many may run is the configured runtime's
  (`Runtime.max_running/0`): `Runtime.Wasmex` lets one fewer run than its
  threads, so one always stays free for its epoch tick (a guest keeps its
  thread until the tick, and the tick is a task on the same threads: on a
  two-thread node two endless scripts at once stopped every language step);
  `Runtime.Port` lets as many run as the node has processors, since each
  guest is an OS process of its own with its ticker on its own thread.

  A slot is held while a guest may run. Its owner is a process: the
  wasmex worker, or the caller of `Runtime.Port.call/5`; the slot goes
  back when the owner exits, so a killed process cannot leak one. The
  caller gives it back while the guest waits on a host call (the guest is
  off the processor then, and a `pipeline.call` into another language step
  needs a slot of its own) and takes one again before the guest resumes
  (`resume/4`), ahead of its tenant's guests not yet started; a guest of
  a called pipeline takes its first slot that way too
  (`acquire_first/5`). A
  call that cannot get one before its deadline is a time-out: waiting
  counts against its time.

  The slots are shared fairly between tenants: when one frees, it goes to
  the waiting request whose tenant holds the fewest slots, and among
  equals to a resuming guest before a new one, then to the one that
  waited longest. A lone tenant uses every slot;
  a second one gets the next slot to free, so one tenant's slow modules
  cannot queue every other tenant's steps. No slot is taken back. A call
  that names no tenant (a check on save or upload) counts under `nil`,
  a tenant of its own.

  The application env's `:max_running_calls` replaces the runtime's
  number. On a one-thread node wasmex's limit is still one, and an endless
  script can hold that thread past its deadline.
  """

  use GenServer

  require Logger

  alias Alternera.PluginWasmFramework.Runtime

  @doc """
  Starts the limit: `:name` (this module) and `:limit` (`limit/0`), which
  tests set for an instance of their own. Without `:limit` it follows
  `:follow` (`limit/0`) as it changes, checked on each request.
  """
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)

    init =
      case Keyword.fetch(opts, :limit) do
        {:ok, limit} ->
          {limit, nil}

        :error ->
          follow = Keyword.get(opts, :follow, &limit/0)
          {follow.(), follow}
      end

    GenServer.start_link(__MODULE__, init, name: name)
  end

  @doc """
  Takes a slot for `owner`, running for `tenant`, waiting until
  `deadline` (monotonic milliseconds). Answers the slot, or `:busy` when
  none came in time.
  """
  @spec acquire(pid(), term(), integer(), GenServer.server()) :: {:ok, reference()} | :busy
  def acquire(owner, tenant, deadline, server \\ __MODULE__),
    do: wait_for_slot(owner, tenant, deadline, :start, server)

  @doc """
  Takes a slot back for a guest that gave its own up for a host call, as
  `acquire/4` does, ahead of the tenant's guests not yet started: a guest
  half way through holds its store and the request's memory, and under a
  burst it would otherwise wait behind every request that came after it
  at each host call, while those start and hold stores of their own.
  """
  @spec resume(pid(), term(), integer(), GenServer.server()) :: {:ok, reference()} | :busy
  def resume(owner, tenant, deadline, server \\ __MODULE__),
    do: wait_for_slot(owner, tenant, deadline, :resume, server)

  @doc """
  Takes the first slot of a guest: with `resume/4` when it runs in a
  called pipeline (`nested?`, the step's `call_depth` above 0), since the
  request that called it is half way through and its caller waits on it;
  else with `acquire/4`.
  """
  @spec acquire_first(pid(), term(), integer(), boolean(), GenServer.server()) ::
          {:ok, reference()} | :busy
  def acquire_first(owner, tenant, deadline, nested?, server \\ __MODULE__)

  def acquire_first(owner, tenant, deadline, true, server),
    do: resume(owner, tenant, deadline, server)

  def acquire_first(owner, tenant, deadline, false, server),
    do: acquire(owner, tenant, deadline, server)

  defp wait_for_slot(owner, tenant, deadline, kind, server) do
    slot = make_ref()
    GenServer.cast(server, {:acquire, slot, owner, tenant, self(), kind})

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
  `:max_running_calls`, else the configured runtime's
  (`Runtime.max_running/0`), and at least one.
  """
  @spec limit() :: pos_integer()
  def limit do
    case Application.get_env(:alternera_plugin_wasm_framework, :max_running_calls) do
      limit when is_integer(limit) and limit > 0 -> limit
      _unset -> max(Runtime.impl().max_running(), 1)
    end
  end

  @doc """
  The processors this node may run on, held to a container's CPU quota:
  what wasmex sizes its threads by, and what `Runtime.Port` lets run.
  """
  @spec processors() :: pos_integer()
  def processors do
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
  def init({limit, follow}) do
    if limit == 1 and processors() == 1 do
      Logger.warning(
        "Language steps run on one processor: a script that loops forever " <>
          "can stop every language step on this node"
      )
    end

    # `owners` and `slots` map each request's owner monitor and slot to
    # the other; `held` is the slots granted, each with its tenant, and
    # `holding` how many each tenant holds. `waiting` keeps each tenant's
    # waiting requests in a tree by `{0, seq}` for a resuming guest and
    # `{1, seq}` for a new one (`seq` the arrival number), and `pending`
    # each waiting slot's tenant and number, so a grant looks at one
    # request per tenant and a withdrawal finds its own at once.
    {:ok,
     %{
       limit: limit,
       follow: follow,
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
  def handle_cast({:acquire, slot, owner, tenant, reply_to, kind}, state) do
    state = follow_limit(state)
    monitor = Process.monitor(owner)
    # A resuming guest sorts before every guest not yet started.
    seq = {if(kind == :resume, do: 0, else: 1), state.seq}
    queue = Map.get(state.waiting, tenant, :gb_trees.empty())

    state = %{
      state
      | owners: Map.put(state.owners, monitor, slot),
        slots: Map.put(state.slots, slot, monitor),
        waiting: Map.put(state.waiting, tenant, :gb_trees.insert(seq, {slot, reply_to}, queue)),
        pending: Map.put(state.pending, slot, {tenant, seq}),
        seq: state.seq + 1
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

  # A limit the env or the runtime changed (a load profile switches the
  # runtime on a running node) applies from the next request on; slots
  # held past a lower limit run to their end, and none is granted until
  # the count is under it again.
  defp follow_limit(%{follow: nil} = state), do: state

  defp follow_limit(%{limit: limit, follow: follow} = state) do
    case follow.() do
      ^limit -> state
      new -> %{state | limit: new, free: state.free + new - limit}
    end
  end

  defp grant(%{free: free} = state) when free <= 0, do: state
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

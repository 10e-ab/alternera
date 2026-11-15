defmodule AlterneraProxy.PluginHosts.Pool.Manager do
  @moduledoc """
  Starts and tracks the members of one `PluginHosts.Pool`.

  The members run under the pool's `DynamicSupervisor`, `restart:
  :temporary`: the manager, not the supervisor, decides when one starts. It
  starts `min` at boot and starts another whenever fewer than `min` run. A
  member holds a slot, a number from 1 to `max`: its place in the pool's
  `:counters` (its calls in flight, read by `Pool.call/4` with no message),
  its name (`<pool>/<slot>`) and its log file (`host-<slot>.log`). A new
  member takes the lowest free slot, its counter set to 0, so a member that
  died with calls in flight leaves no count behind.

  A `Host` restarts its own OS process; a member that stops is a `Host`
  process that crashed or was stopped, and the manager learns it from its
  monitor. A member that stopped normally (`Host.retire/1`) is replaced at
  once when fewer than `min` run. One that crashed is replaced after a
  backoff that doubles with each crash of the last minute, from 1 s
  to 30 s, so a member that crashes as it starts costs a
  start every 30 s, not a loop.

  ## Idle shrink

  Each member writes the time of its last activity, a call starting or
  ending or its becoming ready, into the pool's `last_use` atomics at its slot (`Host`); a new
  member's slot starts at its start time. Every `min(idle_ms / 4, 30 s)`
  the manager looks at the members beyond `min`: one with nothing in
  flight whose last activity is at least `idle_ms` old is retired
  (`Host.retire/1`: it leaves the registry and `:pg` first, so no call
  picks it, finishes what it took meanwhile, and stops), the longest idle
  first, one at a time; once it is gone the manager looks again at once.
  A ready member is retired only while `min` other members are ready, so
  an idle member is not stopped while the ones that would serve instead
  are still starting; a member that is not ready is retired only when it is
  down or unavailable, never while it starts. A member that crashes while
  it is retired counts as a crash (logged, backoff).

  The sweep does not wait for `Pool.rolling_restart/2`: the restart passes
  over a member that stopped meanwhile.

  ## Start on demand

  With `min: 0` no member starts at boot, and the last one stops once
  idle. A caller that finds no ready member asks `await_ready/2`. It
  waits only when a start is under way or due: no member runs (the
  manager starts one), or one is starting, draining for a restart, or
  being retired (idle), which a waiting caller has replaced on its stop.
  Members that are all down between crashes (`:down`, in their Host's
  backoff) or `:unavailable` (a start that failed the Host's
  `max_failures` times; the member stays and keeps retrying at its
  longest backoff until the idle sweep stops it) are answered at once,
  `{:error, :host_restarting}` or `{:error, :host_unavailable}`: a host in
  an outage fails its calls fast rather than hold each for its whole
  deadline. A caller that waits is answered when a member is ready
  (`:ok`), when every member has become `:unavailable`, or at its own
  deadline (`{:error, :timeout}`). While anyone waits the manager keeps
  at least one member, so one start serves every waiter; a start after a
  crash waits out the crash backoff as any other. The manager
  is in the pool's registry under `{:manager, name}`, so a caller finds it
  by the pool's name.

  ## Growing

  A member whose calls in flight reach the pool's `grow_at` from below
  sends `:busy` (`Host`; once, until it has dropped to half of
  `grow_at`, so a member hovering at the threshold does not send one per
  call). The manager then starts one more member when every ready member
  has at least `grow_at` in flight (read from the pool's `:counters`),
  fewer than `max` run, no member is starting (one that is neither ready,
  unavailable nor being retired: a replacement, a start for a waiting
  caller, a restart's extra member, an earlier growth) and no start is
  waiting out a backoff: one start at a time, so a burst does not start
  `max` members at once. The calls go on to the members that run; none
  waits for the start. The manager looks again whenever a member becomes
  ready, unavailable or stops, and when a retry is due, so load that stays
  above `grow_at` grows the pool step by step without another crossing;
  the sweep looks too. A start that fails waits 1 s before the next try,
  as `fill` does. At `max` it logs a warning, at most once a minute. The
  idle sweep stops the extra members once the load is gone. With `max ==
  min` the pool cannot grow, and its members send no `:busy`.

  ## In a cluster

  The manager joins the `:pg` group `{:host, name}` of the pool's
  `:scope` for as long as it lives (`Cluster.announce/3`), so other nodes
  know this one configures the host even while no member runs, and forward
  to it; a forwarded call waits for a start as a call of this node's own.
  While no member can serve and none is on its way (every one that runs is
  unavailable, or none runs and a start waits out a crash backoff) it is
  also in `{:outage, name}`, and other nodes forward here last.

  The members tell the manager when they become ready, unavailable,
  busy or reload (`Host`), and it keeps the last catalogue a member had:
  `summary/1` and `catalogue/1` answer it while none runs, without
  starting one.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.PluginHosts.{Cluster, Host}

  # How long after a failed start or a crash the manager starts another,
  # doubling with each crash within @crash_window_ms.
  @retry_ms 1_000
  @retry_max_ms 30_000
  @crash_window_ms 60_000
  @sweep_max_ms 30_000
  @full_warning_ms 60_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def child_spec(opts),
    do: %{id: :manager, start: {__MODULE__, :start_link, [opts]}, restart: :permanent}

  @doc "The running members' pids, by slot."
  @spec members(GenServer.server()) :: [pid()]
  def members(manager), do: GenServer.call(manager, :members)

  @doc """
  Starts one more member, beyond `min` but not past `max`: `{:ok, pid}`,
  or `{:error, :full}` when `max` run, or the start's error.
  """
  @spec add(GenServer.server()) :: {:ok, pid()} | {:error, term()}
  def add(manager), do: GenServer.call(manager, :add)

  @doc """
  `%{running, min, max, idle_ms, grow_at, waiting, catalogue, members}`, each
  member `%{slot, pid, idle_ms}` by slot, `idle_ms` the time since its
  last activity; `waiting` the callers waiting for a start, `catalogue`
  the last a member had (nil before any was ready).
  """
  @spec summary(GenServer.server()) :: map()
  def summary(manager), do: GenServer.call(manager, :summary)

  @doc "The last catalogue a member had, or nil before any was ready; starts nothing."
  @spec catalogue(GenServer.server()) :: [map()] | nil
  def catalogue(manager), do: GenServer.call(manager, :catalogue)

  @doc """
  Waits up to `timeout_ms` for a ready member, starting one when none is
  running or starting (see the moduledoc): `:ok`, or `{:error, :timeout |
  :host_restarting | :host_unavailable}`. `:ok` at once when a member is
  ready already.
  """
  @spec await_ready(GenServer.server(), non_neg_integer()) ::
          :ok | {:error, :timeout | :host_restarting | :host_unavailable}
  def await_ready(manager, timeout_ms),
    do: GenServer.call(manager, {:await_ready, timeout_ms}, timeout_ms + 1_000)

  @impl true
  def init(opts) do
    state = %{
      pool_sup: Keyword.fetch!(opts, :pool_sup),
      name: Keyword.fetch!(opts, :name),
      label: Keyword.fetch!(opts, :label),
      min: Keyword.fetch!(opts, :min),
      max: Keyword.fetch!(opts, :max),
      member: Keyword.fetch!(opts, :member),
      counters: Keyword.fetch!(opts, :counters),
      registry: Keyword.fetch!(opts, :registry),
      last_use: Keyword.fetch!(opts, :last_use),
      idle_ms: Keyword.fetch!(opts, :idle_ms),
      grow_at: Keyword.get(opts, :grow_at, 8),
      warned_full_at: nil,
      members: nil,
      slots: %{},
      monitors: %{},
      retry: nil,
      retiring: nil,
      crashes: [],
      # Callers waiting for a ready member: ref => {from, timer, since}.
      waiters: %{},
      # Slots whose member said it is :unavailable, until it is ready.
      unavailable: MapSet.new(),
      scope: Keyword.get(opts, :scope),
      # Whether this pool is in `Cluster`'s `{:outage, name}` group.
      outage: false,
      catalogue: nil
    }

    # The label is the value: what the pool's callers say in their logs.
    {:ok, _owner} = Registry.register(state.registry, {:manager, state.name}, state.label)
    # This node configures the host, whether a member runs or not: other
    # nodes forward to it, and it starts one (`PluginHosts.Cluster`).
    :ok = Cluster.announce(state.scope, state.name, self())

    # With max == min there is never a member to stop.
    if state.max > state.min, do: schedule_sweep(state)

    {:ok, state, {:continue, :start}}
  end

  # The pool's supervisor answers once its init is done, which is after this
  # process's init: so the DynamicSupervisor is looked up here, not there.
  @impl true
  def handle_continue(:start, state) do
    {_id, members, _type, _modules} =
      state.pool_sup
      |> Supervisor.which_children()
      |> List.keyfind(:members, 0)

    {:noreply, %{state | members: members} |> fill(:boot) |> publish_outage()}
  end

  @impl true
  def handle_call(:members, _from, state) do
    pids = state.slots |> Enum.sort() |> Enum.map(fn {_slot, pid} -> pid end)
    {:reply, pids, state}
  end

  def handle_call(:summary, _from, state) do
    now = now()

    members =
      for {slot, pid} <- Enum.sort(state.slots),
          do: %{slot: slot, pid: pid, idle_ms: now - :atomics.get(state.last_use, slot)}

    summary = %{
      running: map_size(state.slots),
      min: state.min,
      max: state.max,
      idle_ms: state.idle_ms,
      grow_at: state.grow_at,
      waiting: map_size(state.waiters),
      catalogue: state.catalogue,
      members: members
    }

    {:reply, summary, state}
  end

  def handle_call(:catalogue, _from, state), do: {:reply, state.catalogue, state}

  def handle_call({:await_ready, timeout_ms}, from, state) do
    case readiness(state) do
      :ready ->
        {:reply, :ok, state}

      {:error, _reason} = error ->
        {:reply, error, state}

      :wait ->
        ref = make_ref()
        timer = Process.send_after(self(), {:waited, ref}, timeout_ms)
        state = %{state | waiters: Map.put(state.waiters, ref, {from, timer, now()})}
        # A retry already due starts the member, after its backoff.
        state = if state.retry, do: state, else: fill(state, :demand)
        {:noreply, publish_outage(state)}
    end
  end

  def handle_call(:add, _from, state) do
    if map_size(state.slots) >= state.max do
      {:reply, {:error, :full}, state}
    else
      case start_member(state, :surge) do
        {:ok, state, pid} -> {:reply, {:ok, pid}, publish_outage(state)}
        {:error, reason} -> {:reply, {:error, reason}, state}
      end
    end
  end

  # Every message may change whether the host is in an outage here.
  @impl true
  def handle_info(message, state) do
    {:noreply, state} = info(message, state)
    {:noreply, publish_outage(state)}
  end

  defp info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _monitors} ->
        {:noreply, state}

      {slot, monitors} ->
        state = %{
          state
          | monitors: monitors,
            slots: Map.delete(state.slots, slot),
            unavailable: MapSet.delete(state.unavailable, slot)
        }

        state =
          cond do
            state.retiring == slot and reason in [:normal, :shutdown] ->
              Logger.info(
                "Plugin host pool #{state.label}: member #{state.label}/#{slot} stopped (idle); " <>
                  "#{map_size(state.slots)} running"
              )

              %{state | retiring: nil} |> fill(:replace) |> shrink()

            # Crashed while it was being retired: a crash all the same.
            state.retiring == slot ->
              crashed(%{state | retiring: nil}, slot, reason)

            reason in [:normal, :shutdown] ->
              fill(state, :replace)

            true ->
              crashed(state, slot, reason)
          end

        # A member that was starting is gone: the others may need one more.
        {:noreply, grow(state)}
    end
  end

  defp info(:retry, state),
    do: {:noreply, %{state | retry: nil} |> fill(:replace) |> grow()}

  # From a member (`Host`); one that has left its slot since is ignored.
  defp info({:member, slot, pid, event}, state) do
    if Map.get(state.slots, slot) == pid,
      do: {:noreply, member_event(state, slot, event)},
      else: {:noreply, state}
  end

  defp info({:waited, ref}, state) do
    case Map.pop(state.waiters, ref) do
      {nil, _waiters} ->
        {:noreply, state}

      {{from, _timer, since}, waiters} ->
        Logger.warning(
          "Plugin host pool #{state.label}: a caller waited #{now() - since} ms for a member " <>
            "to be ready and gave up; #{map_size(state.slots)} running, none ready"
        )

        GenServer.reply(from, {:error, :timeout})
        {:noreply, %{state | waiters: waiters}}
    end
  end

  defp info(:sweep, state) do
    schedule_sweep(state)
    {:noreply, state |> grow() |> shrink()}
  end

  defp member_event(state, slot, {:ready, catalogue}) do
    state = %{
      state
      | catalogue: catalogue,
        unavailable: MapSet.delete(state.unavailable, slot)
    }

    # A member that started is serving: is it enough?
    state |> answer_waiters(:ok) |> grow()
  end

  defp member_event(state, _slot, :busy), do: grow(state)

  defp member_event(state, _slot, {:catalogue, catalogue}), do: %{state | catalogue: catalogue}

  defp member_event(state, slot, :unavailable) do
    state = %{state | unavailable: MapSet.put(state.unavailable, slot)}
    state = grow(state)

    if all_unavailable?(state) and state.waiters != %{} do
      Logger.warning(
        "Plugin host pool #{state.label}: no member could start; " <>
          "#{map_size(state.waiters)} waiting caller(s) told it is unavailable"
      )

      answer_waiters(state, {:error, :host_unavailable})
    else
      state
    end
  end

  defp answer_waiters(state, answer) do
    Enum.each(state.waiters, fn {_ref, {from, timer, _since}} ->
      Process.cancel_timer(timer)
      GenServer.reply(from, answer)
    end)

    %{state | waiters: %{}}
  end

  # Whether a caller with no ready member should wait: only when a start
  # is under way or due (none runs; one starts, drains for a restart, or
  # is being retired, its replacement due on its :DOWN).
  defp readiness(state) do
    cond do
      Registry.lookup(state.registry, {:pool, state.name}) != [] ->
        :ready

      state.slots == %{} ->
        :wait

      true ->
        # The member being retired is on its way out and its slot to a
        # replacement, started on its :DOWN while anyone waits: whatever
        # it answers by now (:draining, :down, or nothing, being gone).
        statuses =
          Enum.map(state.slots, fn
            {slot, _pid} when slot == state.retiring -> :retiring
            {_slot, pid} -> member_status(pid)
          end)

        cond do
          Enum.any?(statuses, &(&1 in [:starting, :draining, :ready, :retiring])) -> :wait
          Enum.all?(statuses, &(&1 == :unavailable)) -> {:error, :host_unavailable}
          true -> {:error, :host_restarting}
        end
    end
  end

  # A member that does not answer is passed over as gone: its :DOWN frees
  # the slot.
  defp member_status(pid) do
    Host.status(pid).status
  catch
    :exit, _reason -> :gone
  end

  # In an outage no member can serve and none is on its way: every one
  # that runs is :unavailable, or none runs and a start waits out the
  # backoff after a crash or a failed start. Other nodes then forward here
  # only when no other node can take the call (`Cluster.nodes/3`). Members
  # down between crashes in their own Host's backoff are not seen here:
  # the Host does not tell the manager of each crash.
  defp publish_outage(state) do
    outage = all_unavailable?(state) or (state.slots == %{} and state.retry != nil)

    if outage != state.outage,
      do: :ok = Cluster.outage(state.scope, state.name, self(), outage)

    %{state | outage: outage}
  end

  defp all_unavailable?(state),
    do: state.slots != %{} and MapSet.size(state.unavailable) == map_size(state.slots)

  # One more member when every ready one has `grow_at` calls in flight,
  # fewer than `max` run, none is starting and no retry is due. A pool
  # whose max is its min cannot grow.
  defp grow(%{retry: nil, max: max, min: min} = state) when max > min do
    ready = Registry.lookup(state.registry, {:pool, state.name})

    if saturated?(ready, state.grow_at) and not starting?(state, length(ready)),
      do: grow_one(state),
      else: state
  end

  defp grow(state), do: state

  defp saturated?(ready, grow_at) do
    ready != [] and
      Enum.all?(ready, fn {_pid, {index, counters, _endpoint}} ->
        :counters.get(counters, index) >= grow_at
      end)
  end

  # A member that is neither ready, unavailable nor being retired is
  # starting (or restarting, or between crashes in its Host's backoff).
  defp starting?(state, ready) do
    retiring = if state.retiring, do: 1, else: 0
    map_size(state.slots) - ready - MapSet.size(state.unavailable) - retiring > 0
  end

  defp grow_one(state) do
    if map_size(state.slots) >= state.max do
      warn_full(state)
    else
      case start_member(state, :grow) do
        {:ok, state, _pid} -> state
        # Logged; tried again after the backoff, as `fill/2` does.
        {:error, _reason} -> schedule_retry(state, @retry_ms)
      end
    end
  end

  defp warn_full(state) do
    now = now()

    if state.warned_full_at == nil or now - state.warned_full_at >= @full_warning_ms do
      Logger.warning(
        "Plugin host pool #{state.label}: every member has #{state.grow_at} or more calls " <>
          "in flight and #{state.max} (max) run; not growing"
      )

      %{state | warned_full_at: now}
    else
      state
    end
  end

  # Retires the longest idle member beyond `min` that has nothing in flight
  # and no activity for `idle_ms`, unless one is being retired already.
  defp shrink(%{retiring: nil} = state) do
    if map_size(state.slots) > state.min do
      now = now()

      ready = state.registry |> Registry.lookup({:pool, state.name}) |> MapSet.new(&elem(&1, 0))

      idle =
        for {slot, pid} <- state.slots,
            :counters.get(state.counters, slot) == 0,
            last = :atomics.get(state.last_use, slot),
            now - last >= state.idle_ms,
            leaves_ready?(ready, pid, state.min),
            do: {last, slot, pid}

      case idle |> Enum.sort() |> Enum.find(&stoppable?(&1, ready)) do
        nil -> state
        {last, slot, pid} -> retire(state, slot, pid, now - last)
      end
    else
      state
    end
  end

  defp shrink(state), do: state

  # A ready member goes only if `min` ready ones stay: an idle member must
  # not leave the pool with none to serve while newer ones still start.
  defp leaves_ready?(ready, pid, min),
    do: not MapSet.member?(ready, pid) or MapSet.size(ready) - 1 >= min

  # A ready member is idle; one that is not is stopped only when it is down
  # or unavailable, never while it starts: a cold start longer than the idle
  # time is not idleness. Asked only of members that are not ready.
  defp stoppable?({_last, _slot, pid}, ready) do
    MapSet.member?(ready, pid) or Host.status(pid).status in [:down, :unavailable]
  catch
    # Gone: its :DOWN frees the slot.
    :exit, _reason -> false
  end

  defp retire(state, slot, pid, idle_ms) do
    Logger.info(
      "Plugin host pool #{state.label}: stopping member #{state.label}/#{slot}, " <>
        "idle for #{div(idle_ms, 1000)} s; #{map_size(state.slots) - 1} will run"
    )

    Host.retire(pid)
    %{state | retiring: slot}
  catch
    # Gone already, or slow to answer with the request still in its mailbox:
    # either way its :DOWN ends the retirement, so none other starts first.
    :exit, reason ->
      Logger.warning(
        "Plugin host pool #{state.label}: member #{state.label}/#{slot} did not answer " <>
          "its retirement: #{inspect(reason)}"
      )

      %{state | retiring: slot}
  end

  defp schedule_sweep(state),
    do: Process.send_after(self(), :sweep, max(min(div(state.idle_ms, 4), @sweep_max_ms), 1))

  # A crash waits out the backoff before the next start; a retry already
  # due keeps its time.
  defp crashed(state, slot, reason) do
    now = System.monotonic_time(:millisecond)
    crashes = [now | Enum.filter(state.crashes, &(&1 > now - @crash_window_ms))]
    delay = min(@retry_ms * Integer.pow(2, length(crashes) - 1), @retry_max_ms)

    Logger.error(
      "Plugin host pool #{state.label}: member #{state.label}/#{slot} stopped: " <>
        "#{inspect(reason)}; #{length(crashes)} crash(es) in the last minute, " <>
        "next start in #{delay} ms"
    )

    schedule_retry(%{state | crashes: crashes}, delay)
  end

  # Starts members until `min` run, or one while callers wait and none
  # runs (`await_ready/2`), or until a start fails (then tries again in
  # @retry_ms).
  defp fill(state, why) do
    running = map_size(state.slots)

    if running < wanted(state) do
      why = if running < state.min, do: why, else: :demand

      case start_member(state, why) do
        {:ok, state, _pid} -> fill(state, why)
        {:error, _reason} -> schedule_retry(state, @retry_ms)
      end
    else
      state
    end
  end

  defp wanted(%{waiters: waiters, min: min}) when waiters == %{}, do: min
  defp wanted(%{min: min}), do: max(min, 1)

  defp start_member(state, why) do
    slot = Enum.find(1..state.max, &(not Map.has_key?(state.slots, &1)))
    :counters.put(state.counters, slot, 0)
    :atomics.put(state.last_use, slot, now())
    spec = Supervisor.child_spec(state.member.(slot, self()), restart: :temporary)

    case DynamicSupervisor.start_child(state.members, spec) do
      {:ok, pid} ->
        ref = Process.monitor(pid)

        Logger.info(
          "Plugin host pool #{state.label}: started member #{state.label}/#{slot} " <>
            "(#{why}); #{map_size(state.slots) + 1} running"
        )

        state = %{
          state
          | slots: Map.put(state.slots, slot, pid),
            monitors: Map.put(state.monitors, ref, slot)
        }

        {:ok, state, pid}

      {:error, reason} ->
        Logger.error(
          "Plugin host pool #{state.label}: starting member #{state.label}/#{slot} failed: " <>
            inspect(reason)
        )

        {:error, reason}
    end
  end

  defp schedule_retry(%{retry: nil} = state, delay),
    do: %{state | retry: Process.send_after(self(), :retry, delay)}

  defp schedule_retry(state, _delay), do: state

  defp now, do: System.monotonic_time(:millisecond)
end

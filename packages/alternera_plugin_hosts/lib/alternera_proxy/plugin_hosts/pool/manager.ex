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
  """

  use GenServer

  require Logger

  alias AlterneraProxy.PluginHosts.Host

  # How long after a failed start or a crash the manager starts another,
  # doubling with each crash within @crash_window_ms.
  @retry_ms 1_000
  @retry_max_ms 30_000
  @crash_window_ms 60_000
  @sweep_max_ms 30_000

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
  `%{running, min, max, idle_ms, members}`, each member `%{slot, pid,
  idle_ms}` by slot, `idle_ms` the time since its last activity.
  """
  @spec summary(GenServer.server()) :: map()
  def summary(manager), do: GenServer.call(manager, :summary)

  @impl true
  def init(opts) do
    state = %{
      pool_sup: Keyword.fetch!(opts, :pool_sup),
      name: Keyword.fetch!(opts, :name),
      min: Keyword.fetch!(opts, :min),
      max: Keyword.fetch!(opts, :max),
      member: Keyword.fetch!(opts, :member),
      counters: Keyword.fetch!(opts, :counters),
      registry: Keyword.fetch!(opts, :registry),
      last_use: Keyword.fetch!(opts, :last_use),
      idle_ms: Keyword.fetch!(opts, :idle_ms),
      members: nil,
      slots: %{},
      monitors: %{},
      retry: nil,
      retiring: nil,
      crashes: []
    }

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

    {:noreply, fill(%{state | members: members}, :boot)}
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
      members: members
    }

    {:reply, summary, state}
  end

  def handle_call(:add, _from, state) do
    if map_size(state.slots) >= state.max do
      {:reply, {:error, :full}, state}
    else
      case start_member(state, :surge) do
        {:ok, state, pid} -> {:reply, {:ok, pid}, state}
        {:error, reason} -> {:reply, {:error, reason}, state}
      end
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _monitors} ->
        {:noreply, state}

      {slot, monitors} ->
        state = %{state | monitors: monitors, slots: Map.delete(state.slots, slot)}

        cond do
          state.retiring == slot and reason in [:normal, :shutdown] ->
            Logger.info(
              "Plugin host pool #{state.name}: member #{state.name}/#{slot} stopped (idle); " <>
                "#{map_size(state.slots)} running"
            )

            {:noreply, %{state | retiring: nil} |> fill(:replace) |> shrink()}

          # Crashed while it was being retired: a crash all the same.
          state.retiring == slot ->
            {:noreply, crashed(%{state | retiring: nil}, slot, reason)}

          reason in [:normal, :shutdown] ->
            {:noreply, fill(state, :replace)}

          true ->
            {:noreply, crashed(state, slot, reason)}
        end
    end
  end

  def handle_info(:retry, state), do: {:noreply, fill(%{state | retry: nil}, :replace)}

  def handle_info(:sweep, state) do
    schedule_sweep(state)
    {:noreply, shrink(state)}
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
      "Plugin host pool #{state.name}: stopping member #{state.name}/#{slot}, " <>
        "idle for #{div(idle_ms, 1000)} s; #{map_size(state.slots) - 1} will run"
    )

    Host.retire(pid)
    %{state | retiring: slot}
  catch
    # Gone already, or slow to answer with the request still in its mailbox:
    # either way its :DOWN ends the retirement, so none other starts first.
    :exit, reason ->
      Logger.warning(
        "Plugin host pool #{state.name}: member #{state.name}/#{slot} did not answer " <>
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
      "Plugin host pool #{state.name}: member #{state.name}/#{slot} stopped: " <>
        "#{inspect(reason)}; #{length(crashes)} crash(es) in the last minute, " <>
        "next start in #{delay} ms"
    )

    schedule_retry(%{state | crashes: crashes}, delay)
  end

  # Starts members until `min` run, or until a start fails (then tries
  # again in @retry_ms).
  defp fill(state, why) do
    if map_size(state.slots) < state.min do
      case start_member(state, why) do
        {:ok, state, _pid} -> fill(state, why)
        {:error, _reason} -> schedule_retry(state, @retry_ms)
      end
    else
      state
    end
  end

  defp start_member(state, why) do
    slot = Enum.find(1..state.max, &(not Map.has_key?(state.slots, &1)))
    :counters.put(state.counters, slot, 0)
    :atomics.put(state.last_use, slot, now())
    spec = Supervisor.child_spec(state.member.(slot), restart: :temporary)

    case DynamicSupervisor.start_child(state.members, spec) do
      {:ok, pid} ->
        ref = Process.monitor(pid)

        Logger.info(
          "Plugin host pool #{state.name}: started member #{state.name}/#{slot} " <>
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
          "Plugin host pool #{state.name}: starting member #{state.name}/#{slot} failed: " <>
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

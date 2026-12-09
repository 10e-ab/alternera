defmodule Alternera.Plugins.Throttle.Server do
  @moduledoc """
  A Throttle container's state on this node (`Plugins.Throttle.Gate`): how
  many calls may start in a window and how many may be out at once.

  Settings, from the container or the step (`Gate.setting_errors/1` checks them):

    * `calls` per `per_ms`: no window of `per_ms` sees more than `calls`
      calls start. The starts of the last `calls` calls are kept, so the
      rule holds for any window, the partner's fixed one included.
    * `max_concurrent`: calls out at once.
    * `max_wait_ms`: how long a call waits for its turn before it is
      refused (`throttled`), also bounded by the step's time left.

  What a call came back with does not change the turns: a partner's
  Retry-After is the Request step's to honour (`Plugins.Request`). A
  refusal says when to try again (`retry_in/2`), the client's Retry-After.

  Calls wait in arrival order. A caller that dies gives its turn back,
  waiting or out (the process is monitored). So does a call that gave up
  waiting for the server's answer (a server too busy to answer within
  the wait and 5 s): its caller cancels its ticket, the waiter is dropped
  and a turn already granted to it is given back, since nobody will use
  it. A process with nothing out,
  nothing waiting and no start inside the window stops after a minute idle.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Alternera.Plugins.Throttle.Gate

  @idle_ms 60_000
  @refusal_log_ms 1_000

  def start_link(key),
    do: GenServer.start_link(__MODULE__, key, name: Gate.via(key))

  @doc """
  Waits for a turn, at most `timeout_ms` or the throttle's `max_wait_ms`,
  whichever ends first. `{:ok, pass}` to give to `release/2`. The turn
  is `owner`'s: its exit gives it back. A refusal says when to try again,
  in milliseconds (`retry_in/2`), or nil when the throttle cannot tell.
  """
  @spec acquire(Gate.guard(), non_neg_integer(), pid()) ::
          {:ok, tuple()} | {:error, String.t(), pos_integer() | nil}
  def acquire(guard, timeout_ms, owner \\ self()) do
    wait_ms = min(timeout_ms, guard.settings.max_wait_ms)
    # The ticket names this call's turn: the grant is passed under it, and
    # a call that gives up cancels it.
    ticket = make_ref()

    case call(guard, {:acquire, guard.settings, owner, wait_ms, ticket}, wait_ms + 5_000) do
      {:gave_up, pid} ->
        GenServer.cast(pid, {:cancel, ticket})
        {:error, "the throttle did not answer", nil}

      result ->
        result
    end
  end

  @doc "Gives a turn back, with what the call came back with; a turn given back already is a no-op."
  @spec release(tuple(), Gate.outcome()) :: :ok
  def release({:throttle, pid, ref}, outcome), do: GenServer.cast(pid, {:release, ref, outcome})

  @doc "What the throttle holds now, for the screens that show it."
  def info(pid) do
    {:ok, GenServer.call(pid, :info)}
  catch
    :exit, _reason -> :gone
  end

  # A process that stopped idle between the lookup and the call is
  # started again, once.
  defp call(guard, message, timeout, retried? \\ false) do
    pid = Gate.whereis({guard.tenant_id, Map.get(guard, :environment_id), guard.name})
    GenServer.call(pid, message, timeout)
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal] and not retried? ->
      call(guard, message, timeout, true)

    # Still there, too busy to answer: the call is cancelled (`acquire/3`).
    :exit, {:timeout, {GenServer, :call, [pid | _rest]}} = reason ->
      Logger.error("[Throttle] #{guard.name} did not answer: #{inspect(reason)}")
      {:gave_up, pid}

    :exit, reason ->
      Logger.error("[Throttle] #{guard.name} did not answer: #{inspect(reason)}")
      {:error, "the throttle did not answer", nil}
  end

  ## Server

  @impl true
  def init({tenant_id, environment_id, name}) do
    {:ok,
     %{
       tenant_id: tenant_id,
       environment_id: environment_id,
       name: name,
       settings: nil,
       starts: :queue.new(),
       out: %{},
       waiting: [],
       timer: nil,
       refused: 0,
       refusal_logged_at: nil
     }, @idle_ms}
  end

  @impl true
  def handle_call({:acquire, settings, pid, wait_ms, ticket}, from, state) do
    now = now()

    waiter = %{
      ticket: ticket,
      from: from,
      pid: pid,
      monitor: Process.monitor(pid),
      deadline: now + wait_ms
    }

    %{state | settings: settings, waiting: state.waiting ++ [waiter]}
    |> serve(now)
    |> reply()
  end

  def handle_call(:info, _from, state) do
    now = now()

    info = %{
      out: map_size(state.out),
      waiting: length(state.waiting),
      started_in_window: started_in_window(state, now),
      settings: state.settings
    }

    reply({:reply, info, state})
  end

  @impl true
  def handle_cast({:release, ref, _outcome}, state) do
    case Map.pop(state.out, ref) do
      {nil, _out} ->
        reply({:noreply, state})

      {monitor, out} ->
        Process.demonitor(monitor, [:flush])
        now = now()

        %{state | out: out}
        |> serve(now)
        |> reply()
    end
  end

  # The caller gave up on its call: a waiter is dropped, and a turn
  # granted under its ticket (the reply went nowhere) is given back.
  def handle_cast({:cancel, ticket}, state) do
    {cancelled, waiting} = Enum.split_with(state.waiting, &(&1.ticket == ticket))
    Enum.each(cancelled, &Process.demonitor(&1.monitor, [:flush]))
    state = %{state | waiting: waiting}

    case cancelled do
      [] -> handle_cast({:release, ticket, :cancelled}, state)
      _waiter -> state |> serve(now()) |> reply()
    end
  end

  @impl true
  def handle_info(:serve, state), do: %{state | timer: nil} |> serve(now()) |> reply()

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    out = for {ref, m} <- state.out, m != monitor, into: %{}, do: {ref, m}
    waiting = Enum.reject(state.waiting, &(&1.monitor == monitor))
    %{state | out: out, waiting: waiting} |> serve(now()) |> reply()
  end

  def handle_info(:timeout, state) do
    if idle?(state, now()), do: {:stop, :normal, state}, else: reply({:noreply, state})
  end

  # ── turns ──────────────────────────────────────────────────────────────

  # Gives turns in arrival order while the window and the cap allow, then
  # refuses the waiters whose time is up, and wakes up when the next turn
  # or deadline comes. Granting first serves a call that may not wait at
  # all (`max_wait_ms: 0`) when a turn is free now.
  defp serve(state, now) do
    state = grant(state, now)
    {expired, waiting} = Enum.split_with(state.waiting, &(&1.deadline <= now))
    state = Enum.reduce(expired, %{state | waiting: waiting}, &refuse(&2, &1, now))
    schedule(state, now)
  end

  defp grant(%{waiting: [waiter | rest]} = state, now) do
    if ready_at(state, now) <= now do
      ref = waiter.ticket
      GenServer.reply(waiter.from, {:ok, {:throttle, self(), ref}})

      state =
        %{
          state
          | waiting: rest,
            out: Map.put(state.out, ref, waiter.monitor),
            starts: started(state, now)
        }

      grant(state, now)
    else
      state
    end
  end

  defp grant(state, _now), do: state

  # When the next call may start: `:infinity` while the cap is full (a
  # release serves again).
  defp ready_at(%{settings: settings} = state, now) do
    capped? =
      is_integer(settings[:max_concurrent]) and map_size(state.out) >= settings.max_concurrent

    window_at =
      case settings[:calls] do
        calls when is_integer(calls) ->
          starts = prune(state.starts, now - settings.per_ms)

          if :queue.len(starts) >= calls,
            do: :queue.get(starts) + settings.per_ms,
            else: now

        _none ->
          now
      end

    if capped?, do: :infinity, else: window_at
  end

  defp started(%{settings: settings, starts: starts}, now) do
    case settings[:calls] do
      calls when is_integer(calls) ->
        starts = prune(starts, now - settings.per_ms) |> then(&:queue.in(now, &1))
        if :queue.len(starts) > calls, do: :queue.drop(starts), else: starts

      _none ->
        starts
    end
  end

  defp prune(starts, since) do
    case :queue.peek(starts) do
      {:value, at} when at <= since -> prune(:queue.drop(starts), since)
      _other -> starts
    end
  end

  defp started_in_window(%{settings: %{per_ms: per_ms}} = state, now) when is_integer(per_ms),
    do: :queue.len(prune(state.starts, now - per_ms))

  defp started_in_window(_state, _now), do: 0

  defp refuse(state, waiter, now) do
    Process.demonitor(waiter.monitor, [:flush])

    reason =
      if is_integer(state.settings[:max_concurrent]) and
           map_size(state.out) >= state.settings.max_concurrent,
         do: "#{state.settings.max_concurrent} calls already out; no turn within the wait",
         else: "no turn within the wait"

    GenServer.reply(waiter.from, {:error, reason, retry_in(state, now)})
    log_refusal(%{state | refused: state.refused + 1}, reason, now)
  end

  # When a refused call may try again: when the oldest start in a full
  # window leaves it, else (calls out at once, no window) in a second, the
  # soonest a turn given back is likely.
  defp retry_in(%{settings: %{calls: calls, per_ms: per_ms}} = state, now)
       when is_integer(calls) do
    starts = prune(state.starts, now - per_ms)

    if :queue.len(starts) >= calls,
      do: max(:queue.get(starts) + per_ms - now, 1),
      else: 1_000
  end

  defp retry_in(_state, _now), do: 1_000

  # A burst refuses many calls at once: one warning a second, with how
  # many were refused since the last.
  defp log_refusal(state, reason, now) do
    if is_nil(state.refusal_logged_at) or now - state.refusal_logged_at >= @refusal_log_ms do
      Logger.warning(
        "[Throttle] #{state.name} (#{where(state)}) refused #{state.refused} call(s): #{reason}"
      )

      :telemetry.execute(
        [:alternera, :pipelines, :throttle, :refused],
        %{count: state.refused},
        %{tenant_id: state.tenant_id, environment_id: state.environment_id, name: state.name}
      )

      %{state | refused: 0, refusal_logged_at: now}
    else
      state
    end
  end

  defp schedule(state, now) do
    if state.timer, do: Process.cancel_timer(state.timer)

    wake_at =
      case state.waiting do
        [] ->
          nil

        waiting ->
          deadline = waiting |> Enum.map(& &1.deadline) |> Enum.min()

          case ready_at(state, now) do
            :infinity -> deadline
            at -> min(at, deadline)
          end
      end

    timer = if wake_at, do: Process.send_after(self(), :serve, max(wake_at - now, 0))
    %{state | timer: timer}
  end

  defp idle?(state, now) do
    state.out == %{} and state.waiting == [] and started_in_window(state, now) == 0
  end

  defp reply(%{} = state), do: reply({:noreply, state})
  defp reply({:noreply, state}), do: {:noreply, state, @idle_ms}
  defp reply({:reply, value, state}), do: {:reply, value, state, @idle_ms}

  defp now, do: System.monotonic_time(:millisecond)

  # Whose state it is, for a log line.
  defp where(%{environment_id: nil} = state), do: "tenant #{state.tenant_id}"

  defp where(state),
    do: "tenant #{state.tenant_id}, environment #{state.environment_id}"
end

defmodule AlterneraProxy.Pipelines.Schedules.Runner do
  @moduledoc """
  Runs one schedule on this node: starts its runs (`Schedules.Run`) in
  tasks, counts them, and writes what they did (`Schedules.State`).

  `Schedules.Coordinator` starts it, gives it new settings in place
  (`update/3`) and stops it (`stop/1`). A stopping runner starts no more
  runs, lets the ones in flight end, writes its state and releases its
  lease. Meanwhile it is registered as `{:stopping, schedule_id}`
  (`stopping?/1`), and the coordinator starts no new runner for the
  schedule until it has gone, which it asks for (`:reconcile`) as it
  ends.

  An update re-arms a cron or interval timer only when the timing
  changed (mode, cron, zone, interval): a save of anything else keeps the
  next run where it was. A retimed interval schedule runs at once and
  then every new `interval_ms`, as a new runner would.

  ## Placement

  A `one_node` schedule (every cron and interval schedule, and a continuous
  one by default) runs only while this node holds its lease
  (`Schedules.Lease`), renewed every `Lease.renew_every_ms/0`. After taking
  a lease another node let expire, the first run waits the schedule's
  `timeout_ms`, so a run that node may still have in flight has ended. A
  runner ending its last runs, stopped or with its node shutting down,
  keeps renewing while they end and releases the lease once they have, so
  after a planned handover the next node takes it free and does not wait. A
  `spread` schedule takes no lease: the coordinator gives each node its
  share of the loops.

  ## Timing

  - cron: a run at each time `Schedules.Timing.next_cron/3` answers;
  - interval: a run when the runner starts holding, then every
    `interval_ms`, start to start;
  - continuous: `loops` runs at once, each followed by the next, after
    `idle_delay_ms` when it was empty.

  A cron or interval run that falls due while one is in flight follows
  `overlap`: `skip` counts it as skipped; `coalesce` starts one run when
  the one in flight ends; `allow` starts it while fewer than
  `max_parallel` are in flight, else skips it.

  After a failed run nothing starts for `backoff_base_ms * 2^(n - 1)`,
  at most `backoff_max_ms`, `n` the failures in a row; a cron or interval
  run due in that time starts when it is over. After
  `notify_after_failures` failures in a row the tenant is notified; the
  next run that is done or empty resolves it.
  """

  use GenServer, restart: :temporary, shutdown: 30_000

  require Logger

  alias AlterneraProxy.Monitoring.SystemNotifications
  alias AlterneraProxy.Pipelines.Schedule
  alias AlterneraProxy.Pipelines.Schedules.Lease
  alias AlterneraProxy.Pipelines.Schedules.Run
  alias AlterneraProxy.Pipelines.Schedules.State
  alias AlterneraProxy.Pipelines.Schedules.Timing

  @registry AlterneraProxy.Pipelines.Schedules.Registry

  @doc "The registry runners register in, by schedule id."
  @spec registry() :: atom()
  def registry, do: @registry

  @doc "This node's runner of `schedule_id`, or nil."
  @spec whereis(String.t()) :: pid() | nil
  def whereis(schedule_id) do
    case Registry.lookup(@registry, schedule_id) do
      [{pid, _value} | _] -> pid
      [] -> nil
    end
  end

  @doc "Whether this node has a runner of `schedule_id` still ending its runs after a stop."
  @spec stopping?(String.t()) :: boolean()
  def stopping?(schedule_id), do: Registry.lookup(@registry, {:stopping, schedule_id}) != []

  @doc "Starts a runner of `schedule` with `loops` (its share, for a spread schedule)."
  @spec start_link({Schedule.t(), pos_integer()}) :: GenServer.on_start()
  def start_link({%Schedule{} = schedule, loops}),
    do: GenServer.start_link(__MODULE__, {schedule, loops})

  @doc "Gives the runner the schedule's new settings and share."
  @spec update(pid(), Schedule.t(), pos_integer()) :: :ok
  def update(pid, %Schedule{} = schedule, loops),
    do: GenServer.cast(pid, {:update, schedule, loops})

  @doc "Stops the runner once its runs in flight end."
  @spec stop(pid()) :: :ok
  def stop(pid), do: GenServer.cast(pid, :stop)

  @doc "The schedule and share the runner runs, for the coordinator's comparison."
  @spec settings(pid()) :: {Schedule.t(), pos_integer()} | nil
  def settings(pid) do
    GenServer.call(pid, :settings, 5_000)
  catch
    :exit, _reason -> nil
  end

  @impl true
  def init({schedule, loops}) do
    Process.flag(:trap_exit, true)
    {:ok, _owner} = Registry.register(@registry, schedule.id, nil)

    state = %{
      schedule: schedule,
      loops: loops,
      holding?: not leased?(schedule),
      stopping?: false,
      in_flight: %{},
      # Continuous loops waiting out their delay before their next run.
      waiting_loops: 0,
      coalesced?: false,
      # A run waits for a block to end (`:retry` is armed).
      retry?: false,
      tick: nil,
      # The pending `:renew` timer of a leased schedule.
      renew: nil,
      blocked_until: nil,
      # Counted on from the stored state, so a restart does not delay the
      # notification. A backoff in progress is not carried over.
      failures_in_row: State.failures_in_row(schedule.id),
      pending: State.empty()
    }

    state = if leased?(schedule), do: renew_now(state), else: state
    Process.send_after(self(), :flush, State.flush_every_ms())

    {:ok, if(state.holding?, do: arm(state), else: state)}
  end

  @impl true
  def handle_call(:settings, _from, state), do: {:reply, {state.schedule, state.loops}, state}

  @impl true
  def handle_cast({:update, schedule, loops}, state) do
    old = state.schedule
    retimed? = timing(old) != timing(schedule)
    state = %{state | schedule: schedule, loops: loops}
    state = if retimed?, do: cancel_tick(state), else: state

    state =
      cond do
        leased?(schedule) and not leased?(old) ->
          %{state | holding?: false} |> cancel_tick() |> renew_now()

        not leased?(schedule) ->
          # Spread: no lease. One this node held is given up; its renewal
          # stops at its next turn (`handle_info(:renew, _)`).
          if leased?(old), do: Lease.release(schedule.id)
          %{state | holding?: true}

        true ->
          state
      end

    {:noreply, if(state.holding?, do: rearm_after_update(state), else: state)}
  end

  def handle_cast(:stop, %{stopping?: true} = state), do: {:noreply, state}

  def handle_cast(:stop, state) do
    Registry.unregister(@registry, state.schedule.id)
    {:ok, _owner} = Registry.register(@registry, {:stopping, state.schedule.id}, nil)
    state = %{state | stopping?: true} |> cancel_tick()
    maybe_finish(state)
  end

  def handle_cast(:run_now, state) do
    if state.holding? and not state.stopping? and
         map_size(state.in_flight) < state.schedule.max_parallel do
      {:noreply, start_run(state)}
    else
      {:noreply, state}
    end
  end

  @impl true
  # A stopping runner that holds the lease keeps renewing it while its last
  # runs end, and `terminate/2` releases it once they have: the next node
  # finds it held, then free, and starts at once. Only a lease that lapses
  # (its node lost) makes the next holder wait `timeout_ms`. A node that
  # shuts down renews the same way in `await_runs/2` (`keep_lease/1`).
  def handle_info(:renew, %{stopping?: true} = state), do: {:noreply, keep_lease(state)}

  # A schedule that takes no lease any more (switched to spread) stops
  # renewing.
  def handle_info(:renew, state) do
    state = %{state | renew: nil}
    if leased?(state.schedule), do: renew(state), else: {:noreply, state}
  end

  def handle_info(:tick, state) do
    state = %{state | tick: nil}

    if state.holding? and not state.stopping? do
      {:noreply, state |> rearm() |> attempt()}
    else
      {:noreply, state}
    end
  end

  # A run that fell due while the schedule was blocked, once the block is over.
  def handle_info(:retry, state) do
    state = %{state | retry?: false}

    if state.holding? and not state.stopping?,
      do: {:noreply, attempt(state)},
      else: {:noreply, state}
  end

  def handle_info(:loop, state) do
    state = %{state | waiting_loops: max(state.waiting_loops - 1, 0)}
    {:noreply, fill_loops(state)}
  end

  def handle_info(:flush, state) do
    Process.send_after(self(), :flush, State.flush_every_ms())
    {:noreply, flush(state)}
  end

  def handle_info({ref, result}, %{in_flight: in_flight} = state)
      when is_map_key(in_flight, ref) do
    Process.demonitor(ref, [:flush])
    finished(state, ref, result)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{in_flight: in_flight} = state)
      when is_map_key(in_flight, ref) do
    Logger.error(
      "[Schedules.Runner] A run of schedule #{state.schedule.id} crashed: #{inspect(reason)}"
    )

    result = %{
      outcome: :failed,
      at: Map.fetch!(in_flight, ref),
      duration_ms: 0,
      error: "the run crashed",
      exchange_id: nil
    }

    finished(state, ref, result)
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    state = await_runs(state, 25_000)
    flush(state)
    if leased?(state.schedule), do: Lease.release(state.schedule.id)

    # Gone from the registry first, so the coordinator's reconcile sees no
    # stopping runner and may start the schedule again here.
    Registry.unregister(@registry, {:stopping, state.schedule.id})

    case Process.whereis(AlterneraProxy.Pipelines.Schedules.Coordinator) do
      nil -> :ok
      coordinator -> send(coordinator, :reconcile)
    end

    :ok
  end

  ## Lease

  # Takes or renews the lease and arms the next renewal.
  defp renew(state) do
    state = %{state | renew: Process.send_after(self(), :renew, Lease.renew_every_ms())}
    %{schedule: schedule} = state

    case Lease.acquire(schedule.id, schedule.tenant_id) do
      # A runner already holding keeps its timer: a lease row released or
      # reset under it answers `:free`, and re-arming would start an
      # interval schedule's run early.
      {:ok, free_or_renewed} when free_or_renewed in [:renewed, :free] ->
        {:noreply, if(state.holding?, do: state, else: arm(%{state | holding?: true}))}

      {:ok, :expired} ->
        # The last holder may still have runs in flight.
        until = now() + schedule.timeout_ms
        {:noreply, arm(%{state | holding?: true, blocked_until: until})}

      held_or_error when held_or_error in [:held, :error] ->
        {:noreply, %{state | holding?: false} |> cancel_tick()}
    end
  end

  # A renewal while the runner ends its last runs, stopped by the
  # coordinator (`handle_info(:renew, _)`) or shutting down with its node
  # (`await_runs/2`): it starts no run whatever the answer, so only whether
  # to go on renewing changes. It keeps a lease it holds (`:renewed`) and
  # takes none: one answered `:free` was released or reset under it, and
  # taking it again would keep the next node out until these runs end.
  defp keep_lease(state) do
    state = %{state | renew: nil}
    if state.holding? and leased?(state.schedule), do: renew_held(state), else: state
  end

  defp renew_held(%{schedule: schedule} = state) do
    case Lease.acquire(schedule.id, schedule.tenant_id) do
      {:ok, :renewed} ->
        %{state | renew: Process.send_after(self(), :renew, Lease.renew_every_ms())}

      {:ok, :free} ->
        # Taken back by `acquire/3`; given up again at once.
        Lease.release(schedule.id)
        lost_lease(state, :released)

      other ->
        lost_lease(state, other)
    end
  end

  defp lost_lease(state, answer) do
    Logger.warning(
      "[Schedules.Runner] Schedule #{state.schedule.id}'s stopping runner could not keep its " <>
        "lease (#{inspect(answer)}) while #{map_size(state.in_flight)} run(s) end"
    )

    %{state | holding?: false}
  end

  # A renewal now, unless one is already armed.
  defp renew_now(%{renew: nil} = state),
    do: %{state | renew: Process.send_after(self(), :renew, 0)}

  defp renew_now(state), do: state

  # After an update: continuous loops fill up to the new share; a cron or
  # interval timer is armed when there is none (a retimed update cancelled
  # it), else left where it was.
  defp rearm_after_update(%{schedule: %{mode: :continuous}} = state), do: fill_loops(state)
  defp rearm_after_update(%{tick: nil} = state), do: arm(state)
  defp rearm_after_update(state), do: state

  defp timing(schedule), do: Map.take(schedule, [:mode, :cron, :timezone, :interval_ms])

  ## Timing

  defp arm(%{stopping?: true} = state), do: state

  defp arm(state) do
    case state.schedule.mode do
      :cron -> arm_cron(state)
      :interval -> arm_tick(state, 0)
      :continuous -> fill_loops(state)
    end
  end

  defp arm_cron(state) do
    with {:ok, expression} <- Timing.parse(state.schedule.cron),
         {:ok, at} <- Timing.next_cron(expression, state.schedule.timezone, DateTime.utc_now()) do
      arm_tick(state, max(DateTime.diff(at, DateTime.utc_now(), :millisecond), 0))
    else
      _none ->
        Logger.warning(
          "[Schedules.Runner] Schedule #{state.schedule.id}'s cron never fires again"
        )

        state
    end
  end

  defp arm_tick(state, in_ms) do
    state = cancel_tick(state)
    %{state | tick: Process.send_after(self(), :tick, in_ms)}
  end

  defp cancel_tick(%{tick: nil} = state), do: state

  defp cancel_tick(%{tick: ref} = state) do
    Process.cancel_timer(ref)
    %{state | tick: nil}
  end

  # A cron or interval run is due: it starts, waits out a block (one retry,
  # however many fall due meanwhile), or follows `overlap`.
  defp attempt(state) do
    cond do
      blocked?(state) and state.retry? ->
        state

      blocked?(state) ->
        Process.send_after(self(), :retry, block_left(state))
        %{state | retry?: true}

      map_size(state.in_flight) == 0 ->
        start_run(state)

      state.schedule.overlap == :coalesce ->
        %{state | coalesced?: true}

      state.schedule.overlap == :allow and
          map_size(state.in_flight) < state.schedule.max_parallel ->
        start_run(state)

      true ->
        %{state | pending: State.add_skipped(state.pending)}
    end
  end

  # The next tick of a cron or interval schedule, armed as this one fires.
  defp rearm(%{schedule: %{mode: :interval, interval_ms: ms}} = state), do: arm_tick(state, ms)
  defp rearm(%{schedule: %{mode: :cron}} = state), do: arm_cron(state)

  # Starts continuous runs until the loops are full.
  defp fill_loops(%{schedule: %{mode: :continuous}} = state) do
    busy = map_size(state.in_flight) + state.waiting_loops

    cond do
      not state.holding? or state.stopping? ->
        state

      busy >= state.loops ->
        state

      blocked?(state) ->
        Process.send_after(self(), :loop, block_left(state))
        fill_loops(%{state | waiting_loops: state.waiting_loops + 1})

      true ->
        state |> start_run() |> fill_loops()
    end
  end

  defp fill_loops(state), do: state

  ## Runs

  defp start_run(state) do
    schedule = state.schedule

    task =
      Task.Supervisor.async_nolink(AlterneraProxy.TaskSupervisor, fn -> Run.run(schedule) end)

    %{
      state
      | in_flight: Map.put(state.in_flight, task.ref, DateTime.utc_now()),
        pending: State.add_started(state.pending)
    }
  end

  defp finished(state, ref, result) do
    state =
      %{state | in_flight: Map.delete(state.in_flight, ref)}
      |> Map.update!(:pending, &State.add_run(&1, result))
      |> count_failures(result.outcome)

    if state.stopping? do
      maybe_finish(state)
    else
      {:noreply, after_run(state, result.outcome)}
    end
  end

  defp after_run(%{schedule: %{mode: :continuous}} = state, outcome) do
    delay =
      cond do
        blocked?(state) -> block_left(state)
        outcome == :empty -> state.schedule.idle_delay_ms
        true -> 0
      end

    if delay > 0 do
      Process.send_after(self(), :loop, delay)
      fill_loops(%{state | waiting_loops: state.waiting_loops + 1})
    else
      fill_loops(state)
    end
  end

  defp after_run(%{coalesced?: true} = state, _outcome) do
    attempt(%{state | coalesced?: false})
  end

  defp after_run(state, _outcome), do: state

  defp count_failures(state, :failed) do
    n = state.failures_in_row + 1
    schedule = state.schedule
    wait = min(schedule.backoff_base_ms * Integer.pow(2, min(n - 1, 30)), schedule.backoff_max_ms)

    if n == schedule.notify_after_failures, do: notify(schedule, n)

    # Monotonic time can be negative: an unset block is no lower bound.
    until = now() + wait
    %{state | failures_in_row: n, blocked_until: max(state.blocked_until || until, until)}
  end

  defp count_failures(state, _done_or_empty) do
    if state.failures_in_row >= state.schedule.notify_after_failures,
      do: resolve(state.schedule)

    %{state | failures_in_row: 0}
  end

  defp blocked?(%{blocked_until: nil}), do: false
  defp blocked?(%{blocked_until: until}), do: until > now()

  # What is left of a block, never below zero: the clock moves on between
  # `blocked?/1` and the timer.
  defp block_left(state), do: max(state.blocked_until - now(), 0)

  ## Stopping

  defp maybe_finish(state) do
    if map_size(state.in_flight) == 0, do: {:stop, :normal, state}, else: {:noreply, state}
  end

  # Waits for the runs in flight to end, at most `ms`.
  defp await_runs(state, ms) do
    deadline = now() + ms

    Enum.reduce_while(Stream.repeatedly(fn -> :wait end), state, fn :wait, acc ->
      left = deadline - now()

      if map_size(acc.in_flight) == 0 or left <= 0 do
        {:halt, acc}
      else
        receive do
          {ref, result} when is_map_key(acc.in_flight, ref) ->
            Process.demonitor(ref, [:flush])
            acc = %{acc | in_flight: Map.delete(acc.in_flight, ref)}
            {:cont, Map.update!(acc, :pending, &State.add_run(&1, result))}

          {:DOWN, ref, :process, _pid, _reason} when is_map_key(acc.in_flight, ref) ->
            {:cont, %{acc | in_flight: Map.delete(acc.in_flight, ref)}}

          # A node shutting down ends its runs here, in `terminate/2`, not
          # as a stopped runner does: the lease is kept here too, or it
          # would lapse under a long poll and the next node would wait out
          # `timeout_ms` (`keep_lease/1`).
          :renew ->
            {:cont, keep_lease(acc)}
        after
          left -> {:halt, acc}
        end
      end
    end)
  end

  ## State and notifications

  defp flush(state) do
    if State.empty?(state.pending) do
      state
    else
      %{schedule: schedule} = state

      case State.flush(schedule.id, schedule.tenant_id, state.pending, state.failures_in_row) do
        :ok -> %{state | pending: State.empty()}
        :error -> state
      end
    end
  end

  defp notify(schedule, failures) do
    SystemNotifications.upsert(
      reference(schedule),
      :warning,
      "Schedule failing",
      "Schedule #{schedule.name} failed #{failures} times in a row.",
      tenant_id: schedule.tenant_id,
      category: :system,
      link: "/pipelines?pipelines_tab=schedules",
      link_text: "View schedules",
      metadata: %{"schedule_id" => schedule.id, "schedule_name" => schedule.name}
    )
  end

  defp resolve(schedule),
    do: SystemNotifications.resolve(reference(schedule), tenant_id: schedule.tenant_id)

  defp reference(schedule), do: "pipeline_schedule_failing:" <> schedule.id

  ## Helpers

  defp leased?(%Schedule{mode: :continuous, placement: :spread}), do: false
  defp leased?(%Schedule{}), do: true

  defp now, do: System.monotonic_time(:millisecond)
end

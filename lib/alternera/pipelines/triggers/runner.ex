defmodule Alternera.Pipelines.Triggers.Runner do
  @moduledoc """
  Runs one trigger in one environment (`Triggers.Unit`) on this node: starts its runs (`Triggers.Run`) in
  tasks, counts them, and writes what they did (`Triggers.State`).

  `Triggers.Coordinator` starts it, gives it new settings in place
  (`update/3`) and stops it (`stop/1`). A stopping runner starts no more
  runs, lets the ones in flight end, writes its state and releases its
  lease. Meanwhile it is registered as `{:stopping, trigger_id}`
  (`stopping?/1`), and the coordinator starts no new runner for the
  trigger until it has gone, which it asks for (`:reconcile`) as it
  ends.

  An update re-arms a cron or interval timer only when the timing
  changed (mode, cron, zone, interval): a save of anything else keeps the
  next run where it was. A retimed interval trigger runs at once and
  then every new `interval_ms`, as a new runner would.

  ## Placement

  A `one_node` trigger (every cron and interval trigger, and a continuous
  one by default) runs only while this node holds its lease
  (`Triggers.Lease`), renewed every `Lease.renew_every_ms/0`. After taking
  a lease another node let expire, the first run waits the trigger's
  `timeout_ms`, so a run that node may still have in flight has ended. A
  runner ending its last runs, stopped or with its node shutting down,
  keeps renewing while they end and releases the lease once they have, so
  after a planned handover the next node takes it free and does not wait. A
  `spread` trigger takes no lease: the coordinator gives each node its
  share of the loops.

  ## Timing

  - cron: a run at each time `Triggers.Timing.next_cron/3` answers;
  - interval: a run when the runner starts holding, then every
    `interval_ms`, start to start;
  - continuous: `loops` runs at once, each followed by the next, after
    `idle_delay_ms` when it was empty, and never sooner than a second
    after an empty run started;
  - message: see below.

  A cron or interval run that falls due while one is in flight follows
  `overlap`: `skip` counts it as skipped; `coalesce` starts one run when
  the one in flight ends; `allow` starts it while fewer than
  `max_parallel` are in flight, else skips it.

  After a failed run nothing starts for `backoff_base_ms * 2^(n - 1)`,
  at most `backoff_max_ms`, `n` the failures in a row; a cron or interval
  run due in that time starts when it is over. After
  `notify_after_failures` failures in a row the tenant is notified; the
  next run that is done or empty resolves it.

  ## Consume

  A source trigger's runner reads the trigger's message source
  (`Triggers.Source`) and runs the pipeline once per message
  (`Triggers.Consumer`), at most `loops` messages in flight on this node.
  The runner holds one poll at a time: a task that opens the source when
  it is not open and receives up to `Consumer.poll_size/2` messages (at
  most the source's `max_batch`), waiting up to its `max_wait_ms`, each
  message held for `Consumer.hold_ms/1`. Unset `batch_size`, a poll asks
  for the free slots and holds a message for `timeout_ms` and 30 000 ms to
  settle it. Set, it asks for `batch_size`, keeps on this node what it
  cannot start at once (`queued`, in the order received) and starts them
  as slots free; each message is then held for `timeout_ms` times
  `ceil(batch_size / max_parallel)`, the runs it may wait through, and the
  30 000 ms. The next poll starts only once nothing is queued. Each
  message runs in a task of its own, which runs the pipeline
  (`MessageRun`), finds the verdict (`Verdict`) and settles the message,
  so a slow settle never holds the runner. A poll that came back empty
  waits `idle_delay_ms` before the next.

  Settles go through the runner's settler (`Triggers.Settler`), which
  sends those that end together in one call. From a source that can
  extend a hold (`Consumer.beats?/2`), messages are received with the
  settler's short hold instead, and the settler keeps it alive until they
  are settled, at most for the hold above.

  A block (backoff, a pause) holds back polls only: a queued message is
  held already, so it runs, as one in flight does. An update that leaves
  fewer slots on this node or a longer `timeout_ms` releases what is
  queued at once: those messages were held for the old slots and timeout.

  A failed open or receive is a consumer failure: counted as a failed run
  is, backed off from the first and notified at `notify_after_failures`;
  the source is closed, once the message runs that settle through it are
  done, and opened again at the next poll, which reads the tenant's
  variables again. A poll that works ends the count and its backoff. A
  message whose run is retried counts towards `notify_after_failures` too,
  but backs off only from there, so one bad message among good ones does
  not slow the queue; a reject leaves the count. An ack ends it, and so
  does an empty poll with nothing in flight once every retried message was
  due back (they left the queue): the notification is resolved and the
  pause lifted, unless failed polls hold them. A message whose settle
  failed counts as retried, an ack included, due back when the hold that
  started at its receipt lapses. A message task that crashes
  leaves its message unsettled; it comes back when its hold lapses.

  A receive whose answer was larger than the source's call reads
  (`response_too_large`, `Consumer.poll/3`) is a failed poll too, and the
  runner halves what it asks for from then on (`poll_limit`, at least 1),
  so the messages that answer held, hidden until their hold lapses, come
  back in polls small enough to read. Each 10 polls that bring messages
  raise the limit by one (an empty poll does not count: those messages are
  hidden while it runs), and it is lifted once it reaches the source's
  `max_batch`. The limit is this runner's: a restart starts without one.

  A consumer takes an expired lease without waiting: a message the last
  holder still had is hidden from this one by the queue.

  A stopping consumer starts no poll, releases at once what is queued and
  what a poll in flight brings back (in a task, as a settle is), lets its
  message runs end and settle, and closes the source; a lease is handed
  over once those runs and releases end, never after the queued messages'
  runs. An update that changes the source, its settings or the proxy
  user closes the source once nothing is in flight or queued and opens it anew; any
  other update takes effect at the next poll. What a node shutting down
  cannot settle in `terminate/2`'s 25 000 ms comes back after its hold.
  """

  use GenServer, restart: :temporary, shutdown: 30_000

  require Logger

  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers.Consumer
  alias Alternera.Pipelines.Triggers.Lease
  alias Alternera.Pipelines.Triggers.Run
  alias Alternera.Pipelines.Triggers.Settler
  alias Alternera.Pipelines.Triggers.State
  alias Alternera.Pipelines.Triggers.Timing
  alias Alternera.Pipelines.Triggers.Unit
  alias Alternera.Pipelines.Triggers.Verdict
  alias Alternera.ScopedEnv
  alias Alternera.Testing.Environment

  @registry Alternera.Pipelines.Triggers.Registry

  # What a source's rounding of a delay to its own unit may add (SQS rounds
  # up to whole seconds).
  @due_slack_ms 1_000

  # How many polls that bring messages raise a lowered poll limit by one.
  @grow_after_polls 10

  # The least time from the start of an empty continuous run to the start
  # of the loop's next one (`after_run/2`).
  @empty_run_floor_ms 1_000

  @doc "The registry runners register in, by unit (`Triggers.Unit`)."
  @spec registry() :: atom()
  def registry, do: @registry

  @doc "This node's runner of `unit` (`Triggers.Unit`), or nil."
  @spec whereis(Unit.t()) :: pid() | nil
  def whereis(unit) do
    case Registry.lookup(@registry, unit) do
      [{pid, _value} | _] -> pid
      [] -> nil
    end
  end

  @doc "Whether this node has a runner of `unit` still ending its runs after a stop."
  @spec stopping?(Unit.t()) :: boolean()
  def stopping?(unit), do: Registry.lookup(@registry, {:stopping, unit}) != []

  @doc """
  Starts a runner of `trigger` with `loops` (its share, for a spread trigger).

  In the test build the runner takes on the `$callers` chain of the process
  that starts it (`Alternera.ScopedEnv.adopt_callers/1`), so a test that
  starts one shares its SQL sandbox and `ScopedEnv` overrides with it, its
  settler and its tasks; everywhere else the chain is empty and nothing is
  adopted.
  """
  @spec start_link({Trigger.t(), pos_integer()}) :: GenServer.on_start()
  def start_link({%Trigger{} = trigger, loops}),
    do: GenServer.start_link(__MODULE__, {trigger, loops, ScopedEnv.caller_chain()})

  @doc "Gives the runner the trigger's new settings and share."
  @spec update(pid(), Trigger.t(), pos_integer()) :: :ok
  def update(pid, %Trigger{} = trigger, loops),
    do: GenServer.cast(pid, {:update, trigger, loops})

  @doc "Stops the runner once its runs in flight end."
  @spec stop(pid()) :: :ok
  def stop(pid), do: GenServer.cast(pid, :stop)

  @doc "The trigger and share the runner runs, for the coordinator's comparison."
  @spec settings(pid()) :: {Trigger.t(), pos_integer()} | nil
  def settings(pid) do
    GenServer.call(pid, :settings, 5_000)
  catch
    :exit, _reason -> nil
  end

  @impl true
  def init({trigger, loops, callers}) do
    ScopedEnv.adopt_callers(callers)
    Process.flag(:trap_exit, true)
    {:ok, _owner} = Registry.register(@registry, Unit.of(trigger), nil)
    {failures_in_row, message_failures_in_row} = State.in_row(Unit.of(trigger))

    state = %{
      trigger: trigger,
      loops: loops,
      holding?: not leased?(trigger),
      stopping?: false,
      in_flight: %{},
      # Continuous loops waiting out their delay before their next run.
      waiting_loops: 0,
      coalesced?: false,
      # A run waits for a block to end (`:retry` is armed).
      retry?: false,
      tick: nil,
      # The pending `:renew` timer of a leased trigger.
      renew: nil,
      blocked_until: nil,
      # Counted on from the stored state, so a restart does not delay the
      # notification. A backoff of failed runs in progress is not carried
      # over; a consumer's pause is (`resume_pause/1`).
      failures_in_row: failures_in_row,
      # The last run found the pipeline unserved and said so
      # (`note_served/2`): the next ones like it are not logged again.
      unserved_logged?: false,
      pending: State.empty(),
      # The counts in a row last written, so a change alone is written too
      # (nil: none yet, so a runner that starts paused says so).
      written_in_row: nil,
      # Source mode: the open source, the poll task in flight, the message
      # tasks (ref => started at), the retried runs in a row, the timer of
      # the next poll, and whether the source is to be opened anew.
      source: nil,
      poll: nil,
      messages: %{},
      # Received messages not started yet, in the order received.
      queued: :queue.new(),
      # Counted on from the stored state too, so a restart neither forgets a
      # pause it would resolve on the next ack nor shows a consumer healthy.
      message_failures_in_row: message_failures_in_row,
      poll_timer: nil,
      reopen?: false,
      # When the last retried message is due back (monotonic ms), or nil.
      retries_due_at: nil,
      # Releases of what a poll brought back after the runner stopped
      # (ref => how many messages).
      releasing: %{},
      # The most a poll asks for after an answer too large to read (nil:
      # no limit), how many the poll in flight asked for, and the polls
      # that worked since the limit last changed.
      poll_limit: nil,
      poll_asked: nil,
      polls_at_limit: 0,
      # The settler that batches settles and keeps holds alive
      # (`Triggers.Settler`), started with the first poll.
      settler: nil
    }

    state = if leased?(trigger), do: renew_now(state), else: state
    state = resume_pause(state)
    Process.send_after(self(), :flush, State.flush_every_ms())

    {:ok, if(state.holding?, do: arm(state), else: state)}
  end

  @impl true
  def handle_call(:settings, _from, state), do: {:reply, {state.trigger, state.loops}, state}

  @impl true
  def handle_cast({:update, trigger, loops}, state) do
    old = state.trigger
    retimed? = timing(old) != timing(trigger)
    outruns_hold? = loops < state.loops or trigger.timeout_ms > old.timeout_ms
    state = %{state | trigger: trigger, loops: loops}

    # Queued messages were held for the slots and timeout of the poll that
    # brought them: fewer slots or longer runs would let them wait past
    # that hold, so they go back to the queue at once.
    state = if outruns_hold?, do: release_queued(state), else: state
    state = mark_reopen(state, old)
    state = if retimed?, do: cancel_tick(state), else: state

    state =
      cond do
        leased?(trigger) and not leased?(old) ->
          %{state | holding?: false} |> cancel_tick() |> renew_now()

        not leased?(trigger) ->
          # Spread: no lease. One this node held is given up; its renewal
          # stops at its next turn (`handle_info(:renew, _)`).
          if leased?(old), do: Lease.release(Unit.of(trigger))
          %{state | holding?: true}

        true ->
          state
      end

    {:noreply, if(state.holding?, do: rearm_after_update(state), else: state)}
  end

  def handle_cast(:stop, %{stopping?: true} = state), do: {:noreply, state}

  def handle_cast(:stop, state) do
    Registry.unregister(@registry, Unit.of(state.trigger))
    {:ok, _owner} = Registry.register(@registry, {:stopping, Unit.of(state.trigger)}, nil)
    state = %{state | stopping?: true} |> cancel_tick() |> release_queued()
    maybe_finish(state)
  end

  # A consumer runs when a message arrives (`Triggers.run_now/1` says so).
  def handle_cast(:run_now, %{trigger: %{mode: :source}} = state), do: {:noreply, state}

  def handle_cast(:run_now, state) do
    if state.holding? and not state.stopping? and
         map_size(state.in_flight) < state.trigger.max_parallel do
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

  # A trigger that takes no lease any more (switched to spread) stops
  # renewing.
  def handle_info(:renew, state) do
    state = %{state | renew: nil}
    if leased?(state.trigger), do: renew(state), else: {:noreply, state}
  end

  def handle_info(:tick, state) do
    state = %{state | tick: nil}

    if state.holding? and not state.stopping? do
      {:noreply, state |> rearm() |> attempt()}
    else
      {:noreply, state}
    end
  end

  # A run that fell due while the trigger was blocked, once the block is over.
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

  def handle_info({:poll, token}, %{poll_timer: {_timer, token, _why}} = state),
    do: {:noreply, fill_consume(%{state | poll_timer: nil})}

  # A poll timer cancelled or replaced after it fired.
  def handle_info({:poll, _stale}, state), do: {:noreply, state}

  def handle_info({ref, result}, %{poll: ref} = state) do
    Process.demonitor(ref, [:flush])
    polled(%{state | poll: nil}, result)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{poll: ref} = state) do
    Logger.error(
      "[Triggers.Runner] Trigger #{label(state.trigger)}'s poll crashed: #{inspect(reason)}"
    )

    polled(%{state | poll: nil}, {:poll_failed, state.source, "the poll crashed"})
  end

  # A release ended: `Source.settle/2` logged what it could not give back,
  # which comes back when its hold lapses.
  def handle_info({ref, answers}, %{releasing: releasing} = state)
      when is_map_key(releasing, ref) do
    Process.demonitor(ref, [:flush])
    maybe_finish(released(state, ref, answers))
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{releasing: releasing} = state)
      when is_map_key(releasing, ref) do
    Logger.error(
      "[Triggers.Runner] A release of trigger #{label(state.trigger)}'s messages crashed: " <>
        inspect(reason)
    )

    maybe_finish(released(state, ref, :crashed))
  end

  def handle_info({ref, result}, %{messages: messages} = state)
      when is_map_key(messages, ref) do
    Process.demonitor(ref, [:flush])
    message_done(state, ref, result)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{messages: messages} = state)
      when is_map_key(messages, ref) do
    Logger.error(
      "[Triggers.Runner] A message run of trigger #{label(state.trigger)} crashed: " <>
        inspect(reason)
    )

    entry = Map.fetch!(messages, ref)
    # Its hold is left to lapse: no one will settle it.
    if state.settler, do: Settler.forget(state.settler, [entry.handle])
    message_done(state, ref, crashed(entry))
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
      "[Triggers.Runner] A run of trigger #{label(state.trigger)} crashed: #{inspect(reason)}"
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

  # An extend of a held message failed (`Triggers.Settler`).
  def handle_info({:settler_failed, text}, state) do
    {:noreply,
     %{state | pending: State.add_consumer_error(state.pending, text, DateTime.utc_now())}}
  end

  # The settler crashed and its holds with it: another starts at once and
  # is handed the messages this runner still has, and a settle waiting for
  # it finds it under the same name (`Settler.settle_all/3`).
  def handle_info({:EXIT, pid, reason}, %{settler: pid} = state) do
    Logger.error(
      "[Triggers.Runner] Trigger #{label(state.trigger)}'s settler crashed: #{inspect(reason)}"
    )

    state = ensure_settler(%{state | settler: nil})
    hold_again(state)
    {:noreply, state}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    state = state |> release_queued() |> await_runs(25_000)
    Consumer.close(state.source, reason)
    flush(state)
    State.leave(Unit.of(state.trigger), state.trigger.tenant_id)
    if leased?(state.trigger), do: Lease.release(Unit.of(state.trigger))

    # Gone from the registry first, so the coordinator's reconcile sees no
    # stopping runner and may start the trigger again here.
    Registry.unregister(@registry, {:stopping, Unit.of(state.trigger)})

    case Process.whereis(Alternera.Pipelines.Triggers.Coordinator) do
      nil -> :ok
      coordinator -> send(coordinator, :reconcile)
    end

    :ok
  end

  ## Lease

  # Takes or renews the lease and arms the next renewal.
  defp renew(state) do
    state = %{state | renew: Process.send_after(self(), :renew, Lease.renew_every_ms())}
    %{trigger: trigger} = state

    case Lease.acquire(Unit.of(trigger), trigger.tenant_id) do
      # A runner already holding keeps its timer: a lease row released or
      # reset under it answers `:free`, and re-arming would start an
      # interval trigger's run early.
      {:ok, free_or_renewed} when free_or_renewed in [:renewed, :free] ->
        {:noreply, if(state.holding?, do: state, else: arm(%{state | holding?: true}))}

      # A consumer does not wait: a message the last holder still had is
      # hidden from this one by the queue until that holder settles it or
      # its hold lapses.
      {:ok, :expired} when trigger.mode == :source ->
        {:noreply, arm(%{state | holding?: true})}

      {:ok, :expired} ->
        # The last holder may still have runs in flight.
        until = now() + trigger.timeout_ms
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
    if state.holding? and leased?(state.trigger), do: renew_held(state), else: state
  end

  defp renew_held(%{trigger: trigger} = state) do
    case Lease.acquire(Unit.of(trigger), trigger.tenant_id) do
      {:ok, :renewed} ->
        %{state | renew: Process.send_after(self(), :renew, Lease.renew_every_ms())}

      {:ok, :free} ->
        # Taken back by `acquire/3`; given up again at once.
        Lease.release(Unit.of(trigger))
        lost_lease(state, :released)

      other ->
        lost_lease(state, other)
    end
  end

  defp lost_lease(state, answer) do
    Logger.warning(
      "[Triggers.Runner] Trigger #{label(state.trigger)}'s stopping runner could not keep its " <>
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
  defp rearm_after_update(%{trigger: %{mode: :continuous}} = state), do: fill_loops(state)
  defp rearm_after_update(%{trigger: %{mode: :source}} = state), do: fill_consume(state)
  defp rearm_after_update(%{tick: nil} = state), do: arm(state)
  defp rearm_after_update(state), do: state

  defp timing(trigger), do: Map.take(trigger, [:mode, :cron, :timezone, :interval_ms])

  # A source opened with what the trigger no longer says is opened anew:
  # an open one, or the one a poll in flight may be opening.
  defp mark_reopen(%{source: nil, poll: nil} = state, _old), do: state

  defp mark_reopen(state, old) do
    if opened_with(old) != opened_with(state.trigger),
      do: %{state | reopen?: true},
      else: state
  end

  # What an open source was opened with: a change opens it anew.
  defp opened_with(trigger),
    do:
      Map.take(trigger, [
        :mode,
        :source,
        :source_settings,
        :proxy_user_id,
        :tenant_id,
        :record_source_calls
      ])

  ## Timing

  defp arm(%{stopping?: true} = state), do: state

  defp arm(state) do
    case state.trigger.mode do
      :cron -> arm_cron(state)
      :interval -> arm_tick(state, 0)
      :continuous -> fill_loops(state)
      :source -> fill_consume(state)
    end
  end

  defp arm_cron(state) do
    with {:ok, expression} <- Timing.parse(state.trigger.cron),
         {:ok, at} <- Timing.next_cron(expression, state.trigger.timezone, DateTime.utc_now()) do
      arm_tick(state, max(DateTime.diff(at, DateTime.utc_now(), :millisecond), 0))
    else
      _none ->
        Logger.warning(
          "[Triggers.Runner] Trigger #{label(state.trigger)}'s cron never fires again"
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

      state.trigger.overlap == :coalesce ->
        %{state | coalesced?: true}

      state.trigger.overlap == :allow and
          map_size(state.in_flight) < state.trigger.max_parallel ->
        start_run(state)

      true ->
        %{state | pending: State.add_skipped(state.pending)}
    end
  end

  # The next tick of a cron or interval trigger, armed as this one fires.
  defp rearm(%{trigger: %{mode: :interval, interval_ms: ms}} = state), do: arm_tick(state, ms)
  defp rearm(%{trigger: %{mode: :cron}} = state), do: arm_cron(state)

  # Starts continuous runs until the loops are full.
  defp fill_loops(%{trigger: %{mode: :continuous}} = state) do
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

  ## Consume

  # Starts queued messages while there are free slots, then a poll when
  # nothing is queued, there is room for messages and nothing holds it
  # back: one poll at a time, none while stopping or blocked (a timer
  # brings the next once the block is over).
  defp fill_consume(%{trigger: %{mode: :source}} = state) do
    state = start_queued(state)
    free = state.loops - map_size(state.messages)

    cond do
      not state.holding? or state.stopping? or state.poll != nil or state.poll_timer != nil ->
        state

      not :queue.is_empty(state.queued) ->
        state

      state.reopen? ->
        reopen(state)

      blocked?(state) ->
        arm_poll(state, block_left(state), :block)

      free <= 0 ->
        state

      true ->
        start_poll(state, limited(state, Consumer.poll_size(state.trigger, free)))
    end
  end

  defp fill_consume(state), do: state

  # Queued messages start, oldest first, while this node has free slots.
  # A stopping runner has released them (`release_queued/1`).
  defp start_queued(state) do
    with true <- map_size(state.messages) < state.loops,
         {{:value, message}, queued} <- :queue.out(state.queued) do
      %{state | queued: queued} |> start_message(message) |> start_queued()
    else
      _full_or_empty -> state
    end
  end

  # What is queued goes back to the source at once, as a stopping runner's
  # late poll does (`polled/2`).
  defp release_queued(state) do
    messages = :queue.to_list(state.queued)
    start_release(%{state | queued: :queue.new()}, state.source, messages)
  end

  # Closes the source once nothing it holds is in flight; the next poll
  # opens it with the trigger's new settings.
  defp reopen(%{messages: messages} = state) when map_size(messages) > 0, do: state

  defp reopen(state) do
    Consumer.close(state.source, :reopen)
    fill_consume(%{state | source: nil, reopen?: false})
  end

  defp start_poll(state, free) do
    state = ensure_settler(state)
    %{trigger: trigger, source: source} = state

    task =
      Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn ->
        Consumer.poll(trigger, source, free)
      end)

    %{state | poll: task.ref, poll_asked: free}
  end

  defp ensure_settler(%{settler: nil} = state),
    do: %{state | settler: start_settler(label(state.trigger), 20)}

  defp ensure_settler(state), do: state

  # The registry drops a crashed settler's name when it sees the exit, which
  # may be after this runner does: a start that finds the name still taken
  # tries again shortly.
  defp start_settler(trigger_id, tries) do
    case Settler.start_link(trigger_id) do
      {:ok, settler} ->
        settler

      {:error, {:already_registered, _old}} when tries > 0 ->
        Process.sleep(5)
        start_settler(trigger_id, tries - 1)

      # A runner that cannot settle cannot consume: it ends, and the
      # coordinator starts the trigger again.
      {:error, reason} ->
        Logger.error(
          "[Triggers.Runner] Trigger #{trigger_id}'s settler could not start: #{inspect(reason)}"
        )

        exit({:settler_not_started, reason})
    end
  end

  # What a new settler is handed of the messages this runner still has:
  # those running and those queued, each until its full hold ends. The old
  # settler kept them held a short hold past its last extend, which is not
  # known here, so each counts as held from now: one already lapsed fails
  # its next extend, logged, and leaves the holds.
  defp hold_again(%{source: nil}), do: :ok

  defp hold_again(%{trigger: trigger, source: opened, settler: settler} = state) do
    if Consumer.beats?(trigger, opened.capabilities) do
      running = for {_ref, %{beats?: true} = entry} <- state.messages, do: entry
      queued = :queue.to_list(state.queued)
      held_from = now()

      for %{handle: handle, received_at: at} <- running ++ queued do
        Settler.hold(
          settler,
          opened,
          [handle],
          held_from,
          Consumer.hold_until(trigger, opened.capabilities, at)
        )
      end
    end

    :ok
  end

  defp limited(%{poll_limit: nil}, size), do: size
  defp limited(%{poll_limit: limit}, size), do: min(size, limit)

  # An answer too large to read halves what the next polls ask for; one
  # message a poll is as low as it goes.
  defp lower_limit(%{poll_asked: asked} = state, %{capabilities: %{max_batch: max_batch}})
       when is_integer(asked) and min(asked, max_batch) > 1 do
    # The source receives at most its batch, whatever was asked.
    asked = min(asked, max_batch)
    limit = div(asked, 2)

    Logger.warning(
      "[Triggers.Runner] Trigger #{label(state.trigger)}'s poll of #{asked} messages was " <>
        "answered with more than its source's call reads; asking for #{limit} from now on"
    )

    %{state | poll_limit: limit, polls_at_limit: 0}
  end

  defp lower_limit(state, _opened), do: state

  # Polls that bring messages raise a lowered limit by one each
  # `@grow_after_polls`, until it is the source's batch again. An empty
  # poll does not count: while the messages of the poll that was too large
  # are hidden for their hold, the polls come back empty, and counting
  # them would raise the limit before those messages are seen again.
  defp raise_limit(%{poll_limit: nil} = state, _opened, _messages), do: state
  defp raise_limit(state, _opened, []), do: state

  defp raise_limit(state, opened, _messages) do
    if state.polls_at_limit + 1 < @grow_after_polls do
      %{state | polls_at_limit: state.polls_at_limit + 1}
    else
      limit = state.poll_limit + 1
      max_batch = opened.capabilities.max_batch
      %{state | poll_limit: if(limit >= max_batch, do: nil, else: limit), polls_at_limit: 0}
    end
  end

  defp polled(state, {:polled, opened, messages}) do
    state = %{
      state
      | source: opened,
        pending: State.add_poll(state.pending, length(messages), DateTime.utc_now())
    }

    state = state |> poll_worked() |> raise_limit(opened, messages)

    cond do
      # Given back at once, which is a retry with no delay. The release runs
      # in a task, which the runner waits for before it closes the source,
      # and counts each message retried, or not settled, as it went
      # (`released/3`), so what was received adds up.
      state.stopping? ->
        maybe_finish(start_release(state, opened, messages))

      messages == [] ->
        {:noreply, after_empty_poll(state)}

      true ->
        hold(state, opened, messages)
        queued = Enum.reduce(messages, state.queued, &:queue.in/2)
        {:noreply, fill_consume(%{state | queued: queued})}
    end
  end

  defp polled(state, {:poll_too_large, opened, error}),
    do: state |> lower_limit(opened) |> polled({:poll_failed, opened, error})

  defp polled(state, {:poll_failed, opened, error}) do
    state =
      state
      |> drop_source(opened)
      |> Map.update!(:pending, &State.add_consumer_error(&1, error, DateTime.utc_now()))
      |> count_failures(:failed)

    if state.stopping?, do: maybe_finish(state), else: {:noreply, fill_consume(state)}
  end

  # Messages received with the short hold are kept alive by the settler
  # until it would have ended without one (`Consumer.beats?/2`).
  defp hold(%{trigger: trigger, settler: settler}, opened, [%{received_at: at} | _] = messages) do
    if Consumer.beats?(trigger, opened.capabilities) do
      handles = Enum.map(messages, & &1.handle)

      Settler.hold(
        settler,
        opened,
        handles,
        at,
        Consumer.hold_until(trigger, opened.capabilities, at)
      )
    end

    :ok
  end

  # A source a poll failed on is opened anew. The message runs in flight
  # settle through it, so it is closed at once only when there are none;
  # otherwise `reopen/1` closes it once they are done, and no poll starts
  # before that.
  defp drop_source(state, nil), do: %{state | source: nil, reopen?: false}

  defp drop_source(%{messages: messages} = state, opened) when map_size(messages) > 0,
    do: %{state | source: opened, reopen?: true}

  defp drop_source(state, opened) do
    Consumer.close(opened, :poll_failed)
    %{state | source: nil, reopen?: false}
  end

  # A poll that worked ends a run of failed opens and receives: the count
  # and its backoff start over. The notification they share with retried
  # messages is resolved only when those are not what holds it.
  defp poll_worked(%{failures_in_row: 0} = state), do: state

  defp poll_worked(state) do
    threshold = state.trigger.notify_after_failures

    if state.failures_in_row >= threshold and state.message_failures_in_row < threshold,
      do: resolve(state.trigger)

    %{state | failures_in_row: 0}
  end

  defp start_release(state, _opened, []), do: state

  defp start_release(state, opened, messages) do
    state = ensure_settler(state)
    settler = Settler.name(self())

    task =
      Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn ->
        Consumer.release(opened, messages, settler)
      end)

    %{state | releasing: Map.put(state.releasing, task.ref, length(messages))}
  end

  # A release ended with the source's answers (`Consumer.release/3`), or
  # crashed (`:crashed`), leaving its messages unsettled.
  defp released(state, ref, answers) do
    {count, releasing} = Map.pop!(state.releasing, ref)

    failed =
      case answers do
        :crashed -> count
        answers -> Enum.count(answers, &match?({_handle, {:error, _type, _text}}, &1))
      end

    pending =
      state.pending
      |> State.add_settled(:retried, count - failed)
      |> State.add_settled(:settle_failed, failed)

    pending =
      if failed > 0,
        do:
          State.add_consumer_error(
            pending,
            "could not release #{failed} of #{count} messages at the stop",
            DateTime.utc_now()
          ),
        else: pending

    %{state | releasing: releasing, pending: pending}
  end

  # An empty poll also ends retried messages in a row once every retried
  # message was due back and none is in flight: the ones that kept failing
  # have left the queue (its redrive moved them on). Before that, one may
  # just be waiting out its delay.
  defp after_empty_poll(state) do
    state =
      if map_size(state.messages) == 0 and retries_due?(state),
        do: end_message_failures(state),
        else: state

    case state do
      %{trigger: %{idle_delay_ms: delay}} = state when delay > 0 ->
        arm_poll(state, delay, :idle)

      state ->
        fill_consume(state)
    end
  end

  defp start_message(state, message) do
    %{trigger: trigger, source: opened} = state
    settler = Settler.name(self())

    task =
      Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn ->
        Consumer.message(trigger, opened, message, settler)
      end)

    # Only what a crashed run's result needs (`crashed/1`), its handle for
    # the settler to forget then, and when its hold started and whether the
    # settler keeps it alive (`held_until/3`), not the body.
    entry = %{
      at: DateTime.utc_now(),
      id: message.id,
      handle: message.handle,
      receive_count: message.receive_count,
      received_at: message.received_at,
      beats?: Consumer.beats?(trigger, opened.capabilities)
    }

    %{
      state
      | messages: Map.put(state.messages, task.ref, entry),
        pending: State.add_started(state.pending)
    }
  end

  defp message_done(state, ref, %{run: run, verdict: verdict, settled: settled}) do
    {verdict_name, settled_kind} =
      case settled do
        :ok -> {Verdict.name(verdict), settled_kind(verdict)}
        {:error, _type, _text} -> {"unsettled", :settle_failed}
      end

    pending =
      state.pending
      |> State.add_run(Map.put(run, :verdict, verdict_name))
      |> State.add_settled(settled_kind, 1)
      |> settle_error(settled)

    {entry, messages} = Map.pop!(state.messages, ref)

    state =
      %{state | messages: messages, pending: pending}
      |> after_message(as_settled(verdict, settled, held_until(entry, state.trigger)))
      |> note_served(run)

    if state.stopping?, do: maybe_finish(state), else: {:noreply, fill_consume(state)}
  end

  # What became of the message for the counts in a row: the verdict when it
  # was settled; else a retry, the message back when its hold lapses,
  # whatever the run said (an ack that could not delete it included).
  defp as_settled(verdict, :ok, _held_until), do: verdict

  defp as_settled(_verdict, {:error, _type, _text}, held_until),
    do: {:retry, max(held_until - now(), 0)}

  # When a message's hold lapses: its hold counts from its receipt
  # (`Consumer.poll/3` stamps it), not from its settle, so a message that
  # waited in the queue is back sooner than a whole hold from now. One the
  # settler kept alive is back a short hold after its last extend at the
  # latest, so within a short hold from now.
  defp held_until(%{received_at: received_at, beats?: false}, trigger),
    do: received_at + Consumer.hold_ms(trigger)

  defp held_until(%{received_at: received_at}, trigger),
    do: min(received_at + Consumer.hold_ms(trigger), now() + Settler.short_hold_ms())

  defp settled_kind(:ack), do: :acked
  defp settled_kind({:retry, _delay}), do: :retried
  defp settled_kind(:reject), do: :rejected

  defp settle_error(pending, :ok), do: pending

  defp settle_error(pending, {:error, type, text}),
    do:
      State.add_consumer_error(pending, "could not settle: #{type}: #{text}", DateTime.utc_now())

  # What a message task that crashed leaves: its run failed and its message
  # unsettled, back when its hold lapses.
  defp crashed(%{at: at, id: id, receive_count: receive_count}) do
    %{
      run: %{
        outcome: :failed,
        at: at,
        duration_ms: DateTime.diff(DateTime.utc_now(), at, :millisecond),
        error: "the run crashed",
        exchange_id: nil,
        message_id: id,
        receive_count: receive_count
      },
      verdict: {:retry, 0},
      settled: {:error, "crashed", "the message run crashed before it settled"}
    }
  end

  # Decision 6: retried runs in a row pause the polls with the trigger's
  # backoff once there are `notify_after_failures` of them, and notify; an
  # ack ends the run and resolves the notification; a reject is the
  # message's fault and leaves the count.
  defp after_message(state, {:retry, delay}) do
    n = state.message_failures_in_row + 1
    trigger = state.trigger
    due = now() + delay

    state = %{
      state
      | message_failures_in_row: n,
        retries_due_at: max(state.retries_due_at || due, due)
    }

    if n >= trigger.notify_after_failures do
      if n == trigger.notify_after_failures, do: notify(trigger, n)
      until = now() + message_wait(trigger, n)
      %{state | blocked_until: max(state.blocked_until || until, until)}
    else
      state
    end
  end

  # An ack ends retried messages' run in a row (`end_message_failures/1`).
  defp after_message(state, :ack), do: end_message_failures(state)
  defp after_message(state, :reject), do: state

  # The pause of `n` retried messages in a row: the trigger's backoff,
  # from its base at `notify_after_failures`.
  defp message_wait(trigger, n) do
    over = n - trigger.notify_after_failures
    min(trigger.backoff_base_ms * Integer.pow(2, min(over, 30)), trigger.backoff_max_ms)
  end

  # A consumer that starts with as many retried messages in a row as pause
  # its polls (the stored count, `State.in_row/1`) starts paused, for the
  # pause that count earns: what its row says (`Paused`) is then what it
  # does, and the next ack still ends it.
  defp resume_pause(%{trigger: %{mode: :source} = trigger} = state) do
    n = state.message_failures_in_row

    if n >= trigger.notify_after_failures,
      do: %{state | blocked_until: now() + message_wait(trigger, n)},
      else: state
  end

  defp resume_pause(state), do: state

  # Retried messages in a row end (an ack, or an empty poll: the messages
  # that kept failing have left the queue): the notification they hold is
  # resolved and their pause lifted, unless failed polls hold one of their
  # own, which only a poll that works ends (`poll_worked/1`).
  defp end_message_failures(%{message_failures_in_row: 0} = state), do: state

  defp end_message_failures(state) do
    threshold = state.trigger.notify_after_failures
    paused? = state.message_failures_in_row >= threshold
    polls_failing? = state.failures_in_row >= threshold

    if paused? and not polls_failing?, do: resolve(state.trigger)
    state = %{state | message_failures_in_row: 0}

    if paused? and state.failures_in_row == 0, do: unblock(state), else: state
  end

  # Whether every retried message is due back, with the source's rounding
  # to its own unit to spare: `@due_slack_ms`, or the app env
  # `:trigger_due_slack_ms`, which only a test sets so that it need not
  # wait out a rounding its in-memory source never does.
  defp retries_due?(%{retries_due_at: nil}), do: true

  defp retries_due?(%{retries_due_at: at}),
    do: now() >= at + ScopedEnv.get(:trigger_due_slack_ms, @due_slack_ms)

  # Lifts a block: the poll timer that waits it out goes, a timer of an
  # idle delay stays.
  defp unblock(%{poll_timer: {timer, _token, :block}} = state) do
    Process.cancel_timer(timer)
    %{state | blocked_until: nil, poll_timer: nil}
  end

  defp unblock(state), do: %{state | blocked_until: nil}

  # The next poll in `ms`, for `why` (`:block` or `:idle`). The timer's
  # message carries a token of its own, so one that fires after it was
  # cancelled or replaced is told apart (`handle_info({:poll, _}, _)`).
  defp arm_poll(state, ms, why) do
    token = make_ref()
    %{state | poll_timer: {Process.send_after(self(), {:poll, token}, ms), token, why}}
  end

  ## Runs

  defp start_run(state) do
    trigger = state.trigger

    task =
      Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn -> Run.run(trigger) end)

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
      |> note_served(result)

    if state.stopping? do
      maybe_finish(state)
    else
      {:noreply, after_run(state, result)}
    end
  end

  # An empty continuous run starts the next one `idle_delay_ms` after it
  # ended, and never sooner than `@empty_run_floor_ms` after it started:
  # a poll that returns at once (an SQS receive whose wait a short timeout
  # rounded to 0) would otherwise run back to back, hundreds of times a
  # second, each run recorded. A long poll that waited is past the floor.
  # The app env `:trigger_empty_run_floor_ms` replaces the floor; only a
  # test sets it, so that it need not wait out a second per empty run.
  defp after_run(%{trigger: %{mode: :continuous}} = state, result) do
    delay =
      cond do
        blocked?(state) ->
          block_left(state)

        result.outcome == :empty ->
          max(state.trigger.idle_delay_ms, empty_run_floor_ms() - result.duration_ms)

        true ->
          0
      end

    if delay > 0 do
      Process.send_after(self(), :loop, delay)
      fill_loops(%{state | waiting_loops: state.waiting_loops + 1})
    else
      fill_loops(state)
    end
  end

  defp after_run(%{coalesced?: true} = state, _result) do
    attempt(%{state | coalesced?: false})
  end

  defp after_run(state, _result), do: state

  defp empty_run_floor_ms,
    do: ScopedEnv.get(:trigger_empty_run_floor_ms, @empty_run_floor_ms)

  defp count_failures(state, :failed) do
    n = state.failures_in_row + 1
    trigger = state.trigger
    wait = min(trigger.backoff_base_ms * Integer.pow(2, min(n - 1, 30)), trigger.backoff_max_ms)

    if n == trigger.notify_after_failures, do: notify(trigger, n)

    # Monotonic time can be negative: an unset block is no lower bound.
    until = now() + wait
    %{state | failures_in_row: n, blocked_until: max(state.blocked_until || until, until)}
  end

  defp count_failures(state, _done_or_empty) do
    if state.failures_in_row >= state.trigger.notify_after_failures,
      do: resolve(state.trigger)

    %{state | failures_in_row: 0}
  end

  # A run that found the pipeline unserved (`Run.execute/3`) is logged
  # when it is the first of its stretch: until a run finds the pipeline
  # again, the runs after it fail the same way, up to `max_parallel` of
  # them per poll, and say nothing new.
  defp note_served(%{unserved_logged?: false, trigger: trigger} = state, %{unserved: true}) do
    Logger.warning(
      "[Triggers.Runner] Trigger #{label(trigger)} (#{trigger.name}) in tenant #{trigger.tenant_id} " <>
        "cannot run pipeline #{trigger.pipeline_id}: it is disabled, not served (under " <>
        "releases, a pipeline runs only at a released revision), or no longer exists; " <>
        "its runs fail until it is served"
    )

    %{state | unserved_logged?: true}
  end

  defp note_served(state, %{unserved: true}), do: state
  defp note_served(state, _found), do: %{state | unserved_logged?: false}

  defp blocked?(%{blocked_until: nil}), do: false
  defp blocked?(%{blocked_until: until}), do: until > now()

  # What is left of a block, never below zero: the clock moves on between
  # `blocked?/1` and the timer.
  defp block_left(state), do: max(state.blocked_until - now(), 0)

  ## Stopping

  defp maybe_finish(state) do
    if busy?(state), do: {:noreply, state}, else: {:stop, :normal, state}
  end

  defp busy?(state),
    do:
      map_size(state.in_flight) > 0 or map_size(state.messages) > 0 or state.poll != nil or
        map_size(state.releasing) > 0

  # Waits for the runs in flight to end, at most `ms`.
  defp await_runs(state, ms) do
    deadline = now() + ms

    Enum.reduce_while(Stream.repeatedly(fn -> :wait end), state, fn :wait, acc ->
      left = deadline - now()

      if not busy?(acc) or left <= 0 do
        {:halt, acc}
      else
        receive do
          {ref, result} when is_map_key(acc.in_flight, ref) ->
            Process.demonitor(ref, [:flush])
            acc = %{acc | in_flight: Map.delete(acc.in_flight, ref)}
            {:cont, Map.update!(acc, :pending, &State.add_run(&1, result))}

          {:DOWN, ref, :process, _pid, _reason} when is_map_key(acc.in_flight, ref) ->
            {:cont, %{acc | in_flight: Map.delete(acc.in_flight, ref)}}

          # A consumer's last poll, message runs and releases, as a stopped
          # runner takes them (`polled/2`, `message_done/3`).
          {ref, _result} = message
          when ref == acc.poll or is_map_key(acc.messages, ref) or
                 is_map_key(acc.releasing, ref) ->
            {:cont, await_consumer(acc, message)}

          {:DOWN, ref, :process, _pid, _reason} = message
          when ref == acc.poll or is_map_key(acc.messages, ref) or
                 is_map_key(acc.releasing, ref) ->
            {:cont, await_consumer(acc, message)}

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

  # A shutting-down consumer's poll or message run, handled as a stopping
  # runner's is; the `:stop` it may answer is `terminate/2`'s anyway.
  defp await_consumer(state, message) do
    state = %{state | stopping?: true}

    case handle_info(message, state) do
      {:noreply, state} -> state
      {:stop, :normal, state} -> state
    end
  end

  ## State and notifications

  defp flush(state) do
    in_row = {state.failures_in_row, state.message_failures_in_row}

    if State.empty?(state.pending) and in_row == (state.written_in_row || {0, 0}) do
      state
    else
      %{trigger: trigger} = state

      case State.flush(
             Unit.of(trigger),
             trigger.tenant_id,
             state.pending,
             state.failures_in_row,
             state.message_failures_in_row
           ) do
        :ok -> %{state | pending: State.empty(), written_in_row: in_row}
        :error -> state
      end
    end
  end

  defp notify(trigger, failures) do
    SystemNotifications.upsert(
      reference(trigger),
      :warning,
      "Trigger failing",
      "Trigger #{trigger.name}#{in_environment(trigger)} failed #{failures} times in a row.",
      tenant_id: trigger.tenant_id,
      category: :system,
      link: "/pipelines?pipelines_tab=triggers",
      link_text: "View triggers",
      metadata: %{
        "trigger_id" => trigger.id,
        "trigger_name" => trigger.name,
        "environment_id" => Unit.environment(trigger)
      }
    )
  end

  defp resolve(trigger), do: resolve_notice(trigger)

  @doc false
  # Resolves the trigger's "Trigger failing" notice; a run of a trigger
  # that is off ends a stretch too (`Triggers.run_now/1`).
  def resolve_notice(trigger),
    do: SystemNotifications.resolve(reference(trigger), tenant_id: trigger.tenant_id)

  # One notice per environment the trigger runs in; Live's keeps the
  # reference it always had.
  defp reference(trigger), do: trigger |> Unit.of() |> Unit.notice_reference()

  defp in_environment(trigger) do
    case Unit.environment(trigger) do
      nil -> ""
      environment_id -> " in environment #{environment_name(trigger.tenant_id, environment_id)}"
    end
  end

  defp environment_name(tenant_id, environment_id) do
    case Ash.get(Environment, environment_id, tenant: tenant_id, authorize?: false) do
      {:ok, environment} ->
        environment.name

      {:error, error} ->
        Logger.warning(
          "[Triggers.Runner] Could not read environment #{environment_id}: #{inspect(error)}"
        )

        environment_id
    end
  end

  # The trigger in a log line, with its environment (`Triggers.Unit`).
  defp label(trigger), do: trigger |> Unit.of() |> Unit.label()

  ## Helpers

  defp leased?(%Trigger{mode: mode, placement: :spread}) when mode in [:continuous, :source],
    do: false

  defp leased?(%Trigger{}), do: true

  defp now, do: System.monotonic_time(:millisecond)
end

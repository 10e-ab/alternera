defmodule Alternera.Pipelines.Triggers.Settler do
  @moduledoc """
  A source trigger's runner's broker calls after the receive: it settles
  messages in batches and keeps short holds alive. One per runner, started
  and linked by it (`Triggers.Runner`) and registered under the runner
  (`name/1`), so that a message run reaches whichever settler the runner
  has now. It monitors the runner and stops when the runner does, however
  the runner ends.

  ## Settles in batches

  A message run (`Consumer.message/4`) and a release (`Consumer.release/3`)
  ask it to settle (`settle/4`, `settle_all/3`) and wait for their answers.
  It gathers what is asked of one source for up to 50 ms, or until
  the source's `max_batch` are waiting, and settles them in one call
  (`Source.settle/2`): ten acks of SQS are one `DeleteMessageBatch`, not
  ten. Each caller gets its own message's answer. A settle call that
  crashes answers its callers `settle_crashed`; a caller that gets no
  answer gets `settle_failed` (`settle_all/3`), after waiting up to
  1 000 ms for a settler the runner is replacing. Either way the message
  comes back when its hold lapses, as with any failed settle.

  ## Holds kept alive

  A source whose capabilities say `extend_hold` (SQS) is received with a
  hold of 60 000 ms (`short_hold_ms/0`) when the trigger's own hold
  (`Consumer.hold_ms/1`) is longer, and the runner hands the messages to
  `hold/5` with the end of that full hold, kept 5 000 ms inside the
  source's `max_hold_ms` (`Consumer.hold_until/3`). Every 20 000 ms
  (`beat_ms/0`) the settler extends each held message by the short hold
  again, in one call per source (`Source.extend/2`), never past that end:
  a message is never hidden longer than it would be without the heartbeat,
  and a broker's cap counted from the receipt (SQS's 12 hours) is never
  asked to stretch. A message leaves the holds when its settle is asked
  (`settle/4`), when its run crashed (`forget/2`), or when its full hold
  ends.

  So a message whose node died comes back within a short hold, not after
  `timeout_ms` times its waves and the settle margin. A settler that
  crashes takes its holds with it; the runner starts another at once and
  hands it the messages it still has (`Runner`).

  An extend that fails is logged (`Source.extend/2`) and told to the
  runner (`{:settler_failed, text}`), which counts it as a consumer error.
  The message stays held while its last hold lasts and is tried again at
  the next beat; once that hold has lapsed it leaves the holds, since the
  broker may have given it to another consumer.

  A settle of a message named in an extend in flight waits for that
  extend to end, and an extend never names a message whose settle was
  asked: a slow extend cannot undo a retry's delay that the settle set
  after it. The source's other settles go out as usual.
  """

  use GenServer

  require Logger

  alias Alternera.Pipelines.Triggers.Source
  alias Alternera.ScopedEnv

  @registry Alternera.Pipelines.Triggers.Registry

  # How long asks are gathered before a batch is sent.
  @gather_ms 50
  # The hold a source that extends holds is received with and extended by.
  @short_hold_ms 60_000
  # How often held messages are extended: a third of the short hold, so an
  # extend that fails once is tried again before the hold lapses.
  @beat_ms 20_000
  # How long a settle's caller waits: a source's settle call takes up to
  # 10 000 ms (SQS), and an extend in flight may hold it back as long.
  @call_timeout_ms 45_000
  # How long, and how often, a caller looks for a settler the runner is
  # replacing.
  @replaced_wait_ms 1_000
  @replaced_every_ms 50

  @doc "How long the asks to settle are gathered before a batch is sent, in ms."
  @spec gather_ms() :: pos_integer()
  def gather_ms, do: @gather_ms

  @doc "The hold a source that extends holds is received with, in ms."
  @spec short_hold_ms() :: pos_integer()
  def short_hold_ms, do: @short_hold_ms

  @doc "How often held messages are extended, in ms."
  @spec beat_ms() :: pos_integer()
  def beat_ms, do: @beat_ms

  @doc "The name the settler of `runner` is registered under."
  @spec name(pid()) :: GenServer.name()
  def name(runner), do: {:via, Registry, {@registry, {:settler, runner}}}

  @doc """
  Starts the calling runner's settler, linked to it and registered as
  `name/1` of it; `label` names the trigger in its log lines.
  """
  @spec start_link(String.t()) :: GenServer.on_start()
  def start_link(label),
    do:
      GenServer.start_link(__MODULE__, {self(), label, ScopedEnv.caller_chain()},
        name: name(self())
      )

  @doc """
  Settles `handle` with `verdict` on `opened`, in the next batch: the
  source's answer for it. A settler that does not answer answers
  `settle_failed`, logged (`settle_all/3`).
  """
  @spec settle(GenServer.server(), Source.opened(), term(), term()) ::
          :ok | {:error, String.t(), String.t()}
  def settle(settler, opened, handle, verdict) do
    [{_handle, answer}] = settle_all(settler, opened, [{handle, verdict}])
    answer
  end

  @doc """
  Settles each `{handle, verdict}` on `opened`: one answer per handle, in
  order. A settler that is not there is looked for again for up to
  #{@replaced_wait_ms} ms, since the runner replaces one that crashed; one
  that does not answer at all answers each handle `settle_failed`, logged.
  """
  @spec settle_all(GenServer.server(), Source.opened(), [{term(), term()}]) :: [
          {term(), :ok | {:error, String.t(), String.t()}}
        ]
  def settle_all(_settler, _opened, []), do: []

  def settle_all(settler, opened, verdicts),
    do: settle_all(settler, opened, verdicts, @replaced_wait_ms)

  defp settle_all(settler, opened, verdicts, wait_ms) do
    GenServer.call(settler, {:settle, opened, verdicts}, @call_timeout_ms)
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal] and wait_ms > 0 ->
      Process.sleep(@replaced_every_ms)
      settle_all(settler, opened, verdicts, wait_ms - @replaced_every_ms)

    :exit, reason ->
      Logger.error(
        "[Triggers.Settler] #{length(verdicts)} settles on #{opened.label} got no answer: " <>
          inspect(reason)
      )

      Enum.map(verdicts, fn {handle, _verdict} ->
        {handle, {:error, "settle_failed", "the settle got no answer"}}
      end)
  end

  @doc """
  Keeps the holds of `handles`, from `opened`, alive until `until`: the end
  of the hold the messages would have had without a heartbeat. They are
  held a short hold from `held_from`, their receipt, or for a settler that
  takes over a crashed one's messages, the takeover (both monotonic ms).
  """
  @spec hold(pid(), Source.opened(), [term()], integer(), integer()) :: :ok
  def hold(_settler, _opened, [], _held_from, _until), do: :ok

  def hold(settler, opened, handles, held_from, until),
    do: GenServer.cast(settler, {:hold, opened, handles, until, held_from})

  @doc "Stops keeping the holds of `handles` alive: they lapse on their own."
  @spec forget(pid(), [term()]) :: :ok
  def forget(_settler, []), do: :ok
  def forget(settler, handles), do: GenServer.cast(settler, {:forget, handles})

  @impl true
  def init({owner, label, callers}) do
    # The runner's `$callers` in the test build (`Runner.start_link/1`).
    ScopedEnv.adopt_callers(callers)
    Process.monitor(owner)

    {:ok,
     %{
       owner: owner,
       label: label,
       # source key => %{opened:, asks: [{verdicts, from}] newest first}
       batches: %{},
       gather: nil,
       # handle => %{key:, until:, held_to:}
       holds: %{},
       # source key => opened, for the holds' extends
       sources: %{},
       beat: nil,
       # task ref => {:settle, [{verdicts, from}]} | {:extend, key}
       tasks: %{},
       # source key => the handles its extend in flight names
       extending: %{}
     }}
  end

  @impl true
  def handle_call({:settle, opened, verdicts}, from, state) do
    key = key(opened)
    handles = Enum.map(verdicts, &elem(&1, 0))

    batch =
      state.batches
      |> Map.get(key, %{opened: opened, asks: []})
      |> Map.update!(:asks, &[{verdicts, from} | &1])

    state = %{
      state
      | batches: Map.put(state.batches, key, batch),
        holds: Map.drop(state.holds, handles)
    }

    state =
      if asked(batch) >= opened.capabilities.max_batch,
        do: send_batch(state, key),
        else: arm_gather(state)

    {:noreply, state}
  end

  @impl true
  def handle_cast({:hold, opened, handles, until, held_from}, state) do
    key = key(opened)
    held_to = held_from + @short_hold_ms

    holds =
      Enum.reduce(handles, state.holds, fn handle, holds ->
        Map.put(holds, handle, %{key: key, until: until, held_to: held_to})
      end)

    {:noreply, arm_beat(%{state | holds: holds, sources: Map.put(state.sources, key, opened)})}
  end

  def handle_cast({:forget, handles}, state),
    do: {:noreply, %{state | holds: Map.drop(state.holds, handles)}}

  @impl true
  def handle_info(:gather, state) do
    state = %{state | gather: nil}
    {:noreply, Enum.reduce(Map.keys(state.batches), state, &send_batch(&2, &1))}
  end

  def handle_info(:beat, state) do
    state = %{state | beat: nil}
    {:noreply, state |> extend_holds() |> arm_beat()}
  end

  def handle_info({ref, result}, %{tasks: tasks} = state) when is_map_key(tasks, ref) do
    Process.demonitor(ref, [:flush])
    {task, tasks} = Map.pop!(tasks, ref)
    {:noreply, done(%{state | tasks: tasks}, task, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{tasks: tasks} = state)
      when is_map_key(tasks, ref) do
    {task, tasks} = Map.pop!(tasks, ref)

    Logger.error(
      "[Triggers.Settler] A #{elem(task, 0)} call of trigger #{state.label} crashed: " <>
        inspect(reason)
    )

    {:noreply, done(%{state | tasks: tasks}, task, :crashed)}
  end

  # The runner ended (a normal stop does not reach a linked process): what
  # is held lapses on its own.
  def handle_info({:DOWN, _ref, :process, owner, _reason}, %{owner: owner} = state),
    do: {:stop, :normal, state}

  def handle_info(_other, state), do: {:noreply, state}

  ## Settles

  defp asked(%{asks: asks}),
    do: Enum.reduce(asks, 0, fn {verdicts, _from}, n -> n + length(verdicts) end)

  # The app env `:trigger_settle_gather_ms` (read through `ScopedEnv`)
  # replaces `@gather_ms`; only a test sets it, so that each settle need not wait out the gathering.
  defp arm_gather(%{gather: nil} = state) do
    gather_ms = ScopedEnv.get(:trigger_settle_gather_ms, @gather_ms)
    %{state | gather: Process.send_after(self(), :gather, gather_ms)}
  end

  defp arm_gather(state), do: state

  # Sends what is gathered for `key`, except the asks that name a message of
  # the extend in flight there: those wait for its end (`done/3`).
  defp send_batch(state, key) do
    case Map.fetch(state.batches, key) do
      {:ok, %{asks: asks} = batch} ->
        extending = Map.get(state.extending, key, MapSet.new())

        {wait, go} =
          Enum.split_with(asks, fn {verdicts, _from} ->
            Enum.any?(verdicts, fn {handle, _verdict} -> MapSet.member?(extending, handle) end)
          end)

        batches =
          if wait == [],
            do: Map.delete(state.batches, key),
            else: Map.put(state.batches, key, %{batch | asks: wait})

        start_settle(%{state | batches: batches}, batch.opened, go)

      :error ->
        state
    end
  end

  defp start_settle(state, _opened, []), do: state

  defp start_settle(state, opened, asks) do
    asks = Enum.reverse(asks)
    verdicts = Enum.flat_map(asks, &elem(&1, 0))
    task = call(fn -> Source.settle(opened, verdicts) end)
    %{state | tasks: Map.put(state.tasks, task.ref, {:settle, asks})}
  end

  # Each caller gets the answers of its own handles, in its own order.
  defp done(state, {:settle, asks}, :crashed) do
    for {verdicts, from} <- asks do
      GenServer.reply(
        from,
        Enum.map(verdicts, fn {handle, _verdict} ->
          {handle, {:error, "settle_crashed", "the settle call crashed"}}
        end)
      )
    end

    state
  end

  defp done(state, {:settle, asks}, answers) do
    reply_each(asks, answers)
    state
  end

  defp done(state, {:extend, key}, answers) do
    state = %{state | extending: Map.delete(state.extending, key)}
    state = if answers == :crashed, do: state, else: extended(state, answers)
    send_batch(state, key)
  end

  defp reply_each([], _answers), do: :ok

  defp reply_each([{verdicts, from} | asks], answers) do
    {mine, rest} = Enum.split(answers, length(verdicts))
    GenServer.reply(from, mine)
    reply_each(asks, rest)
  end

  ## Holds

  defp arm_beat(%{beat: nil, holds: holds} = state) when map_size(holds) > 0,
    do: %{state | beat: Process.send_after(self(), :beat, @beat_ms)}

  defp arm_beat(state), do: state

  # Drops the holds whose full hold has ended or whose last hold lapsed,
  # then extends the rest, one call per source with none in flight.
  defp extend_holds(state) do
    at = now()

    holds =
      Map.filter(state.holds, fn {_handle, hold} -> hold.until > at and hold.held_to > at end)

    holds
    |> Enum.group_by(fn {_handle, hold} -> hold.key end)
    |> Enum.reject(fn {key, _holds} -> Map.has_key?(state.extending, key) end)
    |> Enum.reduce(%{state | holds: holds, sources: Map.take(state.sources, keys(holds))}, fn
      {key, held}, state ->
        opened = Map.fetch!(state.sources, key)

        asked =
          Enum.map(held, fn {handle, hold} -> {handle, min(@short_hold_ms, hold.until - at)} end)

        task = call(fn -> {now(), Source.extend(opened, asked)} end)

        %{
          state
          | tasks: Map.put(state.tasks, task.ref, {:extend, key}),
            extending: Map.put(state.extending, key, MapSet.new(asked, &elem(&1, 0)))
        }
    end)
  end

  defp keys(holds), do: holds |> Map.values() |> Enum.map(& &1.key) |> Enum.uniq()

  # A hold extended lasts the short hold from the call; one that failed is
  # tried again at the next beat while its last hold lasts. A message whose
  # settle was asked meanwhile is no longer held, and its answer is moot.
  defp extended(state, {called_at, answers}) do
    {holds, failures} =
      Enum.reduce(answers, {state.holds, []}, fn {handle, answer}, {holds, failures} ->
        case {Map.fetch(holds, handle), answer} do
          {:error, _answer} ->
            {holds, failures}

          {{:ok, hold}, :ok} ->
            held_to = min(called_at + @short_hold_ms, hold.until)
            {Map.put(holds, handle, %{hold | held_to: held_to}), failures}

          {{:ok, _hold}, {:error, type, message}} ->
            {holds, [{type, message} | failures]}
        end
      end)

    tell_failures(state, failures)
    %{state | holds: holds}
  end

  defp tell_failures(_state, []), do: :ok

  defp tell_failures(state, failures) do
    failures
    |> Enum.frequencies()
    |> Enum.each(fn {{type, message}, count} ->
      send(
        state.owner,
        {:settler_failed,
         "could not keep the hold of #{count} " <>
           "#{if count == 1, do: "message", else: "messages"}: #{type}: #{message}"}
      )
    end)
  end

  # One source, opened once, is one key: its module and the session it was
  # opened with, kept whole so that two sources never share one.
  defp key(opened), do: {opened.module, opened.session}

  # A broker call in a task the settler is not linked to, so a call that
  # crashes reaches it as a `:DOWN` (answered `settle_crashed`) instead of
  # taking the settler down with it.
  defp call(fun), do: Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fun)

  defp now, do: System.monotonic_time(:millisecond)
end

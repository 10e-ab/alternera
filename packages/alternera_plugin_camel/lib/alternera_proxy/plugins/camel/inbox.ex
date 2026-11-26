defmodule AlterneraProxy.Plugins.Camel.Inbox do
  @moduledoc """
  Where a pushing Camel source's messages wait on the proxy until the
  trigger's runner takes them (`Plugins.Camel.Source`, delivery `push`).

  The host sends each delivery to the sink its open named, in a `messages`
  frame (`PluginHosts.Host.subscribe/3`), while fewer than the open's
  prefetch are held; the inbox queues them, and a receive takes up to its
  `max`, waiting up to its wait for the first (`take/3`). So nothing polls
  the host: an idle source costs one frame every `@beat_ms`.

  A pushed delivery is held on the host for `hold_ms/0` from its push.
  Every `@beat_ms` the inbox extends what is still queued by that hold
  again, in one `extend` frame, which also tells the host the session is in
  use (an empty one included): without it an idle session closes after the
  host's `SESSION_IDLE_MS`. A handle the extend answers `gone` lapsed and
  leaves the queue. Once taken, a message's hold is the runner's.

  The session is lost when the host says so (`"closed"`, or `host_down`
  when its process ended), when an extend answers `unknown_session`, or
  when the Host process goes: a take answers `session_lost` and the runner
  opens the source again. An inbox whose session nobody used for
  `@idle_ms` (no take, and no settle or extend through `touch/1`: a runner
  whose every slot runs a long message takes nothing, but extends their
  holds) belongs to a runner that went away without closing it: it closes
  the session and stops.
  """

  use GenServer, restart: :temporary

  require Logger

  alias AlterneraProxy.PluginHosts.Host

  # How long a pushed delivery is held, and how often the queued ones are
  # held again: three beats per hold, so a lost beat does not lapse one.
  @hold_ms 60_000
  @beat_ms 20_000
  # The host closes a session with no call for 300 000 ms. A runner takes
  # at least every poll wait while it has a free slot, and its settler
  # extends what it runs every few seconds, so this is a runner that is gone.
  @idle_ms 300_000
  @call_ms 5_000

  @doc "How long the host holds a pushed delivery before the inbox extends it."
  def hold_ms, do: @hold_ms

  @doc """
  Starts an inbox for `source` on the Host `host` under the sink `sink`,
  subscribed before the open is sent, so no message finds no sink. Its
  beat starts at once, so an inbox whose open never answered (its opener
  crashed between the two) still closes as idle. `opts` are for tests:
  `:beat_ms` and `:idle_ms`.
  """
  @spec start(pid(), String.t(), String.t(), :json | :msgpack, keyword()) ::
          {:ok, pid()} | {:error, term()}
  def start(host, source, sink, codec, opts \\ []) do
    args = %{
      host: host,
      source: source,
      sink: sink,
      codec: codec,
      beat_ms: Keyword.get(opts, :beat_ms, @beat_ms),
      idle_ms: Keyword.get(opts, :idle_ms, @idle_ms)
    }

    DynamicSupervisor.start_child(AlterneraProxy.Plugins.Camel.Inboxes, {__MODULE__, args})
  end

  @doc "The session the open answered: the inbox starts holding its messages for it."
  @spec opened(pid(), String.t()) :: :ok
  def opened(inbox, session), do: GenServer.cast(inbox, {:opened, session})

  @doc """
  Up to `max` messages as the host sent them, waiting up to `wait_ms` for
  the first: `{:ok, messages}` (`[]` when none came) or `{:error,
  "session_lost", message}`.
  """
  @spec take(pid(), pos_integer(), non_neg_integer()) ::
          {:ok, [map()]} | {:error, String.t(), String.t()}
  def take(inbox, max, wait_ms) do
    GenServer.call(inbox, {:take, max, wait_ms}, wait_ms + @call_ms * 3)
  catch
    :exit, reason ->
      Logger.warning("Camel source inbox gone during a receive: #{inspect(reason, limit: 5)}")
      {:error, "session_lost", "the source's inbox is gone"}
  end

  @doc "The session is in use: a settle or an extend of what the runner holds."
  @spec touch(pid()) :: :ok
  def touch(inbox), do: GenServer.cast(inbox, :touch)

  @doc "Stops the inbox, its sink dropped; what it still queued lapses back to the host."
  @spec stop(pid()) :: :ok
  def stop(inbox) do
    GenServer.stop(inbox, :normal, @call_ms)
  catch
    :exit, {:noproc, _} ->
      :ok

    :exit, reason ->
      Logger.warning("Camel source inbox did not stop cleanly: #{inspect(reason, limit: 5)}")
      :ok
  end

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init(%{host: host, sink: sink} = args) do
    case Host.subscribe(host, sink, self()) do
      :ok ->
        Process.monitor(host)
        Process.send_after(self(), :beat, args.beat_ms)

        {:ok,
         Map.merge(args, %{
           session: nil,
           queue: :queue.new(),
           waiter: nil,
           lost: nil,
           last_use: now()
         })}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_cast(:touch, state), do: {:noreply, %{state | last_use: now()}}

  def handle_cast({:opened, session}, state), do: {:noreply, %{state | session: session}}

  @impl true
  def handle_call({:take, _max, _wait_ms}, _from, %{lost: lost} = state) when lost != nil,
    do: {:reply, lost_error(state), state}

  def handle_call({:take, max, wait_ms}, from, state) do
    state = %{state | last_use: now()}

    cond do
      not :queue.is_empty(state.queue) ->
        {taken, state} = take_now(state, max)
        {:reply, {:ok, taken}, state}

      wait_ms <= 0 ->
        {:reply, {:ok, []}, state}

      true ->
        # One poll at a time per runner; a second take replaces an older
        # one, which answers empty.
        state = answer_waiter(state, {:ok, []})
        ref = make_ref()
        Process.send_after(self(), {:wait_over, ref}, wait_ms)
        {:noreply, %{state | waiter: {from, max, ref, now() + wait_ms}}}
    end
  end

  # A push after the session was lost has no session to settle it in: the
  # host gives those back itself, so queueing them would only grow the inbox
  # until its idle stop.
  @impl true
  def handle_info({:plugin_host_messages, sink, %{"messages" => messages}}, %{sink: sink} = state)
      when is_list(messages) and state.lost != nil do
    Logger.warning(
      "Camel source #{state.source}: dropped #{length(messages)} message(s) pushed after its session was lost"
    )

    {:noreply, state}
  end

  def handle_info({:plugin_host_messages, sink, %{"messages" => messages}}, %{sink: sink} = state)
      when is_list(messages) do
    state = %{state | queue: Enum.reduce(messages, state.queue, &:queue.in/2)}

    case state.waiter do
      {{pid, _tag} = from, max, _ref, until} ->
        # A poll the runner gave up on would take them with it, unheld
        # until their push's hold lapses: they wait for the next take. So
        # does a poll whose wait is over, its caller perhaps timed out
        # while the inbox was busy: a late reply is dropped.
        if now() <= until and Process.alive?(pid) do
          {taken, state} = take_now(%{state | waiter: nil}, max)
          GenServer.reply(from, {:ok, taken})
          {:noreply, state}
        else
          {:noreply, answer_waiter(state, {:ok, []})}
        end

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:plugin_host_messages, sink, %{"closed" => why}}, %{sink: sink} = state) do
    Logger.info("Camel source #{state.source}: the host ended the session (#{why})")
    {:noreply, lose(state, "the host ended the source's session: #{why}")}
  end

  def handle_info({:plugin_host_messages, _sink, frame}, state) do
    Logger.error(
      "Camel source #{state.source}: a pushed frame outside the protocol: #{inspect(frame, limit: 5)}"
    )

    {:noreply, state}
  end

  def handle_info({:wait_over, ref}, %{waiter: {from, _max, ref, _until}} = state) do
    GenServer.reply(from, {:ok, []})
    {:noreply, %{state | waiter: nil}}
  end

  def handle_info({:wait_over, _ref}, state), do: {:noreply, state}

  def handle_info({:DOWN, _mref, :process, host, reason}, %{host: host} = state) do
    Logger.warning(
      "Camel source #{state.source}: its host member is gone (#{inspect(reason, limit: 5)})"
    )

    {:noreply, lose(state, "the source's host member is gone (#{inspect(reason, limit: 5)})")}
  end

  def handle_info(:beat, %{lost: lost} = state) when lost != nil do
    if now() - state.last_use > state.idle_ms do
      {:stop, :normal, state}
    else
      Process.send_after(self(), :beat, state.beat_ms)
      {:noreply, state}
    end
  end

  def handle_info(:beat, state) do
    if now() - state.last_use > state.idle_ms do
      Logger.warning(
        "Camel source #{state.source}: nothing used its inbox in #{state.idle_ms} ms; closing the session"
      )

      close(state)
      {:stop, :normal, state}
    else
      Process.send_after(self(), :beat, state.beat_ms)
      {:noreply, beat(state)}
    end
  end

  @impl true
  def terminate(_reason, state) do
    Host.unsubscribe(state.host, state.sink)
  end

  # The queued messages held again, and the session kept in use. Before
  # the open answered there is no session to hold them for: their push's
  # hold covers them.
  defp beat(%{session: nil} = state), do: state

  defp beat(state) do
    handles = for %{"handle" => handle} <- :queue.to_list(state.queue), do: handle

    request = %{
      "source" => state.source,
      "verb" => "extend",
      "session" => state.session,
      "holds" => Enum.map(handles, &%{"handle" => &1, "hold_ms" => @hold_ms})
    }

    case Host.source(state.host, request, deadline_ms: @call_ms, codec: state.codec) do
      {:ok, %{"results" => results}} when is_list(results) ->
        gone = for %{"handle" => handle, "error" => _} <- results, into: MapSet.new(), do: handle

        if MapSet.size(gone) > 0 do
          Logger.warning(
            "Camel source #{state.source}: #{MapSet.size(gone)} queued message(s) lapsed on the host"
          )
        end

        %{state | queue: :queue.filter(&(not MapSet.member?(gone, &1["handle"])), state.queue)}

      {:error, {:op_failed, "unknown_session", message, _details}} ->
        lose(state, message)

      {:error, reason} ->
        Logger.warning(
          "Camel source #{state.source}: holding its queued messages failed: #{inspect(reason, limit: 5)}"
        )

        state

      other ->
        Logger.error(
          "Camel source #{state.source}: an extend answered #{inspect(other, limit: 5)}"
        )

        state
    end
  end

  defp close(%{session: nil}), do: :ok

  defp close(state) do
    request = %{"source" => state.source, "verb" => "close", "session" => state.session}

    case Host.source(state.host, request, deadline_ms: @call_ms, codec: state.codec) do
      {:ok, _values} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Camel source #{state.source}: closing its idle session failed, the host closes it " <>
            "itself: #{inspect(reason, limit: 5)}"
        )
    end
  end

  defp take_now(state, max) do
    {taken, queue} = split(state.queue, max, [])
    {taken, %{state | queue: queue}}
  end

  defp split(queue, 0, acc), do: {Enum.reverse(acc), queue}

  defp split(queue, n, acc) do
    case :queue.out(queue) do
      {{:value, message}, queue} -> split(queue, n - 1, [message | acc])
      {:empty, queue} -> {Enum.reverse(acc), queue}
    end
  end

  # What it queued went back to the broker with the session.
  defp lose(state, why) do
    state = %{state | lost: why, queue: :queue.new()}
    answer_waiter(state, lost_error(state))
  end

  defp answer_waiter(%{waiter: {from, _max, _ref, _until}} = state, reply) do
    GenServer.reply(from, reply)
    %{state | waiter: nil}
  end

  defp answer_waiter(state, _reply), do: state

  defp lost_error(state), do: {:error, "session_lost", state.lost}

  defp now, do: System.monotonic_time(:millisecond)
end

defmodule Alternera.Testing.MockConcurrency do
  @moduledoc """
  The slots of the mocks that have a `concurrency_limit`, so a mock behaves
  like a server with a fixed number of workers: past the limit a request
  waits in `queue_size` places, in arrival order, for at most
  `queue_timeout_ms`, and is answered with `over_limit_status` when the
  queue is full or the wait runs out (`TestExecutor`).

  `TestExecutor` claims a slot before it runs the response script and keeps
  it through the response delay, so the delay is what fills the limit: a
  mock without one holds a slot for microseconds. The stored body going out
  to the client is not counted.

  One process, one call per serve, and only for a mock with a limit: every
  other mock returns from `acquire/1` without a message. The caller blocks
  in that call while it queues; the timer that ends the wait is this
  process's, so the caller always gets an answer.

  Every holder and waiter is monitored: a handler killed mid-request
  (`ConnectionTracker.cleanup_stale/0`) or an H2 stream's task killed by a
  reset (`H2HolderCodec.await_mock/5`) gives its slot back. The counts are
  this node's own, so behind a cluster each node has the full limit. They
  are not persisted: after a restart of this process in-flight mocks are
  not counted, and their releases find nothing and do nothing.
  """

  use GenServer

  require Logger

  @default_queue_timeout_ms 30_000

  @typedoc "What `release/1` takes. Nil for a mock without a limit."
  @type slot :: reference() | nil
  @type reason :: :queue_full | :queue_timeout

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Claims a slot of `test`, waiting in its queue when the limit is full.
  `{:ok, slot, waited_us}` when the mock may answer, and the caller owes a
  `release/1`; `{:over_limit, reason, waited_us}` when it may not.

  `scope` counts apart what shares the mock: a simulation run's requests have
  slots of their own, so they do not take those of ordinary traffic.

  This process being gone must not cost the client the mock (see
  `TestExecutor.safely/2` for why): the mock then answers unlimited.
  """
  @spec acquire(map(), GenServer.server(), term()) ::
          {:ok, slot(), non_neg_integer()} | {:over_limit, reason(), non_neg_integer()}
  def acquire(test, server \\ __MODULE__, scope \\ nil) do
    case Map.get(test, :concurrency_limit) do
      limit when is_integer(limit) and limit > 0 -> claim(test, scope, limit, server)
      _no_limit -> {:ok, nil, 0}
    end
  end

  @doc "Gives a slot back. A nil slot, or one already given back, is a no-op."
  @spec release(slot(), GenServer.server()) :: :ok
  def release(slot, server \\ __MODULE__)
  def release(nil, _server), do: :ok
  def release(slot, server), do: GenServer.cast(server, {:release, slot})

  @doc "How many requests hold a slot of `test_id` and how many wait for one."
  @spec usage(term(), GenServer.server()) :: %{
          active: non_neg_integer(),
          queued: non_neg_integer()
        }
  def usage(test_id, server \\ __MODULE__), do: GenServer.call(server, {:usage, test_id})

  defp claim(test, scope, limit, server) do
    started = System.monotonic_time(:microsecond)
    waited = fn -> System.monotonic_time(:microsecond) - started end

    request = %{
      test_id: if(scope, do: {scope, Map.get(test, :id)}, else: Map.get(test, :id)),
      limit: limit,
      queue_size: Map.get(test, :queue_size) || 0,
      queue_timeout_ms: Map.get(test, :queue_timeout_ms) || @default_queue_timeout_ms
    }

    case GenServer.call(server, {:acquire, request}, :infinity) do
      {:granted, slot} -> {:ok, slot, 0}
      {:granted_after_queue, slot} -> {:ok, slot, waited.()}
      {:refused, :queue_full} -> {:over_limit, :queue_full, 0}
      {:refused, :queue_timeout} -> {:over_limit, :queue_timeout, waited.()}
    end
  catch
    :exit, reason ->
      Logger.error(
        "[MockConcurrency] no slot for mock #{inspect(Map.get(test, :id))}, " <>
          "answering without the limit: #{inspect(reason)}"
      )

      {:ok, nil, 0}
  end

  @impl true
  def init(_opts), do: {:ok, %{mocks: %{}, holders: %{}, waiters: %{}}}

  @impl true
  def handle_call({:acquire, request}, {pid, _tag} = from, state) do
    mock = Map.get(state.mocks, request.test_id, new_mock())
    mock = %{mock | limit: request.limit}

    cond do
      mock.active < mock.limit ->
        slot = Process.monitor(pid)
        {:reply, {:granted, slot}, state |> put_holder(slot, request.test_id, mock)}

      mock.queued < request.queue_size ->
        {:noreply, enqueue(state, mock, request, from, pid)}

      true ->
        {:reply, {:refused, :queue_full}, put_mock(state, request.test_id, mock)}
    end
  end

  def handle_call({:usage, test_id}, _from, state) do
    mock = Map.get(state.mocks, test_id, new_mock())
    {:reply, %{active: mock.active, queued: mock.queued}, state}
  end

  @impl true
  def handle_cast({:release, slot}, state) do
    Process.demonitor(slot, [:flush])
    {:noreply, drop_holder(state, slot)}
  end

  @impl true
  def handle_info({:queue_timeout, slot}, state) do
    case Map.fetch(state.waiters, slot) do
      {:ok, waiter} ->
        Process.demonitor(slot, [:flush])
        GenServer.reply(waiter.from, {:refused, :queue_timeout})
        {:noreply, drop_waiter(state, slot, waiter)}

      # Promoted in the same instant the timer fired.
      :error ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, slot, :process, _pid, _reason}, state) do
    case Map.fetch(state.waiters, slot) do
      {:ok, waiter} ->
        Process.cancel_timer(waiter.timer)
        {:noreply, drop_waiter(state, slot, waiter)}

      :error ->
        {:noreply, drop_holder(state, slot)}
    end
  end

  defp new_mock, do: %{limit: 0, active: 0, queued: 0, queue: :queue.new()}

  defp put_mock(state, test_id, %{active: 0, queued: 0}),
    do: %{state | mocks: Map.delete(state.mocks, test_id)}

  defp put_mock(state, test_id, mock), do: %{state | mocks: Map.put(state.mocks, test_id, mock)}

  defp put_holder(state, slot, test_id, mock) do
    state = put_mock(state, test_id, %{mock | active: mock.active + 1})
    %{state | holders: Map.put(state.holders, slot, test_id)}
  end

  defp enqueue(state, mock, request, from, pid) do
    slot = Process.monitor(pid)
    timer = Process.send_after(self(), {:queue_timeout, slot}, request.queue_timeout_ms)
    waiter = %{from: from, timer: timer, test_id: request.test_id}

    mock = %{mock | queued: mock.queued + 1, queue: :queue.in(slot, mock.queue)}
    state = put_mock(state, request.test_id, mock)
    %{state | waiters: Map.put(state.waiters, slot, waiter)}
  end

  defp drop_holder(state, slot) do
    case Map.pop(state.holders, slot) do
      {nil, _holders} ->
        state

      {test_id, holders} ->
        mock = Map.fetch!(state.mocks, test_id)
        mock = %{mock | active: mock.active - 1}
        promote(%{state | holders: holders}, test_id, mock)
    end
  end

  defp drop_waiter(state, slot, waiter) do
    mock = Map.fetch!(state.mocks, waiter.test_id)
    queue = :queue.delete(slot, mock.queue)
    state = %{state | waiters: Map.delete(state.waiters, slot)}
    put_mock(state, waiter.test_id, %{mock | queued: mock.queued - 1, queue: queue})
  end

  # Fills the free slots from the head of the queue. A limit lowered since
  # the slots were taken promotes nobody until the holders drain below it.
  defp promote(state, test_id, %{active: active, limit: limit, queue: queue} = mock)
       when active < limit do
    case :queue.out(queue) do
      {{:value, slot}, queue} ->
        {waiter, waiters} = Map.pop!(state.waiters, slot)
        Process.cancel_timer(waiter.timer)
        GenServer.reply(waiter.from, {:granted_after_queue, slot})

        mock = %{mock | active: active + 1, queued: mock.queued - 1, queue: queue}
        state = %{state | waiters: waiters, holders: Map.put(state.holders, slot, test_id)}
        promote(state, test_id, mock)

      {:empty, _queue} ->
        put_mock(state, test_id, mock)
    end
  end

  defp promote(state, test_id, mock), do: put_mock(state, test_id, mock)
end

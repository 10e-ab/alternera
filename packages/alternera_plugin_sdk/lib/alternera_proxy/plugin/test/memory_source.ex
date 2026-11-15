defmodule AlterneraProxy.Plugin.Test.MemorySource do
  @moduledoc """
  A message source (`AlterneraProxy.Plugin.Provisional.Source`) over a queue
  held in memory, for tests of the code that consumes a source, with no
  broker around.

  A queue is an `Agent` the test starts and names (`start_queue/1`); the
  source's one setting, `"queue"`, names it. The agent is registered
  globally, so a receive from any process (a runner's task) finds it, and
  it is linked to the test process, so it goes when the test does.

      {:ok, _pid} = MemorySource.start_queue("orders")
      MemorySource.push("orders", ~s({"id": 1}))
      # ... a consumer opens the source with %{"queue" => "orders"}
      MemorySource.settled("orders")  #=> [{"m-1", :ack}]

  It behaves as a queue with a timed lock does: a received message is
  hidden for the hold the receive asked for, its `receive_count` goes up
  each time it is delivered, and each delivery has a handle of its own, so a
  settle with the handle of an earlier delivery fails `stale`. `:ack`
  removes a message, `{:retry, ms}` makes it visible again after `ms`,
  `:reject` moves it to the queue's rejected list. With the setting
  `"extend_hold"` true it can lengthen a hold (`extend/2`). `calls/1` lists
  the settles and extends it was asked for, with how many messages each
  took. The queue's clock is the
  node's monotonic clock plus what `advance/2` added, so a test can let a
  hold lapse without waiting for it. `fail_next/4` makes the next call of a
  callback fail.
  """

  @behaviour AlterneraProxy.Plugin.Provisional.Source

  # How often a receive looks again while it waits for a message.
  @poll_ms 10

  @doc "Starts the queue named `name`, linked to the calling process."
  @spec start_queue(String.t()) :: {:ok, pid()} | {:error, term()}
  def start_queue(name) when is_binary(name) do
    Agent.start_link(
      fn ->
        %{
          messages: [],
          next: 1,
          offset: 0,
          settled: [],
          rejected: [],
          calls: [],
          failures: %{}
        }
      end,
      name: via(name)
    )
  end

  @doc "Puts a message with `body` and `attributes` at the back of the queue; answers its id."
  @spec push(String.t(), binary(), %{String.t() => String.t()}) :: String.t()
  def push(name, body, attributes \\ %{}) when is_binary(body) do
    Agent.get_and_update(via(name), fn state ->
      id = "m-#{state.next}"

      message = %{
        id: id,
        body: body,
        attributes: attributes,
        count: 0,
        handle: nil,
        visible_at: now(state),
        sent_at: DateTime.utc_now()
      }

      {id, %{state | messages: state.messages ++ [message], next: state.next + 1}}
    end)
  end

  @doc "The verdicts settled on the queue, oldest first, as `{message_id, verdict}`."
  @spec settled(String.t()) :: [{String.t(), term()}]
  def settled(name), do: Agent.get(via(name), &Enum.reverse(&1.settled))

  @doc """
  The settles and extends asked of the queue, oldest first, as
  `{:settle | :extend, how many messages}`.
  """
  @spec calls(String.t()) :: [{:settle | :extend, pos_integer()}]
  def calls(name), do: Agent.get(via(name), &Enum.reverse(&1.calls))

  @doc """
  When the message `id` becomes visible again, on the queue's clock
  (monotonic ms plus what `advance/2` added), or nil when it is not in the
  queue.
  """
  @spec visible_at(String.t(), String.t()) :: integer() | nil
  def visible_at(name, id) do
    Agent.get(via(name), fn state ->
      Enum.find_value(state.messages, &(&1.id == id and &1.visible_at))
    end)
  end

  @doc "The ids of the messages rejected, oldest first."
  @spec rejected(String.t()) :: [String.t()]
  def rejected(name), do: Agent.get(via(name), &Enum.reverse(&1.rejected))

  @doc "The ids of the messages still in the queue, hidden or not."
  @spec pending(String.t()) :: [String.t()]
  def pending(name), do: Agent.get(via(name), fn state -> Enum.map(state.messages, & &1.id) end)

  @doc """
  Takes the message `id` out of the queue as a broker's redrive policy
  moves one to its dead-letter queue: it is never delivered again.
  """
  @spec dead_letter(String.t(), String.t()) :: :ok
  def dead_letter(name, id),
    do:
      Agent.update(via(name), &%{&1 | messages: Enum.reject(&1.messages, fn m -> m.id == id end)})

  @doc "Moves the queue's clock on by `ms`."
  @spec advance(String.t(), non_neg_integer()) :: :ok
  def advance(name, ms) when is_integer(ms) and ms >= 0,
    do: Agent.update(via(name), &%{&1 | offset: &1.offset + ms})

  @doc """
  Makes the next call of `callback` (`:open`, `:receive`, `:settle` or
  `:extend`) on the queue answer `{:error, type, message}`.
  """
  @spec fail_next(String.t(), :open | :receive | :settle | :extend, String.t(), String.t()) ::
          :ok
  def fail_next(name, callback, type, message)
      when callback in [:open, :receive, :settle, :extend],
      do: Agent.update(via(name), &put_in(&1, [:failures, callback], {type, message}))

  @impl true
  def source_schema do
    [
      %{
        key: "queue",
        type: :string,
        required: true,
        description: "The name of the in-memory queue (`MemorySource.start_queue/1`)."
      },
      %{
        key: "max_hold_ms",
        type: :integer,
        range: {1, 43_200_000},
        required: false,
        description: "The longest the queue hides a message, in ms; default 3600000."
      },
      %{
        key: "extend_hold",
        type: :boolean,
        required: false,
        description:
          "Whether the queue can lengthen a message's hold (`extend/2`); default false."
      }
    ]
  end

  @default_hold_ms 3_600_000

  @impl true
  def source_init(%{"queue" => queue} = settings) when is_binary(queue) and queue != "" do
    case {Map.get(settings, "max_hold_ms", @default_hold_ms),
          Map.get(settings, "extend_hold", false)} do
      {hold, extend} when is_integer(hold) and hold > 0 and is_boolean(extend) ->
        {:ok, %{queue: queue, max_hold_ms: hold, extend_hold: extend}}

      {hold, _extend} when is_integer(hold) and hold > 0 ->
        {:error, ["extend_hold is true or false"]}

      _other ->
        {:error, ["max_hold_ms is a positive number of ms"]}
    end
  end

  def source_init(_settings), do: {:error, ["queue is required: the queue's name"]}

  @impl true
  def capabilities(opts),
    do: %{
      max_batch: 10,
      max_wait_ms: 1_000,
      max_hold_ms: Map.get(opts, :max_hold_ms, @default_hold_ms),
      extend_hold: Map.get(opts, :extend_hold, false)
    }

  @impl true
  def open(%{queue: queue}, _context) do
    if GenServer.whereis(via(queue)) do
      with :ok <- failure(queue, :open), do: {:ok, %{queue: queue}}
    else
      {:error, "not_found", "no in-memory queue is named #{queue}"}
    end
  end

  @impl true
  def receive(%{queue: queue}, max, wait_ms, hold_ms) do
    deadline = System.monotonic_time(:millisecond) + wait_ms

    with :ok <- failure(queue, :receive) do
      take(queue, max, hold_ms, deadline)
    end
  end

  defp take(queue, max, hold_ms, deadline) do
    case Agent.get_and_update(via(queue), &deliver(&1, max, hold_ms)) do
      [] ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(@poll_ms)
          take(queue, max, hold_ms, deadline)
        else
          {:ok, []}
        end

      messages ->
        {:ok, messages}
    end
  end

  defp deliver(state, max, hold_ms) do
    at = now(state)

    {messages, delivered} =
      Enum.map_reduce(state.messages, [], fn message, delivered ->
        if length(delivered) < max and message.visible_at <= at do
          count = message.count + 1
          handle = "#{message.id}/#{count}"
          message = %{message | count: count, handle: handle, visible_at: at + hold_ms}
          {message, [delivered_message(message) | delivered]}
        else
          {message, delivered}
        end
      end)

    {Enum.reverse(delivered), %{state | messages: messages}}
  end

  defp delivered_message(message) do
    %{
      id: message.id,
      handle: message.handle,
      body: message.body,
      attributes: message.attributes,
      receive_count: message.count,
      sent_at: message.sent_at
    }
  end

  @impl true
  def settle(%{queue: queue}, verdicts) do
    with :ok <- failure(queue, :settle) do
      {:ok, Agent.get_and_update(via(queue), &settle_all(&1, verdicts))}
    end
  end

  defp settle_all(state, verdicts) do
    state = %{state | calls: [{:settle, length(verdicts)} | state.calls]}

    {answers, state} =
      Enum.map_reduce(verdicts, state, fn {handle, verdict}, state ->
        case Enum.find(state.messages, &(&1.handle == handle and &1.handle != nil)) do
          nil ->
            {{handle, {:error, "stale", "no delivered message has this handle"}}, state}

          message ->
            {{handle, :ok}, apply_verdict(state, message, verdict)}
        end
      end)

    {answers, state}
  end

  defp apply_verdict(state, message, verdict) do
    state = %{state | settled: [{message.id, verdict} | state.settled]}

    case verdict do
      :ack ->
        %{state | messages: List.delete(state.messages, message)}

      :reject ->
        %{
          state
          | messages: List.delete(state.messages, message),
            rejected: [message.id | state.rejected]
        }

      {:retry, ms} ->
        released = %{message | visible_at: now(state) + ms, handle: nil}
        %{state | messages: Enum.map(state.messages, &if(&1 == message, do: released, else: &1))}
    end
  end

  @impl true
  def extend(%{queue: queue}, holds) do
    with :ok <- failure(queue, :extend) do
      {:ok, Agent.get_and_update(via(queue), &extend_all(&1, holds))}
    end
  end

  defp extend_all(state, holds) do
    at = now(state)
    state = %{state | calls: [{:extend, length(holds)} | state.calls]}

    Enum.map_reduce(holds, state, fn {handle, hold_ms}, state ->
      case Enum.find(state.messages, &(&1.handle == handle and &1.handle != nil)) do
        # A hold that lapsed is not taken back: the message may be another
        # consumer's by now.
        %{visible_at: visible_at} = message when visible_at > at ->
          held = %{message | visible_at: at + hold_ms}

          {{handle, :ok},
           %{state | messages: Enum.map(state.messages, &if(&1 == message, do: held, else: &1))}}

        _gone_or_lapsed ->
          {{handle, {:error, "stale", "no message is held under this handle"}}, state}
      end
    end)
  end

  @impl true
  def close(_session, _reason), do: :ok

  # The failure `fail_next/4` set for `callback`, taken, or `:ok`.
  defp failure(queue, callback) do
    Agent.get_and_update(via(queue), fn state ->
      case Map.pop(state.failures, callback) do
        {nil, _failures} -> {:ok, state}
        {{type, message}, failures} -> {{:error, type, message}, %{state | failures: failures}}
      end
    end)
  end

  defp now(state), do: System.monotonic_time(:millisecond) + state.offset

  defp via(name), do: {:global, {__MODULE__, name}}
end

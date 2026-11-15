defmodule AlterneraProxy.Pipelines.Schedules.Consumer do
  @moduledoc """
  The work a consume schedule's runner (`Schedules.Runner`) does in its
  tasks, so that the runner itself never waits on a source or a run:

  - `poll/3`: opens the source when it is not open, then receives up to
    `max` messages, each held for `hold_ms/1`: the schedule's `timeout_ms`
    for each wave of runs they may wait through on this node, and the
    settle margin (`Validate.settle_margin_ms/0`); or, from a source that
    can extend a hold (`beats?/2`), for the settler's short hold, which the
    settler keeps alive (`Schedules.Settler`);
  - `message/4`: runs the pipeline for one message (`MessageRun`), finds
    its verdict (`Verdict`) and settles it through the runner's settler,
    which batches it with others;
  - `release/3`: gives messages back at once (a stopping runner's poll
    brought them after it stopped);
  - `close/1`.

  Every failure is logged where it happens (`Schedules.Source`,
  `Plugin.Provisional.Source`) and answered as a value; nothing here
  raises on a source's account.
  """

  require Logger

  alias AlterneraProxy.Pipelines.Schedule
  alias AlterneraProxy.Pipelines.Schedules.MessageRun
  alias AlterneraProxy.Pipelines.Schedules.Settler
  alias AlterneraProxy.Pipelines.Schedules.Source
  alias AlterneraProxy.Pipelines.Schedules.Validate
  alias AlterneraProxy.Pipelines.Schedules.Verdict

  @release_now {:retry, 0}

  @type poll_result ::
          {:polled, Source.opened(), [map()]}
          | {:poll_failed, Source.opened() | nil, String.t()}
          | {:poll_too_large, Source.opened(), String.t()}

  @type message_result :: %{
          run: MessageRun.result(),
          verdict: Verdict.t(),
          settled: :ok | {:error, String.t(), String.t()}
        }

  @doc """
  Opens the source of `schedule` unless `opened` is one, then receives up
  to `max` messages from it.
  """
  @spec poll(Schedule.t(), Source.opened() | nil, pos_integer()) :: poll_result()
  def poll(schedule, nil, max) do
    case Source.open(schedule) do
      # The runner learns of the source only from the answer: a poll that
      # crashes closes the one it opened, or nothing would.
      {:ok, opened} ->
        try do
          poll(schedule, opened, max)
        catch
          kind, reason ->
            Logger.error(
              "[Schedules.Consumer] Schedule #{schedule.id}'s poll crashed after opening its " <>
                "source, which is closed: #{Exception.format(kind, reason)}"
            )

            Source.close(opened, :poll_crashed)
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      {:error, type, message} ->
        {:poll_failed, nil, "could not open the source: #{type}: #{message}"}
    end
  end

  def poll(schedule, opened, max) do
    case Source.receive(opened, max, receive_hold_ms(schedule, opened.capabilities)) do
      # Stamped at the receipt, where the source's hold starts, so that
      # `message/3` measures the hold from there and not from its task.
      {:ok, messages} ->
        received_at = System.monotonic_time(:millisecond)
        {:polled, opened, Enum.map(messages, &Map.put(&1, :received_at, received_at))}

      # The answer was larger than the source's call reads: the runner
      # asks for fewer messages next time (`Runner`).
      {:error, "response_too_large" = type, message} ->
        {:poll_too_large, opened, "could not receive: #{type}: #{message}"}

      {:error, type, message} ->
        {:poll_failed, opened, "could not receive: #{type}: #{message}"}
    end
  end

  @doc """
  How long a received message is held, in ms: a run's time for each wave
  of runs a poll's messages wait through on this node (`waves/2`), and the
  settle margin.
  """
  @spec hold_ms(Schedule.t()) :: pos_integer()
  def hold_ms(schedule),
    do: hold_ms(schedule.timeout_ms, schedule.batch_size, schedule.max_parallel)

  @doc """
  Whether a message received for `schedule` from a source of `capabilities`
  is held short and kept alive by the settler (`Schedules.Settler`): the
  source can extend a hold and the schedule's `hold_ms/1` is longer than
  the short hold.
  """
  @spec beats?(Schedule.t(), map()) :: boolean()
  def beats?(schedule, capabilities),
    do: Map.get(capabilities, :extend_hold, false) and hold_ms(schedule) > Settler.short_hold_ms()

  # What a receipt stamped after the receive answered, and a source's
  # rounding up to its own unit, may add to a hold the broker counts from
  # its receipt.
  @hold_slack_ms 5_000

  @doc """
  When the settler stops extending a message received at `received_at`
  (monotonic ms) for `schedule` from a source of `capabilities`: the end of
  its `hold_ms/1`, kept #{@hold_slack_ms} ms inside the source's
  `max_hold_ms`, which a broker counts from its own receipt (SQS's
  12 hours) and refuses to stretch.
  """
  @spec hold_until(Schedule.t(), map(), integer()) :: integer()
  def hold_until(schedule, capabilities, received_at),
    do: received_at + min(hold_ms(schedule), capabilities.max_hold_ms - @hold_slack_ms)

  @doc "The hold a receive asks for: the settler's short hold when `beats?/2`, else `hold_ms/1`."
  @spec receive_hold_ms(Schedule.t(), map()) :: pos_integer()
  def receive_hold_ms(schedule, capabilities),
    do: if(beats?(schedule, capabilities), do: Settler.short_hold_ms(), else: hold_ms(schedule))

  @doc "`hold_ms/1` from the three settings it reads."
  @spec hold_ms(pos_integer(), pos_integer() | nil, pos_integer()) :: pos_integer()
  def hold_ms(timeout_ms, batch_size, max_parallel),
    do: timeout_ms * waves(batch_size, max_parallel) + Validate.settle_margin_ms()

  @doc """
  How many runs, one after another, the last message of a poll may wait
  through: `ceil(batch_size / max_parallel)`, 1 when `batch_size` is unset
  (a poll receives only what the free slots start at once).
  """
  @spec waves(pos_integer() | nil, pos_integer()) :: pos_integer()
  def waves(nil, _max_parallel), do: 1

  def waves(batch_size, max_parallel),
    do: max(div(batch_size + max_parallel - 1, max_parallel), 1)

  @doc """
  How many messages the next poll asks for with `free` slots on this node:
  the free slots when `batch_size` is unset, else `batch_size`, at most
  `free` times the waves its hold covers (`waves/2`). A node with a share
  of a spread schedule's slots below `max_parallel` asks for fewer, so that
  none of them waits past its hold.
  """
  @spec poll_size(Schedule.t(), pos_integer()) :: pos_integer()
  def poll_size(%{batch_size: nil}, free), do: free

  def poll_size(%{batch_size: batch, max_parallel: parallel}, free),
    do: min(batch, free * waves(batch, parallel))

  @doc """
  Runs `schedule`'s pipeline for `message`, then settles it on `opened`
  through `settler`.
  """
  @spec message(Schedule.t(), Source.opened(), map(), pid()) :: message_result()
  def message(schedule, opened, message, settler) do
    # How long the message has been held when it is settled, from its
    # receipt (`poll/3` stamps it), where the source's hold starts
    # (`Verdict.delay/3`).
    # A message reaches here only from `poll/3`: a missing stamp is a bug.
    %{received_at: received_at} = message

    run =
      schedule
      |> MessageRun.run(message)
      |> Map.put(:held_ms, System.monotonic_time(:millisecond) - received_at)

    verdict = Verdict.of(run, schedule, opened.capabilities)
    asked = Verdict.settle_as(verdict, run, schedule, opened.capabilities)

    settled = Settler.settle(settler, opened, message.handle, asked)

    %{run: run, verdict: verdict, settled: settled}
  end

  @doc """
  Gives `messages` back to the source at once, through `settler`: one
  answer per message, its failures logged by `Source.settle/2`.
  """
  @spec release(Source.opened(), [map()], pid()) :: [
          {term(), :ok | {:error, String.t(), String.t()}}
        ]
  def release(_opened, [], _settler), do: []

  def release(opened, messages, settler),
    do: Settler.settle_all(settler, opened, Enum.map(messages, &{&1.handle, @release_now}))

  @doc "Closes `opened`, if there is one."
  @spec close(Source.opened() | nil, term()) :: :ok
  def close(nil, _reason), do: :ok
  def close(opened, reason), do: Source.close(opened, reason)
end

defmodule AlterneraProxy.Pipelines.Triggers.Verdict do
  @moduledoc """
  What becomes of a message a source trigger ran, from how its run
  (`Triggers.MessageRun`) ended:

  | The run | Verdict |
  |---|---|
  | a status of 200 to 299 | `:ack` |
  | 400 to 499, except 401, 403, 408 and 429 | `:reject` |
  | no run: the message cannot be passed to the pipeline (`unfit`) | `:reject` |
  | anything else: 1xx, 3xx, 5xx, 401, 403, 408, 429, no answer | `{:retry, delay}` |

  A 401 or 403 retries: a credential that expired or was revoked is fixed
  by whoever runs the consumer, and the messages should still be there
  then.

  The delay is the answer's `Retry-After`, else `retry_base_ms` times 2 to
  the number of earlier deliveries (`receive_count - 1`, none when the
  source does not count), capped at `retry_max_ms` and at what is left of
  the source's `max_hold_ms` once the message has been held `held_ms`
  (the run's `held_ms`, from its receipt), less 5 000 ms for the
  broker's clock and the source's rounding: a
  broker counts its longest hold from the receipt, SQS's 12 hours among
  them, and refuses a delay past it.

  A reject is settled as a retry (`settle_as/4`), and the queue's own
  redrive policy moves a message that keeps coming back to its
  dead-letter queue; it is counted as rejected all the same. A source
  that settles a reject itself (`settles_reject` in its capabilities:
  Camel) is asked `{:reject, delay}` instead, the delay for a consumer
  that would bring a failed message back. Either delay is the backoff
  alone, never a `Retry-After`, with a base and a cap of at least
  1 000 ms: rejects do not pause the consumer, so a delay of 0 would
  bring the same message back at once, again and again.
  """

  alias AlterneraProxy.Plugin.Provisional.Source

  @type t :: :ack | {:retry, non_neg_integer()} | :reject
  @type kind :: :ack | :retry | :reject

  # What the receipt-to-run gap and a source's rounding to its own unit
  # may add to a message's hold.
  @hold_slack_ms 5_000

  # The least base and cap of a reject's backoff.
  @reject_floor_ms 1_000

  @doc """
  The verdict on `run` (`MessageRun.result/0`) for a trigger with
  `retry_base_ms` and `retry_max_ms`, under a source of `capabilities`.
  """
  @spec of(map(), map(), Source.capabilities()) :: t()
  # Every delivery of it would fail the same way (`MessageRun`).
  def of(%{unfit: true}, _trigger, _capabilities), do: :reject

  def of(%{status: status} = run, trigger, capabilities) do
    case kind(status) do
      :retry -> {:retry, delay(run, trigger, capabilities)}
      kind -> kind
    end
  end

  @doc """
  The verdict a run that answered `status` (nil when none came) gets,
  without its delay: the rule of the table in the moduledoc. Executions
  shows a consumed message's verdict from its recorded status with it.
  """
  @spec kind(integer() | nil) :: kind()
  def kind(status) when is_integer(status) and status in 200..299, do: :ack

  def kind(status)
      when is_integer(status) and status in 400..499 and status not in [401, 403, 408, 429],
      do: :reject

  def kind(_status), do: :retry

  @doc """
  The delay before a message `run` ran comes back, in ms: the answer's
  `Retry-After`, else the trigger's backoff on its deliveries, at most
  `retry_max_ms` and what is left of the source's `max_hold_ms` after the
  run's `held_ms`.
  """
  @spec delay(map(), map(), Source.capabilities()) :: non_neg_integer()
  def delay(run, trigger, capabilities) do
    wanted =
      case Map.get(run, :retry_after_ms) do
        ms when is_integer(ms) and ms >= 0 ->
          ms

        _none ->
          earlier = max((Map.get(run, :receive_count) || 1) - 1, 0)
          trigger.retry_base_ms * Integer.pow(2, min(earlier, 32))
      end

    held = Map.get(run, :held_ms) || 0
    left = max(capabilities.max_hold_ms - held - @hold_slack_ms, 0)

    wanted |> min(trigger.retry_max_ms) |> min(left)
  end

  @doc """
  What the source is asked to do with a message given `verdict` for `run`:
  a reject goes to a source that settles one at its broker
  (`settles_reject`) as `{:reject, delay}`, which it waits only where a
  failed message would come back; to any other it is a retry, the
  broker's redrive policy moving the message on. The delay is the
  trigger's backoff with a base and a cap of at least #{@reject_floor_ms} ms
  and no `Retry-After`.
  """
  @spec settle_as(t(), map(), map(), Source.capabilities()) :: Source.verdict()
  def settle_as(:reject, run, trigger, capabilities) do
    backoff = %{
      trigger
      | retry_base_ms: max(trigger.retry_base_ms, @reject_floor_ms),
        retry_max_ms: max(trigger.retry_max_ms, @reject_floor_ms)
    }

    delay = delay(Map.delete(run, :retry_after_ms), backoff, capabilities)

    if Map.get(capabilities, :settles_reject, false),
      do: {:reject, delay},
      else: {:retry, delay}
  end

  def settle_as(verdict, _run, _trigger, _capabilities), do: verdict

  @doc "The verdict's name in the state's last runs."
  @spec name(t()) :: String.t()
  def name(:ack), do: "ack"
  def name({:retry, _delay}), do: "retry"
  def name(:reject), do: "reject"
end

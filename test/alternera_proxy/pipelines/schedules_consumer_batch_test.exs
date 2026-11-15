defmodule AlterneraProxy.Pipelines.SchedulesConsumerBatchTest do
  @moduledoc "A consume schedule's batch: how much a poll asks for and how long it holds (`Schedules.Consumer`)."
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Schedules.Consumer
  alias AlterneraProxy.Pipelines.Schedules.Validate

  @margin Validate.settle_margin_ms()

  defp schedule(batch, parallel, timeout \\ 60_000),
    do: %{batch_size: batch, max_parallel: parallel, timeout_ms: timeout}

  test "unset, a poll asks for the free slots and holds for one run" do
    assert Consumer.poll_size(schedule(nil, 4), 3) == 3
    assert Consumer.hold_ms(schedule(nil, 4)) == 60_000 + @margin
  end

  test "set, a poll asks for the batch and holds for each run its last message waits through" do
    assert Consumer.poll_size(schedule(10, 1), 1) == 10
    assert Consumer.hold_ms(schedule(10, 1)) == 10 * 60_000 + @margin

    assert Consumer.poll_size(schedule(10, 4), 4) == 10
    assert Consumer.hold_ms(schedule(10, 4)) == 3 * 60_000 + @margin

    assert Consumer.poll_size(schedule(1, 4), 4) == 1
    assert Consumer.hold_ms(schedule(1, 4)) == 60_000 + @margin
  end

  test "fewer free slots than the hold assumes ask for fewer, so none waits past it" do
    # A spread node with a share of 1 of 4: 8 at 4 at once is two waves,
    # which one slot covers for 2 messages.
    assert Consumer.poll_size(schedule(8, 4), 1) == 2
    assert Consumer.poll_size(schedule(8, 4), 3) == 6
    assert Consumer.poll_size(schedule(8, 4), 4) == 8
  end
end

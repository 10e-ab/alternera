defmodule AlterneraProxy.Pipelines.SchedulesConsumerBatchTest do
  @moduledoc "A consume schedule's batch: how much a poll asks for and how long it holds (`Schedules.Consumer`)."
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Schedules.Consumer
  alias AlterneraProxy.Pipelines.Schedules.Settler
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

  test "a source that extends holds is received short only when the whole hold is longer" do
    extends = %{extend_hold: true}
    short = Settler.short_hold_ms()

    long = schedule(nil, 1, 60_000)
    assert Consumer.beats?(long, extends)
    assert Consumer.receive_hold_ms(long, extends) == short

    brief = schedule(nil, 1, 10_000)
    refute Consumer.beats?(brief, extends)
    assert Consumer.receive_hold_ms(brief, extends) == Consumer.hold_ms(brief)

    refute Consumer.beats?(long, %{extend_hold: false})
    refute Consumer.beats?(long, %{})
    assert Consumer.receive_hold_ms(long, %{}) == Consumer.hold_ms(long)
  end

  test "the settler stops extending at the end of the hold, 5 s inside the source's cap" do
    caps = %{max_hold_ms: 43_200_000}
    assert Consumer.hold_until(schedule(nil, 1, 60_000), caps, 1_000) == 1_000 + 60_000 + @margin

    # A hold of the source's whole 12 hours stops 5 s short of them.
    whole = schedule(nil, 1, 43_200_000 - @margin)
    assert Consumer.hold_ms(whole) == 43_200_000
    assert Consumer.hold_until(whole, caps, 1_000) == 1_000 + 43_200_000 - 5_000
  end
end

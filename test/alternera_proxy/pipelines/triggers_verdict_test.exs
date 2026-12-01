defmodule AlterneraProxy.Pipelines.TriggersVerdictTest do
  @moduledoc "What becomes of a consumed message (`Triggers.Verdict`), from its run."
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Triggers.Verdict

  @trigger %{retry_base_ms: 1_000, retry_max_ms: 60_000}
  @capabilities %{max_batch: 10, max_wait_ms: 20_000, max_hold_ms: 43_200_000}

  defp run(status, attrs \\ %{}),
    do: Map.merge(%{status: status, retry_after_ms: nil, receive_count: 1}, attrs)

  defp verdict(run), do: Verdict.of(run, @trigger, @capabilities)

  test "2xx acks, 4xx rejects except 401, 403, 408 and 429, the rest retries" do
    for status <- [200, 201, 204, 299], do: assert(verdict(run(status)) == :ack)
    for status <- [400, 404, 409, 422, 499], do: assert(verdict(run(status)) == :reject)

    for status <- [101, 302, 401, 403, 408, 429, 500, 502, 503, nil],
        do: assert(match?({:retry, _delay}, verdict(run(status))), "#{inspect(status)}")
  end

  test "a message the pipeline cannot take is rejected, whatever came of it" do
    assert verdict(run(nil, %{unfit: true})) == :reject
    assert match?({:retry, _delay}, verdict(run(nil, %{unfit: false})))
  end

  test "the delay doubles with each delivery, up to both caps" do
    delays =
      for n <- 1..8, do: Verdict.delay(run(500, %{receive_count: n}), @trigger, @capabilities)

    assert delays == [1_000, 2_000, 4_000, 8_000, 16_000, 32_000, 60_000, 60_000]

    assert Verdict.delay(run(500, %{receive_count: 1}), %{@trigger | retry_base_ms: 5_000}, %{
             @capabilities
             | max_hold_ms: 8_000
           }) == 3_000

    # A huge count does not overflow into a huge wait.
    assert Verdict.delay(run(500, %{receive_count: 10_000}), @trigger, @capabilities) == 60_000
  end

  test "the delay ends within the source's longest hold from the receipt, less 5 000 ms" do
    hold = @capabilities.max_hold_ms
    held = fn ms, after_ms -> run(503, %{retry_after_ms: after_ms, held_ms: ms}) end
    trigger = %{@trigger | retry_max_ms: hold}

    assert Verdict.delay(held.(0, hold), trigger, @capabilities) == hold - 5_000
    assert Verdict.delay(held.(hold - 65_000, hold), trigger, @capabilities) == 60_000
    assert Verdict.delay(held.(hold - 65_000, 1_000), trigger, @capabilities) == 1_000
    # Held past the hold: back at once.
    assert Verdict.delay(held.(hold, hold), trigger, @capabilities) == 0
  end

  test "a Retry-After wins over the backoff, within the caps" do
    assert Verdict.delay(
             run(503, %{retry_after_ms: 7_000, receive_count: 5}),
             @trigger,
             @capabilities
           ) ==
             7_000

    assert Verdict.delay(run(429, %{retry_after_ms: 999_999}), @trigger, @capabilities) == 60_000
  end

  test "a source that does not count deliveries is on its first" do
    assert Verdict.delay(run(500, %{receive_count: nil}), @trigger, @capabilities) == 1_000
  end

  test "a reject is settled as a retry with the run's delay; the rest as they are" do
    assert Verdict.settle_as(:reject, run(422, %{receive_count: 2}), @trigger, @capabilities) ==
             {:retry, 2_000}

    assert Verdict.settle_as(:ack, run(200), @trigger, @capabilities) == :ack
    assert Verdict.settle_as({:retry, 5}, run(500), @trigger, @capabilities) == {:retry, 5}
    assert Enum.map([:ack, {:retry, 1}, :reject], &Verdict.name/1) == ["ack", "retry", "reject"]
  end

  test "a source that settles a reject itself is handed the reject, with the run's delay" do
    settles = Map.put(@capabilities, :settles_reject, true)

    assert Verdict.settle_as(:reject, run(422, %{receive_count: 2}), @trigger, settles) ==
             {:reject, 2_000}

    # The floor holds: a consumer that reads a failed message again waits it.
    zero = %{@trigger | retry_base_ms: 0, retry_max_ms: 0}
    assert Verdict.settle_as(:reject, run(422), zero, settles) == {:reject, 1_000}

    assert Verdict.settle_as(:ack, run(200), @trigger, settles) == :ack
    assert Verdict.settle_as({:retry, 5}, run(500), @trigger, settles) == {:retry, 5}

    # Declared false, it is a retry as for any other source.
    assert {:retry, _delay} =
             Verdict.settle_as(
               :reject,
               run(422),
               @trigger,
               Map.put(@capabilities, :settles_reject, false)
             )
  end

  test "a reject waits the backoff alone, never less than a second" do
    zero = %{retry_base_ms: 0, retry_max_ms: 0}

    # A trigger with no backoff would bring the message straight back.
    assert Verdict.settle_as(:reject, run(422), zero, @capabilities) == {:retry, 1_000}

    # Its Retry-After is not a reason to come back sooner.
    assert Verdict.settle_as(:reject, run(422, %{retry_after_ms: 0}), @trigger, @capabilities) ==
             {:retry, 1_000}

    # A retry keeps the trigger's own, Retry-After included.
    assert Verdict.delay(run(503, %{retry_after_ms: 0}), zero, @capabilities) == 0
  end

  test "kind/1 is the table's rule without a delay, as Executions shows it" do
    assert Verdict.kind(200) == :ack
    assert Verdict.kind(204) == :ack
    assert Verdict.kind(404) == :reject
    assert Verdict.kind(422) == :reject

    for status <- [401, 403, 408, 429, 500, 503, 302, nil],
        do: assert(Verdict.kind(status) == :retry, "#{inspect(status)} retries")
  end
end

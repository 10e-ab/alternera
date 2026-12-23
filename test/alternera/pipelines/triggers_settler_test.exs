defmodule Alternera.Pipelines.TriggersSettlerTest do
  @moduledoc """
  A source trigger's settler (`Triggers.Settler`) on its own, over an
  in-memory queue (`Plugin.Test.MemorySource`): batched settles, the rule
  that holds a settle back only while an extend names its message, extends
  that stop at the end of a message's full hold, and a settler that ends
  with its owner.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Triggers.Settler
  alias Alternera.Plugin.Test.MemorySource

  setup do
    queue = "settler#{System.unique_integer([:positive])}"
    {:ok, _agent} = MemorySource.start_queue(queue)

    opened = %{
      plugin: nil,
      module: MemorySource,
      session: %{queue: queue},
      capabilities: %{
        max_batch: 10,
        max_wait_ms: 1_000,
        max_hold_ms: 3_600_000,
        extend_hold: true
      },
      label: "memory"
    }

    {:ok, settler} = Settler.start_link("s-#{queue}")
    %{queue: queue, opened: opened, settler: settler}
  end

  defp received(ctx, count, hold_ms \\ 60_000) do
    for _n <- 1..count, do: MemorySource.push(ctx.queue, "x")
    {:ok, messages} = MemorySource.receive(ctx.opened.session, count, 0, hold_ms)
    Enum.map(messages, & &1.handle)
  end

  defp key(opened), do: {opened.module, opened.session}

  test "settles what is asked together in one call, each caller its own answer", ctx do
    [a, b, c] = received(ctx, 3)

    tasks =
      for {handle, verdict} <- [{a, :ack}, {b, {:retry, 0}}, {c, :ack}] do
        Task.async(fn -> Settler.settle(ctx.settler, ctx.opened, handle, verdict) end)
      end

    assert Enum.map(tasks, &Task.await/1) == [:ok, :ok, :ok]
    assert MemorySource.calls(ctx.queue) == [{:settle, 3}]
  end

  test "a settle waits for an extend in flight only when the extend names its message", ctx do
    [named, other] = received(ctx, 2)
    ref = make_ref()

    :sys.replace_state(ctx.settler, fn state ->
      %{
        state
        | tasks: Map.put(state.tasks, ref, {:extend, key(ctx.opened)}),
          extending: %{key(ctx.opened) => MapSet.new([named])}
      }
    end)

    waiting = Task.async(fn -> Settler.settle(ctx.settler, ctx.opened, named, :ack) end)
    assert Settler.settle(ctx.settler, ctx.opened, other, :ack) == :ok
    refute Task.yield(waiting, 200)

    # The extend ends: the settle it held back goes out.
    send(ctx.settler, {ref, {System.monotonic_time(:millisecond), []}})
    assert Task.await(waiting) == :ok
    assert MemorySource.calls(ctx.queue) == [{:settle, 1}, {:settle, 1}]
  end

  test "extends a held message by the short hold, never past the end of its full hold", ctx do
    [long, short] = received(ctx, 2, 1_000)
    at = System.monotonic_time(:millisecond)

    Settler.hold(ctx.settler, ctx.opened, [long], at, at + 3_600_000)
    Settler.hold(ctx.settler, ctx.opened, [short], at, at + 3_000)
    beat_at = System.monotonic_time(:millisecond)
    send(ctx.settler, :beat)

    wait_until(fn -> {:extend, 2} in MemorySource.calls(ctx.queue) end)

    [long_id, short_id] = Enum.map([long, short], &(&1 |> String.split("/") |> hd()))
    now = System.monotonic_time(:millisecond)
    assert MemorySource.visible_at(ctx.queue, long_id) > now + Settler.short_hold_ms() - 2_000
    # The extend asks for what is left of the full hold when the beat runs,
    # and the source counts it from when the call reaches it: the end can
    # pass the full hold by at most the time from the beat to that call.
    assert MemorySource.visible_at(ctx.queue, short_id) <= at + 3_000 + (now - beat_at)
  end

  test "a message whose settle was asked is extended no more", ctx do
    [handle] = received(ctx, 1)
    at = System.monotonic_time(:millisecond)
    Settler.hold(ctx.settler, ctx.opened, [handle], at, at + 3_600_000)
    assert Settler.settle(ctx.settler, ctx.opened, handle, :ack) == :ok

    send(ctx.settler, :beat)
    assert :sys.get_state(ctx.settler).holds == %{}
    refute Enum.any?(MemorySource.calls(ctx.queue), &match?({:extend, _n}, &1))
  end

  test "ends when its owner ends, a normal stop included" do
    test = self()

    owner =
      spawn(fn ->
        {:ok, settler} = Settler.start_link("owner-test")
        send(test, {:settler, settler})
        receive do: (:stop -> :ok)
      end)

    assert_receive {:settler, settler}
    ref = Process.monitor(settler)
    send(owner, :stop)
    assert_receive {:DOWN, ^ref, :process, ^settler, :normal}, 1_000
  end

  test "a caller finds a settler started again under the same name", ctx do
    [handle] = received(ctx, 1)
    name = Settler.name(self())
    Process.unlink(ctx.settler)
    Process.exit(ctx.settler, :kill)

    caller = Task.async(fn -> Settler.settle(name, ctx.opened, handle, :ack) end)
    Process.sleep(100)
    {:ok, _again} = start_again()

    assert Task.await(caller) == :ok
  end

  # The registry may still hold the killed settler's name for a moment.
  defp start_again(tries \\ 20) do
    case Settler.start_link("again") do
      {:error, {:already_registered, _old}} when tries > 0 ->
        Process.sleep(5)
        start_again(tries - 1)

      started ->
        started
    end
  end

  # Polls a boolean; unlike TestHelpers.assert_eventually, which needs an assert.
  defp wait_until(check, tries \\ 100) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("never got there")
      true -> Process.sleep(10) && wait_until(check, tries - 1)
    end
  end
end

defmodule AlterneraProxy.PluginWasmFramework.SlotsTest do
  # Each test runs its own limit, apart from the node's.
  use ExUnit.Case, async: true

  alias AlterneraProxy.PluginWasmFramework.Slots

  setup do
    server = start_supervised!({Slots, name: nil, limit: 1})
    %{server: server}
  end

  test "a request past the limit waits until its deadline", %{server: server} do
    assert {:ok, _slot} = Slots.acquire(self(), :tenant, soon(200), server)
    started = now()
    assert :busy = Slots.acquire(self(), :tenant, soon(50), server)
    assert now() - started >= 50
  end

  test "a released slot goes to the request waiting", %{server: server} do
    assert {:ok, slot} = Slots.acquire(self(), :tenant, soon(200), server)
    test = self()

    waiter =
      spawn(fn -> send(test, {:waited, Slots.acquire(self(), :tenant, soon(1_000), server)}) end)

    Process.sleep(20)
    Slots.release(slot, server)
    assert_receive {:waited, {:ok, _slot}}, 1_000
    refute Process.alive?(waiter)
  end

  test "a slot whose owner exits is given back", %{server: server} do
    owner = spawn(fn -> Process.sleep(:infinity) end)
    assert {:ok, _slot} = Slots.acquire(owner, :tenant, soon(200), server)
    assert :busy = Slots.acquire(self(), :tenant, soon(20), server)
    Process.exit(owner, :kill)
    assert {:ok, _slot} = Slots.acquire(self(), :tenant, soon(1_000), server)
  end

  test "a request that gave up holds nothing", %{server: server} do
    assert {:ok, slot} = Slots.acquire(self(), :tenant, soon(200), server)
    assert :busy = Slots.acquire(self(), :tenant, soon(20), server)
    Slots.release(slot, server)
    assert {:ok, _slot} = Slots.acquire(self(), :tenant, soon(1_000), server)
    refute_received {_slot, :granted}
  end

  test "a freed slot goes to the waiting tenant holding the fewest" do
    server = start_supervised!({Slots, name: nil, limit: 2}, id: :two)
    test = self()

    # Tenant a holds both slots; a waits for a third, then b asks.
    assert {:ok, first} = Slots.acquire(self(), :a, soon(1_000), server)
    assert {:ok, _second} = Slots.acquire(self(), :a, soon(1_000), server)

    waiting = fn tenant ->
      spawn(fn -> send(test, {:granted, tenant, Slots.acquire(test, tenant, soon(1_000), server)}) end)
    end

    waiting.(:a)
    Process.sleep(20)
    waiting.(:b)
    Process.sleep(20)

    # b holds none, a holds two: b goes first although a asked earlier.
    Slots.release(first, server)
    assert_receive {:granted, :b, {:ok, _slot}}, 1_000
    refute_received {:granted, :a, _}
    assert GenServer.call(server, :holding) == %{a: 1, b: 1}
  end

  test "a lone tenant takes every slot" do
    server = start_supervised!({Slots, name: nil, limit: 3}, id: :three)

    for _n <- 1..3, do: assert({:ok, _slot} = Slots.acquire(self(), :a, soon(200), server))
    assert GenServer.call(server, :holding) == %{a: 3}
  end

  test "a limit that changes applies from the next request on" do
    limit = :counters.new(1, [])
    :counters.put(limit, 1, 1)
    follow = fn -> :counters.get(limit, 1) end
    server = start_supervised!({Slots, name: nil, follow: follow}, id: :follow)

    assert {:ok, first} = Slots.acquire(self(), :a, soon(200), server)
    assert :busy = Slots.acquire(self(), :a, soon(20), server)

    :counters.put(limit, 1, 2)
    assert {:ok, _second} = Slots.acquire(self(), :a, soon(200), server)

    # Lowered under what is held: nothing more until the count is under it.
    :counters.put(limit, 1, 1)
    Slots.release(first, server)
    assert :busy = Slots.acquire(self(), :a, soon(20), server)
  end

  defp soon(ms), do: now() + ms
  defp now, do: System.monotonic_time(:millisecond)
end

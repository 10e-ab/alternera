defmodule AlterneraProxy.PluginWasmFramework.SlotsTest do
  # Each test runs its own limit, apart from the node's.
  use ExUnit.Case, async: true

  alias AlterneraProxy.PluginWasmFramework.Runtime.Wasmex.Slots

  setup do
    server = start_supervised!({Slots, name: nil, limit: 1})
    %{server: server}
  end

  test "a request past the limit waits until its deadline", %{server: server} do
    assert {:ok, _slot} = Slots.acquire(self(), soon(200), server)
    started = now()
    assert :busy = Slots.acquire(self(), soon(50), server)
    assert now() - started >= 50
  end

  test "a released slot goes to the request waiting", %{server: server} do
    assert {:ok, slot} = Slots.acquire(self(), soon(200), server)
    test = self()

    waiter =
      spawn(fn -> send(test, {:waited, Slots.acquire(self(), soon(1_000), server)}) end)

    Process.sleep(20)
    Slots.release(slot, server)
    assert_receive {:waited, {:ok, _slot}}, 1_000
    refute Process.alive?(waiter)
  end

  test "a slot whose owner exits is given back", %{server: server} do
    owner = spawn(fn -> Process.sleep(:infinity) end)
    assert {:ok, _slot} = Slots.acquire(owner, soon(200), server)
    assert :busy = Slots.acquire(self(), soon(20), server)
    Process.exit(owner, :kill)
    assert {:ok, _slot} = Slots.acquire(self(), soon(1_000), server)
  end

  test "a request that gave up holds nothing", %{server: server} do
    assert {:ok, slot} = Slots.acquire(self(), soon(200), server)
    assert :busy = Slots.acquire(self(), soon(20), server)
    Slots.release(slot, server)
    assert {:ok, _slot} = Slots.acquire(self(), soon(1_000), server)
    refute_received {_slot, :granted}
  end

  defp soon(ms), do: now() + ms
  defp now, do: System.monotonic_time(:millisecond)
end

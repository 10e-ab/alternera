defmodule AlterneraProxy.Testing.MockConcurrencyTest do
  @moduledoc """
  The slots behind a mock's `concurrency_limit`: the limit, the queue in
  arrival order, its size and timeout, and the slots of processes that die.
  Each test runs its own server, so nothing here touches the application's.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.MockConcurrency

  setup do
    server = :"mock_concurrency_#{System.unique_integer([:positive])}"
    start_supervised!({MockConcurrency, name: server})
    {:ok, server: server, test_id: Ecto.UUID.generate()}
  end

  defp mock(test_id, attrs),
    do: Map.merge(%{id: test_id, concurrency_limit: 1, queue_size: 5}, Map.new(attrs))

  # A process that claims a slot, reports the result and holds on until told.
  defp claimant(test, server) do
    parent = self()

    spawn(fn ->
      result = MockConcurrency.acquire(test, server)
      send(parent, {:acquired, self(), result})

      receive do
        :release ->
          {:ok, slot, _waited} = result
          MockConcurrency.release(slot, server)
      end
    end)
  end

  defp holding(test, server) do
    pid = claimant(test, server)
    assert_receive {:acquired, ^pid, {:ok, _slot, 0}}
    pid
  end

  defp queued(test, server) do
    before = MockConcurrency.usage(test.id, server).queued
    pid = claimant(test, server)
    await_usage(test.id, server, &(&1.queued == before + 1))
    pid
  end

  defp await_usage(test_id, server, check, tries \\ 200) do
    usage = MockConcurrency.usage(test_id, server)

    cond do
      check.(usage) ->
        usage

      tries == 0 ->
        flunk("usage never settled: #{inspect(usage)}")

      true ->
        receive after: (5 -> await_usage(test_id, server, check, tries - 1))
    end
  end

  test "a mock without a limit never reaches the server" do
    assert {:ok, nil, 0} = MockConcurrency.acquire(%{id: "x"}, :no_such_server)
    assert {:ok, nil, 0} = MockConcurrency.acquire(%{id: "x", concurrency_limit: nil}, :no_such)
    assert :ok = MockConcurrency.release(nil, :no_such_server)
  end

  test "answers up to the limit at once", %{server: server, test_id: id} do
    test = mock(id, concurrency_limit: 3, queue_size: 0)
    for _ <- 1..3, do: holding(test, server)

    assert {:over_limit, :queue_full, 0} = MockConcurrency.acquire(test, server)
    assert %{active: 3, queued: 0} = MockConcurrency.usage(id, server)
  end

  test "a released slot goes to the longest waiter", %{server: server, test_id: id} do
    test = mock(id, [])
    holder = holding(test, server)
    first = queued(test, server)
    second = queued(test, server)

    send(holder, :release)
    assert_receive {:acquired, ^first, {:ok, _slot, waited}}
    assert waited > 0
    refute_received {:acquired, ^second, _}

    send(first, :release)
    assert_receive {:acquired, ^second, {:ok, _slot, _waited}}
    assert %{active: 1, queued: 0} = MockConcurrency.usage(id, server)
  end

  test "past the queue a request is refused at once", %{server: server, test_id: id} do
    test = mock(id, queue_size: 1)
    holding(test, server)
    queued(test, server)

    assert {:over_limit, :queue_full, 0} = MockConcurrency.acquire(test, server)
  end

  test "a wait that runs out is refused and leaves the queue", %{server: server, test_id: id} do
    test = mock(id, queue_timeout_ms: 20)
    holding(test, server)

    assert {:over_limit, :queue_timeout, waited} = MockConcurrency.acquire(test, server)
    assert waited >= 20_000
    assert %{active: 1, queued: 0} = MockConcurrency.usage(id, server)
  end

  test "a killed holder gives its slot to the queue", %{server: server, test_id: id} do
    test = mock(id, [])
    holder = holding(test, server)
    waiter = queued(test, server)

    Process.exit(holder, :kill)

    assert_receive {:acquired, ^waiter, {:ok, _slot, _waited}}
    assert %{active: 1, queued: 0} = MockConcurrency.usage(id, server)
  end

  test "a killed waiter leaves the queue", %{server: server, test_id: id} do
    test = mock(id, [])
    holder = holding(test, server)
    gone = queued(test, server)
    next = queued(test, server)

    Process.exit(gone, :kill)
    await_usage(id, server, &(&1.queued == 1))

    send(holder, :release)
    assert_receive {:acquired, ^next, {:ok, _slot, _waited}}
  end

  test "a limit lowered while busy waits for the holders to drain", %{server: server, test_id: id} do
    wide = mock(id, concurrency_limit: 2)
    first = holding(wide, server)
    second = holding(wide, server)

    narrow = mock(id, concurrency_limit: 1)
    waiter = queued(narrow, server)

    send(first, :release)
    await_usage(id, server, &(&1.active == 1))
    refute_received {:acquired, ^waiter, _}

    send(second, :release)
    assert_receive {:acquired, ^waiter, {:ok, _slot, _waited}}
  end

  test "a slot released twice counts once", %{server: server, test_id: id} do
    test = mock(id, concurrency_limit: 2)
    other = holding(test, server)
    {:ok, slot, 0} = MockConcurrency.acquire(test, server)

    MockConcurrency.release(slot, server)
    MockConcurrency.release(slot, server)

    await_usage(id, server, &(&1.active == 1))
    send(other, :release)
    await_usage(id, server, &(&1.active == 0))
  end

  test "nothing is kept for a mock at rest", %{server: server, test_id: id} do
    {:ok, slot, 0} = MockConcurrency.acquire(mock(id, []), server)
    MockConcurrency.release(slot, server)
    await_usage(id, server, &(&1.active == 0))

    assert %{mocks: mocks, holders: holders, waiters: waiters} = :sys.get_state(server)
    assert {mocks, holders, waiters} == {%{}, %{}, %{}}
  end
end

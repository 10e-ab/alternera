defmodule AlterneraProxy.Proxy.HeldBytesBudgetTest do
  @moduledoc """
  `Proxy.HeldBytesBudget`: the bytes of request and response bodies held
  in memory for pipelines' body steps, summed over the instance. A hold
  that would take the sum past the limit is refused; a claimant that dies
  gives its bytes back. Each test runs its own instance.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.HeldBytesBudget

  @exhausted [:alternera_proxy, :held_bytes_budget, :exhausted]

  defp start_budget(limit) do
    name = :"held_bytes_budget_#{System.unique_integer([:positive])}"
    start_supervised!({HeldBytesBudget, name: name, limit_bytes: limit})
    name
  end

  test "claims count against the limit and release gives them back" do
    budget = start_budget(100)

    assert {:ok, first} = HeldBytesBudget.claim(60, budget)
    assert %{limit_bytes: 100, held_bytes: 60, claims: 1} = HeldBytesBudget.stats(budget)

    assert {:error, :budget_exhausted} = HeldBytesBudget.claim(50, budget)
    assert %{held_bytes: 60, claims: 1} = HeldBytesBudget.stats(budget)

    assert :ok = HeldBytesBudget.release(first)
    assert %{held_bytes: 0, claims: 0} = HeldBytesBudget.stats(budget)
    assert {:ok, _} = HeldBytesBudget.claim(100, budget)
  end

  test "grow/2 adds to a claim, refuses past the limit and release gives all back" do
    budget = start_budget(100)
    {:ok, claim} = HeldBytesBudget.claim(30, budget)

    assert :ok = HeldBytesBudget.grow(claim, 40)
    assert %{held_bytes: 70, claims: 1} = HeldBytesBudget.stats(budget)

    # A step past the limit is refused and the claim keeps what it had.
    assert {:error, :budget_exhausted} = HeldBytesBudget.grow(claim, 31)
    assert %{held_bytes: 70} = HeldBytesBudget.stats(budget)

    assert :ok = HeldBytesBudget.release(claim)
    assert %{held_bytes: 0, claims: 0} = HeldBytesBudget.stats(budget)
  end

  test "grow/2 on a released or uncounted claim counts nothing" do
    budget = start_budget(100)
    {:ok, claim} = HeldBytesBudget.claim(30, budget)
    :ok = HeldBytesBudget.release(claim)

    assert :ok = HeldBytesBudget.grow(claim, 50)
    assert :ok = HeldBytesBudget.grow(nil, 500)
    assert %{held_bytes: 0, claims: 0} = HeldBytesBudget.stats(budget)
  end

  test "claimants/1 names each process holding a claim once" do
    budget = start_budget(100)
    {:ok, _} = HeldBytesBudget.claim(10, budget)
    {:ok, _} = HeldBytesBudget.claim(10, budget)

    assert HeldBytesBudget.claimants(budget) == [self()]
    assert HeldBytesBudget.claimants(:no_such_budget) == []
  end

  test "a release is counted once" do
    budget = start_budget(100)
    {:ok, claim} = HeldBytesBudget.claim(40, budget)

    assert :ok = HeldBytesBudget.release(claim)
    assert :ok = HeldBytesBudget.release(claim)
    assert %{held_bytes: 0} = HeldBytesBudget.stats(budget)
  end

  test "exhaustion emits telemetry" do
    budget = start_budget(10)
    test_pid = self()
    handler = {:held_bytes_budget_test, System.unique_integer()}

    :telemetry.attach(
      handler,
      @exhausted,
      fn _event, measurements, _metadata, _ -> send(test_pid, {:exhausted, measurements}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:error, :budget_exhausted} = HeldBytesBudget.claim(11, budget)
    assert_receive {:exhausted, %{requested_bytes: 11, held_bytes: 0, limit_bytes: 10}}
  end

  test "a claimant that dies gives its bytes back" do
    budget = start_budget(100)
    test_pid = self()

    claimant =
      spawn(fn ->
        {:ok, _} = HeldBytesBudget.claim(70, budget)
        send(test_pid, :claimed)

        receive do
          :stop -> :ok
        end
      end)

    assert_receive :claimed
    assert %{held_bytes: 70} = HeldBytesBudget.stats(budget)

    ref = Process.monitor(claimant)
    send(claimant, :stop)
    assert_receive {:DOWN, ^ref, :process, _, _}

    wait_until(fn -> HeldBytesBudget.stats(budget).held_bytes == 0 end)
    assert %{held_bytes: 0, claims: 0} = HeldBytesBudget.stats(budget)
  end

  test "set_limit/2 replaces the limit and returns the one before" do
    budget = start_budget(100)
    {:ok, _} = HeldBytesBudget.claim(60, budget)

    assert HeldBytesBudget.set_limit(50, budget) == 100
    assert {:error, :budget_exhausted} = HeldBytesBudget.claim(1, budget)
    assert %{limit_bytes: 50, held_bytes: 60} = HeldBytesBudget.stats(budget)
  end

  test "scale_limit/2 puts a share of the limit in force, and set_limit/2 keeps the share" do
    budget = start_budget(1_000)

    assert :ok = HeldBytesBudget.scale_limit(25, budget)

    assert %{limit_bytes: 250, base_limit_bytes: 1_000, scale_percent: 25} =
             HeldBytesBudget.stats(budget)

    assert {:error, :budget_exhausted} = HeldBytesBudget.claim(300, budget)

    assert HeldBytesBudget.set_limit(2_000, budget) == 1_000
    assert %{limit_bytes: 500, base_limit_bytes: 2_000} = HeldBytesBudget.stats(budget)

    assert :ok = HeldBytesBudget.scale_limit(100, budget)
    assert %{limit_bytes: 2_000} = HeldBytesBudget.stats(budget)
    assert {:ok, _claim} = HeldBytesBudget.claim(300, budget)
  end

  test "a scaled budget never turns off" do
    small = start_budget(5)
    assert :ok = HeldBytesBudget.scale_limit(10, small)
    assert %{limit_bytes: 1} = HeldBytesBudget.stats(small)
  end

  test "a budget that is off stays off when scaled" do
    off = start_budget(0)
    assert :ok = HeldBytesBudget.scale_limit(10, off)
    assert %{limit_bytes: 0} = HeldBytesBudget.stats(off)
    assert {:error, :not_running} = HeldBytesBudget.scale_limit(10, :no_such_budget)
  end

  test "a limit of 0 turns the budget off" do
    budget = start_budget(0)
    assert {:ok, claim} = HeldBytesBudget.claim(1_000_000_000, budget)
    assert :ok = HeldBytesBudget.release(claim)
    assert %{limit_bytes: 0, held_bytes: 0} = HeldBytesBudget.stats(budget)
  end

  test "the default limit is a quarter of the system's memory, or the configured value" do
    assert HeldBytesBudget.default_limit_bytes(total_memory: 16_000, configured: nil) == 4_000
    assert HeldBytesBudget.default_limit_bytes(total_memory: 16_000, configured: 123) == 123
    assert HeldBytesBudget.default_limit_bytes(total_memory: 0, configured: nil) == 1_073_741_824
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() ->
        :ok

      attempts > 0 ->
        Process.sleep(10)
        wait_until(fun, attempts - 1)

      true ->
        flunk("condition never held")
    end
  end

  test "set_limit/2 and scale_limit/2 from many processes at once keep the limit in step" do
    budget = start_budget(1_000_000)

    # Each change is made whole by the budget's process, so the limit in
    # force is always the share of the base as set, whatever the order.
    1..200
    |> Enum.map(fn n ->
      Task.async(fn ->
        if rem(n, 2) == 0,
          do: HeldBytesBudget.set_limit(1_000_000 + n, budget),
          else: HeldBytesBudget.scale_limit(Enum.at([10, 25, 50, 100], rem(n, 4)), budget)
      end)
    end)
    |> Task.await_many()

    %{limit_bytes: limit, base_limit_bytes: base, scale_percent: scale} =
      HeldBytesBudget.stats(budget)

    assert limit == div(base * scale, 100)
  end

  test "set_limit/2 raises and scale_limit/2 answers when the budget is not running" do
    assert_raise ArgumentError, fn -> HeldBytesBudget.set_limit(1, :no_such_budget) end
    assert {:error, :not_running} = HeldBytesBudget.scale_limit(10, :no_such_budget)
  end
end

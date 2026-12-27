defmodule Alternera.Proxy.HeldDiskBudgetTest do
  @moduledoc """
  `Proxy.HeldDiskBudget`: the bytes of held bodies' spool files, summed
  over the instance. A file's claim grows as it is written and is refused
  past the limit; it goes back on release, or once the file is gone. Each
  test runs its own instance.
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.HeldDiskBudget

  @exhausted [:alternera, :held_disk_budget, :exhausted]

  defp start_budget(limit, opts \\ []) do
    name = :"held_disk_budget_#{System.unique_integer([:positive])}"

    start_supervised!(
      {HeldDiskBudget, Keyword.merge([name: name, limit_bytes: limit], opts)},
      id: name
    )

    name
  end

  test "a file's claim grows within the limit, and release gives it all back" do
    budget = start_budget(100)

    assert :ok = HeldDiskBudget.grow("/held/a", 40, budget)
    assert :ok = HeldDiskBudget.grow("/held/a", 20, budget)
    assert :ok = HeldDiskBudget.grow("/held/b", 30, budget)
    assert %{limit_bytes: 100, held_bytes: 90, files: 2} = HeldDiskBudget.stats(budget)

    assert {:error, :budget_exhausted} = HeldDiskBudget.grow("/held/b", 20, budget)
    assert %{held_bytes: 90, files: 2} = HeldDiskBudget.stats(budget)

    assert :ok = HeldDiskBudget.release("/held/a", budget)
    assert :ok = HeldDiskBudget.release("/held/a", budget)
    assert %{held_bytes: 30, files: 1} = HeldDiskBudget.stats(budget)
  end

  test "a refused first claim leaves no ledger row" do
    budget = start_budget(10)

    assert {:error, :budget_exhausted} = HeldDiskBudget.grow("/held/a", 11, budget)
    assert %{held_bytes: 0, files: 0} = HeldDiskBudget.stats(budget)
  end

  test "0 is off: every claim succeeds uncounted" do
    budget = start_budget(0)

    assert :ok = HeldDiskBudget.grow("/held/a", 1_000_000, budget)
    assert %{held_bytes: 0, files: 0} = HeldDiskBudget.stats(budget)
  end

  test "a budget that is not running claims nothing and refuses nothing" do
    assert :ok = HeldDiskBudget.grow("/held/a", 10, :no_such_budget)
    assert :ok = HeldDiskBudget.release("/held/a", :no_such_budget)
    assert_raise ArgumentError, fn -> HeldDiskBudget.set_limit(1, :no_such_budget) end
  end

  test "set_limit/2 from many processes at once returns each limit before exactly once" do
    budget = start_budget(0)

    # Each change is made whole by the budget's process: every limit set is
    # returned as the one before by exactly one other call, or is the last.
    # Few of them: each replaces a persistent term, for which the VM scans
    # every process, and 200 took over 5 s on a busy CI runner.
    befores =
      1..20
      |> Enum.map(fn n -> Task.async(fn -> HeldDiskBudget.set_limit(n, budget) end) end)
      |> Task.await_many()

    %{limit_bytes: last} = HeldDiskBudget.stats(budget)
    assert Enum.sort([last | befores]) == Enum.to_list(0..20)
  end

  test "the sweep gives back the claim of a file that is gone" do
    budget = start_budget(1_000, sweep_ms: 20)
    dir = Path.join(System.tmp_dir!(), "held_disk_budget_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    kept = Path.join(dir, "kept")
    gone = Path.join(dir, "gone")
    File.write!(kept, "x")
    File.write!(gone, "x")

    :ok = HeldDiskBudget.grow(kept, 100, budget)
    :ok = HeldDiskBudget.grow(gone, 200, budget)
    File.rm!(gone)

    wait_until(fn -> HeldDiskBudget.stats(budget).held_bytes == 100 end)
    assert %{files: 1} = HeldDiskBudget.stats(budget)
  end

  test "exhaustion emits telemetry" do
    budget = start_budget(10)
    test_pid = self()
    handler = {:held_disk_budget_test, System.unique_integer()}

    :telemetry.attach(
      handler,
      @exhausted,
      fn _event, measurements, _metadata, _ -> send(test_pid, {:exhausted, measurements}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    {:error, :budget_exhausted} = HeldDiskBudget.grow("/held/a", 11, budget)
    assert_receive {:exhausted, %{requested_bytes: 11, held_bytes: 0, limit_bytes: 10}}
  end

  test "the default limit is the setting, else half the free space, else off" do
    assert HeldDiskBudget.default_limit_bytes(configured: 5, free: 100) == 5
    assert HeldDiskBudget.default_limit_bytes(configured: 0, free: 100) == 0
    assert HeldDiskBudget.default_limit_bytes(configured: nil, free: 100) == 50
    assert HeldDiskBudget.default_limit_bytes(configured: nil, free: nil) == 0
  end

  test "the ceiling on one held body is 1 GiB unless set" do
    assert HeldDiskBudget.body_max_bytes() == 1_073_741_824
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end
end

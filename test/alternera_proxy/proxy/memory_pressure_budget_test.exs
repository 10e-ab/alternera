defmodule AlterneraProxy.Proxy.MemoryPressureBudgetTest do
  @moduledoc """
  `Proxy.MemoryPressure`'s side of the held-bytes budget: the share of the
  budget's limit in force for the VM's share of the memory it may use, and
  that memory: the cgroup's limit when it is below the system's total.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.HeldBytesBudget
  alias AlterneraProxy.Proxy.MemoryPressure

  test "the budget's limit falls in tiers as the VM nears its memory" do
    assert MemoryPressure.budget_scale(0) == 100
    assert MemoryPressure.budget_scale(69) == 100
    assert MemoryPressure.budget_scale(70) == 50
    assert MemoryPressure.budget_scale(80) == 25
    assert MemoryPressure.budget_scale(90) == 10
    assert MemoryPressure.budget_scale(150) == 10
  end

  test "the memory the instance may use is the cgroup's limit when it is the lower" do
    assert MemoryPressure.memory_ceiling(2_000, 8_000) == 2_000
    assert MemoryPressure.memory_ceiling(16_000, 8_000) == 8_000
    assert MemoryPressure.memory_ceiling(nil, 8_000) == 8_000
    assert MemoryPressure.memory_ceiling(2_000, 0) == 2_000
    assert MemoryPressure.memory_ceiling(nil, 0) == 0
  end

  test "the poll lowers a budget's limit, and lowers it again after the budget restarts" do
    name = :"memory_pressure_budget_#{System.unique_integer([:positive])}"
    spec = Supervisor.child_spec({HeldBytesBudget, name: name, limit_bytes: 1_000_000}, id: name)
    start_supervised!(spec)

    assert :ok = MemoryPressure.rescale_budget(85, 100, name)
    assert %{limit_bytes: 250_000, scale_percent: 25} = HeldBytesBudget.stats(name)
    assert :unchanged = MemoryPressure.rescale_budget(86, 100, name)

    # A restarted budget starts again at its whole limit; the next poll
    # finds it there and lowers it again.
    :ok = stop_supervised(name)
    start_supervised!(spec)
    assert %{scale_percent: 100} = HeldBytesBudget.stats(name)
    assert :ok = MemoryPressure.rescale_budget(85, 100, name)
    assert %{limit_bytes: 250_000, scale_percent: 25} = HeldBytesBudget.stats(name)

    assert :ok = MemoryPressure.rescale_budget(10, 100, name)
    assert %{limit_bytes: 1_000_000, scale_percent: 100} = HeldBytesBudget.stats(name)
  end
end

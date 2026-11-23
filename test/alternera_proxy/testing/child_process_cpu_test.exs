defmodule AlterneraProxy.Testing.ChildProcessCpuTest do
  @moduledoc """
  `ChildProcessCpu` reads the CPU of the BEAM's descendant OS processes; a
  `/proc/<pid>/stat` line gives its parent and its user plus system ticks,
  whatever the command name holds.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.ChildProcessCpu

  test "a stat line gives the parent and the ticks" do
    line = "4242 (java) S 77 4242 4242 0 -1 4194560 1 0 0 0 200 80 0 0 20 0 30 0"
    assert ChildProcessCpu.parse_stat(line) == {77, 280}
  end

  test "a command name with spaces and parentheses is skipped whole" do
    line = "9 (my (odd) name) R 12 9 9 0 -1 0 0 0 0 0 5 6 0 0 20 0 1 0"
    assert ChildProcessCpu.parse_stat(line) == {12, 11}
  end

  test "a line without a command name reads as nothing" do
    assert ChildProcessCpu.parse_stat("garbage") == nil
  end

  test "reading the node's children gives a count and a time" do
    case ChildProcessCpu.read() do
      nil -> :ok
      %{cpu_ms: ms, processes: n} -> assert ms >= 0 and n >= 0
    end
  end
end

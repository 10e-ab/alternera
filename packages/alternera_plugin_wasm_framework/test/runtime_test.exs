defmodule AlterneraProxy.PluginWasmFramework.RuntimeTest do
  @moduledoc """
  `Runtime.Wasmex` over the test guest: the cases every runtime keeps
  (`RuntimeCases`), and what is wasmex's own.
  """
  use ExUnit.Case, async: true

  use AlterneraProxy.PluginWasmFramework.RuntimeCases,
    runtime: AlterneraProxy.PluginWasmFramework.Runtime.Wasmex

  test "the worker stops when its caller dies during a host call", %{prepared: prepared} do
    test = self()

    host = %{
      state: nil,
      call: fn _op, _arg, state ->
        # The worker monitors its caller: it is the one process watching.
        {:monitored_by, [worker]} = Process.info(self(), :monitored_by)
        send(test, {:in_host, self(), worker})
        Process.sleep(:infinity)
        {{:ok, "[]"}, state}
      end,
      body: fn _which, _offset, _len, state -> {:none, state} end
    }

    caller = spawn(fn -> call(prepared, ~s(host kit.op []), @limits, host) end)
    assert_receive {:in_host, ^caller, worker}, 2_000
    watch = Process.monitor(worker)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^watch, :process, ^worker, _reason}, 1_000
  end
end

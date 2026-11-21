defmodule AlterneraProxy.PluginWasmFramework.RuntimeTest do
  @moduledoc """
  `Runtime.Wasmex` over the test guest: a fresh instance per call, host
  calls served in the calling process, the time and memory limits, and
  nothing left in the caller's mailbox after a call that ran out of time.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.PluginWasmFramework.Frame
  alias AlterneraProxy.PluginWasmFramework.Modules
  alias AlterneraProxy.PluginWasmFramework.Runtime
  alias AlterneraProxy.PluginWasmFramework.Runtime.Wasmex, as: WasmexRuntime

  @wasm_path Path.expand("fixtures/test_guest.wasm", __DIR__)
  @limits %{timeout_ms: 2_000, memory_bytes: 32 * 1_048_576}

  setup_all do
    {:ok, module} = Modules.load(@wasm_path, WasmexRuntime)
    %{prepared: module.prepared}
  end

  defp call(prepared, source, limits \\ @limits, host \\ Runtime.no_host()) do
    {:ok, frame} = Frame.request(source, %{})
    WasmexRuntime.call(prepared, "alternera_run", frame, limits, host)
  end

  test "the fixture is the build its checksum names" do
    [sum | _] = File.read!(@wasm_path <> ".sha256") |> String.split()
    assert Modules.digest(File.read!(@wasm_path)) == sum
  end

  test "a module is compiled once per node", %{prepared: prepared} do
    assert {:ok, %{prepared: ^prepared}} = Modules.load(@wasm_path, WasmexRuntime)
  end

  test "a call answers its reply and the memory it used", %{prepared: prepared} do
    {{:ok, reply}, stats, nil} = call(prepared, "return hi")
    assert {:returned, {:raw, "hi"}, nil, %{}} = Frame.decode_reply(reply)
    assert stats.memory_bytes > 0
  end

  test "every call gets a fresh instance", %{prepared: prepared} do
    for _round <- 1..3 do
      {{:ok, reply}, _stats, nil} = call(prepared, "global")
      assert {:returned, {:raw, "fresh"}, nil, %{}} = Frame.decode_reply(reply)
    end
  end

  test "host calls run in the calling process and thread their state", %{prepared: prepared} do
    parent = self()

    host = %{
      state: 0,
      call: fn op, arg, n ->
        send(parent, {:host_call, self(), op, arg})
        {{:ok, ~s(["answer #{n}"])}, n + 1}
      end,
      body: fn _which, _offset, _len, n -> {:none, n} end
    }

    {{:ok, reply}, _stats, 1} = call(prepared, ~s(host kit.op ["x"]), @limits, host)
    assert_received {:host_call, ^parent, "kit.op", ~s(["x"])}
    assert {:returned, {:json, ["answer 0"]}, nil, %{}} = Frame.decode_reply(reply)
  end

  test "a call past its time ends as :timeout and leaves no message behind", %{prepared: prepared} do
    started = System.monotonic_time(:millisecond)
    assert {:timeout, _stats, nil} = call(prepared, "loop", %{@limits | timeout_ms: 100})
    assert System.monotonic_time(:millisecond) - started < 400
    Process.sleep(50)
    refute_received _anything
  end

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

  test "an allocation over the limit is reported by the guest", %{prepared: prepared} do
    {{:ok, reply}, stats, nil} = call(prepared, "grow", %{@limits | memory_bytes: 8 * 1_048_576})
    assert Frame.decode_reply(reply) == :allocation_refused
    assert stats.memory_bytes <= 8 * 1_048_576
  end

  test "a trap is an error", %{prepared: prepared} do
    assert {{:error, {:trap, message}}, _stats, nil} = call(prepared, "trap")
    assert message =~ "unreachable"
  end

  test "a module without the exports is refused" do
    # The smallest module: the magic number and version, nothing else.
    assert {:error, message} = WasmexRuntime.prepare(<<0, "asm", 1, 0, 0, 0>>)
    assert message =~ "alternera_"
  end
end

defmodule AlterneraProxy.PluginWasmFramework.PortRuntimeTest do
  @moduledoc """
  `Runtime.Port` over the test guest: the cases every runtime keeps
  (`RuntimeCases`), and what is the port's own: nested calls on one
  process, a caller killed in mid-call, a host process killed in
  mid-call, and growth claimed against the held-bytes budget.

  Skipped when the host program is not built (`mix alternera.wasm_host`).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.PluginWasmFramework.Runtime.Port.Binary

  if not Binary.available?() do
    @moduletag skip: "the WebAssembly host program is not built: #{elem(Binary.available(), 1)}"
  end

  use AlterneraProxy.PluginWasmFramework.RuntimeCases,
    runtime: AlterneraProxy.PluginWasmFramework.Runtime.Port

  alias AlterneraProxy.PluginWasmFramework.Runtime.Port.Compiler
  alias AlterneraProxy.PluginWasmFramework.Runtime.Port.Pool

  defp os_pid_in_call(prepared) do
    test = self()

    host = %{
      state: nil,
      call: fn _op, _arg, state ->
        [{port, _depth, _state}] = Pool.rows(self())
        {:os_pid, os_pid} = Port.info(port, :os_pid)
        send(test, {:in_host, self(), port, os_pid})
        Process.sleep(:infinity)
        {{:ok, "[]"}, state}
      end,
      body: fn _which, _offset, _len, state -> {:none, state} end
    }

    caller = spawn(fn -> send(test, {:result, call(prepared, ~s(host kit.op []), @limits, host)}) end)
    assert_receive {:in_host, ^caller, port, os_pid}, 2_000
    {caller, port, os_pid}
  end

  test "a nested call runs on the port its caller holds, in the caller's process",
       %{prepared: prepared} do
    test = self()

    host = %{
      state: 0,
      call: fn "kit.op", _arg, n ->
        [{port, _depth, _state}] = Pool.rows(self())
        {{:ok, reply}, _stats, nil} = call(prepared, "return inner")
        send(test, {:nested, port, Pool.rows(self())})
        {:returned, {:raw, text}, nil, %{}} = Frame.decode_reply(reply)
        {{:ok, Jason.encode!([text])}, n + 1}
      end,
      body: fn _which, _offset, _len, n -> {:none, n} end
    }

    {{:ok, reply}, _stats, 1} = call(prepared, ~s(host kit.op []), @limits, host)
    assert {:returned, {:json, ["inner"]}, nil, %{}} = Frame.decode_reply(reply)
    assert_received {:nested, port, [{port, 1, :lendable}]}
  end

  test "a nested call from a task the holder started borrows its port and gives it back",
       %{prepared: prepared} do
    test = self()

    host = %{
      state: nil,
      call: fn "kit.op", _arg, state ->
        holder = self()
        [{port, 1, _state}] = Pool.rows(holder)

        inner =
          Task.async(fn ->
            # `$callers` names the holder: the call borrows its port.
            {:connected, before} = Port.info(port, :connected)
            {{:ok, reply}, _stats, nil} = call(prepared, "return from task")
            send(test, {:borrowed, before})
            reply
          end)
          |> Task.await()

        {:connected, ^holder} = Port.info(port, :connected)
        {:returned, {:raw, text}, nil, %{}} = Frame.decode_reply(inner)
        {{:ok, Jason.encode!([text])}, state}
      end,
      body: fn _which, _offset, _len, state -> {:none, state} end
    }

    {{:ok, reply}, _stats, nil} = call(prepared, ~s(host kit.op []), @limits, host)
    assert {:returned, {:json, ["from task"]}, nil, %{}} = Frame.decode_reply(reply)
    assert_received {:borrowed, _holder}
  end

  test "nested calls go eight deep on one process", %{prepared: prepared} do
    host =
      fn host, depth ->
        %{
          state: nil,
          call: fn "kit.op", _arg, state ->
            source = if depth < 8, do: ~s(host kit.op []), else: "return deepest"
            {{:ok, reply}, _stats, nil} = call(prepared, source, @limits, host.(host, depth + 1))

            text =
              case Frame.decode_reply(reply) do
                {:returned, {:raw, text}, nil, %{}} -> text
                {:returned, {:json, [text]}, nil, %{}} -> text
              end

            {{:ok, Jason.encode!([text])}, state}
          end,
          body: fn _which, _offset, _len, state -> {:none, state} end
        }
      end

    {{:ok, reply}, _stats, nil} = call(prepared, ~s(host kit.op []), @limits, host.(host, 1))
    assert {:returned, {:json, ["deepest"]}, nil, %{}} = Frame.decode_reply(reply)
  end

  test "a caller killed in a host call closes its process, which exits", %{prepared: prepared} do
    {caller, port, os_pid} = os_pid_in_call(prepared)
    watch = Port.monitor(port)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^watch, :port, ^port, _reason}, 1_000
    assert eventually(fn -> not alive?(os_pid) end)
    # Its row goes with its port: nothing is left to lend.
    assert eventually(fn -> Pool.rows(caller) == [] end)
  end

  test "a host process killed in a call answers a trap, and the next call runs",
       %{prepared: prepared} do
    {caller, _port, os_pid} = os_pid_in_call(prepared)
    Compiler.kill(os_pid)
    # The caller is stuck in its host function: free it by killing it,
    # as the runner would at its time left.
    Process.exit(caller, :kill)
    {{:ok, reply}, _stats, nil} = call(prepared, "return after")
    assert {:returned, {:raw, "after"}, nil, %{}} = Frame.decode_reply(reply)
  end

  test "a host process that dies mid-call is a trap, not a hang", %{prepared: prepared} do
    test = self()

    host = %{
      state: nil,
      call: fn _op, _arg, state ->
        [{port, _depth, _state}] = Pool.rows(self())
        {:os_pid, os_pid} = Port.info(port, :os_pid)
        Compiler.kill(os_pid)
        send(test, :killed)
        Process.sleep(100)
        {{:ok, "[]"}, state}
      end,
      body: fn _which, _offset, _len, state -> {:none, state} end
    }

    assert {{:error, {:trap, "the runtime stopped unexpectedly"}}, _stats, nil} =
             call(prepared, ~s(host kit.op []), @limits, host)

    assert_received :killed
  end

  # A port's monitor says `:normal` however its process ended: the holder's
  # line is the one that says what happened, and the pool adds none.
  test "a host process that dies mid-call is logged once, without the monitor's reason",
       %{prepared: prepared} do
    host = %{
      state: nil,
      call: fn _op, _arg, state ->
        [{port, _depth, _state}] = Pool.rows(self())
        {:os_pid, os_pid} = Port.info(port, :os_pid)
        Compiler.kill(os_pid)
        Process.sleep(100)
        {{:ok, "[]"}, state}
      end,
      body: fn _which, _offset, _len, state -> {:none, state} end
    }

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        call(prepared, ~s(host kit.op []), @limits, host)
        # The pool's `:DOWN` comes after the call's answer: a call to the
        # pool returns once it has handled it.
        Pool.stats()
      end)

    assert log =~ "A WebAssembly host process stopped in a call"
    refute log =~ "exited: :normal"
  end

  test "a task whose holder's guest is running gets a process of its own, not the holder's",
       %{prepared: prepared} do
    test = self()

    # Started by this process (`$callers` names it), while its own call
    # below runs a guest that loops, never parked in a host call.
    task =
      Task.async(fn ->
        Process.sleep(100)
        [{port, 1, :busy}] = Pool.rows(test)
        {call(prepared, "return beside"), port}
      end)

    assert {:timeout, _stats, nil} = call(prepared, "loop", %{@limits | timeout_ms: 400})
    {{{:ok, reply}, _stats, nil}, _holders_port} = Task.await(task)
    assert {:returned, {:raw, "beside"}, nil, %{}} = Frame.decode_reply(reply)
  end

  test "a host function that raises kills its process, and the error goes on",
       %{prepared: prepared} do
    test = self()

    host = %{
      state: nil,
      call: fn _op, _arg, _state ->
        [{port, _depth, _state}] = Pool.rows(self())
        {:os_pid, os_pid} = Port.info(port, :os_pid)
        send(test, {:os_pid, os_pid})
        raise "host function failed"
      end,
      body: fn _which, _offset, _len, state -> {:none, state} end
    }

    assert_raise RuntimeError, "host function failed", fn ->
      call(prepared, ~s(host kit.op []), @limits, host)
    end

    assert_received {:os_pid, os_pid}
    assert eventually(fn -> not alive?(os_pid) end)
    assert Pool.rows(self()) == []

    {{:ok, reply}, _stats, nil} = call(prepared, "return after")
    assert {:returned, {:raw, "after"}, nil, %{}} = Frame.decode_reply(reply)
  end

  test "a host call that ends past the deadline is a time-out, and its process lives",
       %{prepared: prepared} do
    test = self()

    host = %{
      state: nil,
      call: fn _op, _arg, state ->
        [{port, _depth, _state}] = Pool.rows(self())
        {:os_pid, os_pid} = Port.info(port, :os_pid)
        send(test, {:os_pid, os_pid})
        # Past the deadline and the 250 ms backstop after it.
        Process.sleep(1_200)
        {{:ok, "[]"}, state}
      end,
      body: fn _which, _offset, _len, state -> {:none, state} end
    }

    # A process already started and the module loaded, so the budget below
    # goes to the call, not to a slow runner's start.
    {{:ok, _reply}, _stats, nil} = call(prepared, "return warm")

    assert {:timeout, _stats, nil} =
             call(prepared, ~s(host kit.op []), %{@limits | timeout_ms: 600}, host)

    assert_received {:os_pid, os_pid}
    assert alive?(os_pid)
  end

  test "a borrower that outlives its host call keeps the port until it ends, parked or not",
       %{prepared: prepared} do
    test = self()

    # The task's guest parks in a host call of its own while the holder's
    # host call has already returned: the holder must not take the port
    # back (the host would hand its answer to the task's guest).
    task_host = %{
      state: nil,
      call: fn _op, _arg, state ->
        send(test, :task_parked)
        Process.sleep(300)
        {{:ok, ~s(["task"])}, state}
      end,
      body: fn _which, _offset, _len, state -> {:none, state} end
    }

    host = %{
      state: nil,
      call: fn _op, _arg, state ->
        # Not awaited, as an Async step's task outlives what started it.
        Task.start(fn ->
          send(test, {:task, call(prepared, ~s(host kit.op []), @limits, task_host)})
        end)

        assert_receive :task_parked, 2_000
        {{:ok, ~s(["holder"])}, state}
      end,
      body: fn _which, _offset, _len, state -> {:none, state} end
    }

    {{:ok, reply}, _stats, nil} = call(prepared, ~s(host kit.op []), @limits, host)
    assert {:returned, {:json, ["holder"]}, nil, %{}} = Frame.decode_reply(reply)
    assert_receive {:task, {{:ok, task_reply}, _stats, nil}}, 2_000
    assert {:returned, {:json, ["task"]}, nil, %{}} = Frame.decode_reply(task_reply)
  end

  test "each prepare has a file of its own, so discarding one leaves the others",
       %{prepared: prepared} do
    {:ok, again} = Runtime.Port.prepare(File.read!(@wasm_path))
    assert again.path != prepared.path
    :ok = Runtime.Port.discard(again)
    refute File.exists?(again.path)
    assert File.exists?(prepared.path)
  end

  test "a port is lent no deeper than the instances its process holds" do
    port = Port.open({:spawn, "cat"}, [:binary])
    Pool.hold(port)
    deepest = Binary.instances()

    try do
      for depth <- 1..(deepest - 1) do
        :ok = Pool.lend(self(), port, depth)
        next = depth + 1
        assert {:ok, _holder, ^port, ^next} = Pool.held_port()
      end

      :ok = Pool.lend(self(), port, deepest)
      assert Pool.held_port() == :none
    after
      Pool.unhold(port)
      Port.close(port)
    end
  end

  defp alive?(os_pid), do: Compiler.alive_pid?(os_pid)

  defp eventually(check, tries \\ 50) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(check, tries - 1)
    end
  end
end

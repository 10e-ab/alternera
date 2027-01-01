defmodule Alternera.StepWaitTest do
  @moduledoc "The waits of a step in a connection's process end with its time (`Alternera.StepWait`)."
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.StepWait
  alias Alternera.StepWait.TimeoutError

  defmodule Slow do
    use GenServer
    def init(state), do: {:ok, state}

    def handle_call({:after, ms}, _from, state) do
      Process.sleep(ms)
      {:reply, :answered, state}
    end
  end

  # The test config turns logs off; these levels are this module's alone.
  setup_all do
    Logger.put_module_level(StepWait, :error)
    on_exit(fn -> Logger.delete_module_level(StepWait) end)
  end

  defp nothing_left(wait_ms \\ 150) do
    refute_receive _any, wait_ms
    assert Process.info(self(), :monitors) == {:monitors, []}
  end

  test "outside a step it runs in place, with the caller's own timeout" do
    assert StepWait.run(fn -> self() end) == self()
    server = start_supervised!({Slow, nil} |> spec())
    assert StepWait.call(server, {:after, 0}, 1_000) == :answered
    assert {:timeout, _} = catch_exit(StepWait.call(server, {:after, 50}, 5))
  end

  test "a wait is stopped when the time is up, and leaves nothing behind" do
    test = self()

    log =
      capture_log(fn ->
        assert_raise TimeoutError, "the step was stopped after 30 ms", fn ->
          StepWait.within(30, fn ->
            StepWait.run(fn ->
              Process.sleep(100)
              send(test, :ran_on)
            end)
          end)
        end
      end)

    assert log =~ "30 ms were up"
    nothing_left()
  end

  test "what the waiting code returns, raises, throws or exits with is the caller's" do
    StepWait.within(1_000, fn ->
      assert StepWait.run(fn -> {:ok, 1} end) == {:ok, 1}
      assert StepWait.run(fn -> self() end) != self()

      assert_raise ArgumentError, "no", fn ->
        StepWait.run(fn -> raise ArgumentError, "no" end)
      end

      assert catch_throw(StepWait.run(fn -> throw(:up) end)) == :up
      assert catch_exit(StepWait.run(fn -> exit(:out) end)) == :out
    end)

    nothing_left()
  end

  test "a call waits no longer than the step has, and its late answer is not delivered" do
    server = start_supervised!({Slow, nil} |> spec())

    capture_log(fn ->
      assert_raise TimeoutError, fn ->
        StepWait.within(20, fn -> StepWait.call(server, {:after, 400}, 1_000) end)
      end
    end)

    # Past the answer, which is late by far even on a loaded machine.
    nothing_left(550)

    # The callee's own timeout, when it is the shorter one.
    StepWait.within(1_000, fn ->
      assert {:timeout, _} = catch_exit(StepWait.call(server, {:after, 50}, 5))
      assert StepWait.erpc(node(), :erlang, :abs, [-1], 500) == 1
      assert_raise ErlangError, fn -> StepWait.erpc(node(), Process, :sleep, [100], 5) end
    end)

    capture_log(fn ->
      assert_raise TimeoutError, fn ->
        StepWait.within(20, fn -> StepWait.erpc(node(), Process, :sleep, [100], 500) end)
      end
    end)

    nothing_left()
  end

  test "a step inside another waits no longer than the outer one has left" do
    capture_log(fn ->
      assert_raise TimeoutError, "the step was stopped after 20 ms", fn ->
        StepWait.within(20, fn ->
          StepWait.within(5_000, fn -> StepWait.run(fn -> Process.sleep(2_000) end) end)
        end)
      end
    end)

    nothing_left()
  end

  test "the time is the innermost step's, and ends with it" do
    StepWait.within(1_000, fn ->
      capture_log(fn ->
        assert_raise TimeoutError, fn ->
          StepWait.within(0, fn -> StepWait.run(fn -> Process.sleep(50) end) end)
        end
      end)

      assert StepWait.run(fn -> :ok end) == :ok
    end)

    assert StepWait.run(fn -> self() end) == self()
  end

  defp spec({module, state}),
    do: %{id: module, start: {GenServer, :start_link, [module, state]}}
end

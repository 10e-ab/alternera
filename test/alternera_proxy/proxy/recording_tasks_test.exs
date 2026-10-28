defmodule AlterneraProxy.Proxy.RecordingTasksTest do
  @moduledoc """
  The point of the counter is that shutdown can wait for writes the
  supervision tree cannot see. These assert the two things that makes true:
  a writer is counted for exactly as long as it runs, and `await_drain/1`
  blocks until it stops (and gives up rather than hanging).
  """

  # async: false — asserts on the node-wide RecordingTasks in-flight counter,
  # which any concurrently recording test would move.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.RecordingTasks

  setup do
    RecordingTasks.init()

    # Other processes on the node record too, so assertions are on the DELTA
    # from whatever was running when the test started, never on an absolute.
    # A writer left over from an earlier module is drained first: counted in
    # the baseline, it would finish during the test and every delta would be
    # one short (seen on CI as `in_flight() == baseline` failing with 0 == 1).
    on_exit(fn -> RecordingTasks.await_drain(2_000) end)
    RecordingTasks.await_drain(2_000)

    {:ok, baseline: RecordingTasks.in_flight()}
  end

  defp settle(baseline) do
    # The decrement runs as the writer exits, so a poll beats a fixed sleep.
    Enum.reduce_while(1..100, :running, fn _, _ ->
      if RecordingTasks.in_flight() <= baseline,
        do: {:halt, :drained},
        else: {:cont, Process.sleep(10)}
    end)
  end

  describe "start/1" do
    test "returns Task.start/1's shape so callers can still monitor the pid" do
      assert {:ok, pid} = RecordingTasks.start(fn -> :ok end)
      assert is_pid(pid)

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 1_000

      # `:noproc` when the writer finished before the monitor was set up, which
      # it usually does for a trivial write. Both mean "ran and ended cleanly";
      # asserting `:normal` alone made this flake.
      assert reason in [:normal, :noproc]
    end

    test "counts a writer while it runs and releases it after", %{baseline: baseline} do
      test_pid = self()

      {:ok, writer} =
        RecordingTasks.start(fn ->
          send(test_pid, :started)

          receive do
            :finish -> :ok
          end
        end)

      assert_receive :started, 1_000
      assert RecordingTasks.in_flight() == baseline + 1

      ref = Process.monitor(writer)
      send(writer, :finish)
      assert_receive {:DOWN, ^ref, :process, ^writer, :normal}, 1_000

      assert settle(baseline) == :drained
      assert RecordingTasks.in_flight() == baseline
    end

    test "releases the slot even when the write raises", %{baseline: baseline} do
      # A raising writer must not leak a slot — otherwise one bad row makes
      # every later shutdown wait out the full budget.
      {:ok, pid} = RecordingTasks.start(fn -> raise "boom" end)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000

      assert settle(baseline) == :drained
      assert RecordingTasks.in_flight() == baseline
    end

    test "propagates $callers, which the Ecto sandbox resolves ownership by" do
      test_pid = self()

      {:ok, _} =
        RecordingTasks.start(fn -> send(test_pid, {:callers, Process.get(:"$callers")}) end)

      assert_receive {:callers, callers}, 1_000
      assert is_list(callers)
      assert test_pid in callers
    end
  end

  describe "await_drain/1" do
    test "returns once the writer finishes, reporting how long it waited", %{baseline: baseline} do
      test_pid = self()

      {:ok, _} =
        RecordingTasks.start(fn ->
          send(test_pid, :started)
          Process.sleep(150)
        end)

      assert_receive :started, 1_000
      assert RecordingTasks.in_flight() == baseline + 1

      assert {:ok, waited} = RecordingTasks.await_drain(5_000)
      assert waited >= 100
      assert RecordingTasks.in_flight() == baseline
    end

    test "gives up rather than hanging on a writer that outlives the budget", %{
      baseline: baseline
    } do
      test_pid = self()

      {:ok, writer} =
        RecordingTasks.start(fn ->
          send(test_pid, :started)

          receive do
            :finish -> :ok
          end
        end)

      assert_receive :started, 1_000

      assert {:timeout, running} = RecordingTasks.await_drain(120)
      assert running >= 1

      # Released normally rather than killed. An untrappable kill leaks the
      # slot for the life of the node — the caveat RecordingTasks documents —
      # and since in_flight/0 is global, every later await_drain here would
      # then wait out its whole budget. Proven by writing it that way first.
      send(writer, :finish)
      assert settle(baseline) == :drained
    end

    test "is immediate when nothing is running" do
      {:ok, _} = RecordingTasks.await_drain(5_000)
      assert {:ok, waited} = RecordingTasks.await_drain(5_000)
      assert waited < 100
    end
  end

  describe "enter/0 and leave/1" do
    test "count a caller-spawned writer, as ConnectionRecorder's writers do", %{
      baseline: baseline
    } do
      slot = RecordingTasks.enter()
      assert RecordingTasks.in_flight() == baseline + 1

      assert :ok = RecordingTasks.leave(slot)
      assert RecordingTasks.in_flight() == baseline
    end

    test "a nil slot (table missing) is a no-op rather than a crash" do
      assert :ok = RecordingTasks.leave(nil)
    end
  end
end

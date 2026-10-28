defmodule AlterneraProxy.Proxy.RecordingDrainBarrierTest do
  @moduledoc """
  The barrier is only ever exercised at shutdown, so the thing most likely to
  rot is its POSITION: it has to terminate before the buffers, which in OTP
  means starting after them. A refactor that tidies the child list would break
  that silently — the rows would still be written, into a table nobody drains
  again. The ordering assertion here is the guard.
  """

  # async: false — drives the node-wide RecordingTasks counter and the real
  # barrier process, which other recording tests would count against.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.RecordingAndCleanupSupervisor
  alias AlterneraProxy.Proxy.RecordingDrainBarrier
  alias AlterneraProxy.Proxy.RecordingTasks

  describe "placement in the recording island" do
    test "starts after every buffer, so it terminates before them" do
      assert {:ok, {_flags, children}} =
               RecordingAndCleanupSupervisor.init(:ok)

      ids = Enum.map(children, &child_id/1)

      assert RecordingDrainBarrier in ids,
             "the barrier is not in the island at all — shutdown no longer waits for writers"

      barrier_at = Enum.find_index(ids, &(&1 == RecordingDrainBarrier))

      buffers =
        [
          AlterneraProxy.Proxy.ExchangeBuffer,
          AlterneraProxy.Proxy.WebSocketMessageBuffer,
          AlterneraProxy.Proxy.WebSocketSessionBuffer,
          AlterneraProxy.Testing.TestExecutionBuffer
        ]
        |> Enum.filter(&(&1 in ids))

      # Not an empty check by accident: the exchange buffer is config-gated and
      # the test env switches it off, so at least the three always-on ones must
      # be here or this test is asserting nothing.
      assert length(buffers) >= 3

      for buffer <- buffers do
        buffer_at = Enum.find_index(ids, &(&1 == buffer))

        assert barrier_at > buffer_at,
               "#{inspect(buffer)} starts at #{buffer_at} and the barrier at #{barrier_at}. " <>
                 "Children terminate in REVERSE start order, so the barrier must start LAST " <>
                 "to stop FIRST — otherwise it waits for writers after the buffers have " <>
                 "already drained, and their rows are written into a table nobody reads."
      end
    end

    test "is given a shutdown budget long enough to actually wait" do
      %{shutdown: shutdown} = RecordingDrainBarrier.child_spec([])

      assert shutdown >= RecordingTasks.default_drain_ms(),
             "the supervisor would kill the barrier mid-wait, making the wait pointless"
    end

    test "traps exits, or terminate/2 would never run" do
      # Already running under the application's island in this env.
      pid = Process.whereis(RecordingDrainBarrier)
      assert is_pid(pid), "the barrier is not running — it left the supervision tree"

      assert {:trap_exit, true} = Process.info(pid, :trap_exit)
    end
  end

  describe "terminate/2" do
    setup do
      RecordingTasks.init()
      on_exit(fn -> RecordingTasks.await_drain(2_000) end)
      :ok
    end

    test "returns promptly when no writer is running" do
      {us, _} = :timer.tc(fn -> RecordingDrainBarrier.terminate(:shutdown, %{}) end)
      assert us < 200_000
    end

    test "waits for an in-flight writer before letting shutdown proceed" do
      test_pid = self()

      {:ok, _} =
        RecordingTasks.start(fn ->
          send(test_pid, :started)
          Process.sleep(200)
          send(test_pid, :write_finished)
        end)

      assert_receive :started, 1_000

      RecordingDrainBarrier.terminate(:shutdown, %{})

      # The write completed BEFORE terminate/2 returned — which is the whole
      # contract: the buffers only drain after this returns.
      assert_received :write_finished
    end
  end

  defp child_id(module) when is_atom(module), do: module
  defp child_id({module, _opts}) when is_atom(module), do: module
  defp child_id(%{id: id}), do: id
end

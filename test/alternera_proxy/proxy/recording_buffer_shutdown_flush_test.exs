defmodule AlterneraProxy.Proxy.RecordingBufferShutdownFlushTest do
  @moduledoc """
  The four recording buffers flush their ETS tables in `terminate/2`. That
  callback only runs for a supervisor `:shutdown` if the process traps exits;
  none of them did, so a clean SIGTERM lost whatever was still buffered and
  the "flush on shutdown" code was unreachable.

  Pins (a) that every buffer traps exits and carries a drain-sized child
  spec, and (b) end to end for the simplest writer, that a parent-sent
  `:shutdown` lands the buffered row in the database before the process
  exits.
  """
  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import Ecto.Query

  alias AlterneraProxy.Pipelines.ExecutionBuffer
  alias AlterneraProxy.Proxy.ExchangeBuffer
  alias AlterneraProxy.Proxy.RecordingAndCleanupSupervisor
  alias AlterneraProxy.Proxy.RecordingBufferTables
  alias AlterneraProxy.Proxy.WebSocketMessageBuffer
  alias AlterneraProxy.Proxy.WebSocketSessionBuffer
  alias AlterneraProxy.Testing.TestExecutionBuffer
  alias AlterneraProxy.TrafficRepo

  @buffers [
    ExchangeBuffer,
    ExecutionBuffer,
    WebSocketMessageBuffer,
    WebSocketSessionBuffer,
    TestExecutionBuffer
  ]

  describe "every buffer" do
    test "declares a child spec with the shared shutdown budget, not the 5s default" do
      for mod <- @buffers do
        spec = mod.child_spec([])

        assert spec.shutdown == RecordingBufferTables.shutdown_budget_ms(),
               "#{inspect(mod)} child_spec shutdown is #{inspect(spec.shutdown)}"

        assert spec.shutdown > 5_000
      end
    end

    test "traps exits once started" do
      # ExchangeBuffer is switched off in the test env; the other three run
      # under the app tree. Assert on whichever instances are alive.
      running = for mod <- @buffers, pid = Process.whereis(mod), is_pid(pid), do: {mod, pid}
      assert running != []

      for {mod, pid} <- running do
        assert Process.info(pid, :trap_exit) == {:trap_exit, true},
               "#{inspect(mod)} does not trap exits — terminate/2 cannot run on :shutdown"
      end
    end
  end

  describe "TestExecutionBuffer on a parent :shutdown" do
    setup do
      # Replace the app-supervised instance with one whose parent is this
      # test, so a `Process.exit(pid, :shutdown)` from here is the same
      # parent-EXIT a supervisor sends. The app instance is restored after.
      :ok = Supervisor.terminate_child(RecordingAndCleanupSupervisor, TestExecutionBuffer)

      on_exit(fn ->
        Supervisor.restart_child(RecordingAndCleanupSupervisor, TestExecutionBuffer)
      end)

      Process.flag(:trap_exit, true)
      {:ok, pid} = TestExecutionBuffer.start_link(flush_interval: 60_000)
      %{pid: pid}
    end

    test "flushes the buffered row before exiting", %{pid: pid} do
      test_pid = self()
      # test_executions carries no foreign keys (dropped when the table was
      # partitioned), so fresh ids need no parent rows.
      execution = %{
        test_id: Ecto.UUID.generate(),
        tenant_id: Ecto.UUID.generate(),
        execution_type: "mock",
        execution_result: "success"
      }

      :ok =
        TestExecutionBuffer.record_async(execution, fn id, _data ->
          send(test_pid, {:landed, id})
        end)

      assert :ets.info(:test_execution_buffer, :size) >= 1

      Process.exit(pid, :shutdown)
      assert_receive {:EXIT, ^pid, :shutdown}, 5_000

      # terminate/2 ran: the row is durable and its broadcast fired.
      assert_receive {:landed, record_id}, 1_000
      assert execution_count(record_id) == 1
    end
  end

  defp execution_count(id) do
    TrafficRepo.one(
      from(e in "test_executions",
        where: e.id == type(^id, :binary_id),
        select: count()
      )
    )
  end
end

defmodule Alternera.Pipelines.ExecutionBufferWatermarkTest do
  @moduledoc """
  The execution buffer's watermark (`Proxy.RecordingWatermark`, the two
  node-wide marks and no tenant share): `enqueue/1` queues its records and
  then holds the caller, above high water, until the drain has brought the
  table down to low water. The records are in the table before the wait,
  so nothing is shed.
  """
  # async: false — a named flusher, a shared table and the marks in the
  # application environment, all global.
  use ExUnit.Case, async: false

  alias Alternera.Pipelines.ExecutionBuffer

  @table :pipeline_execution_buffer

  setup do
    previous = Application.get_env(:alternera, :pipeline_execution_buffer, [])

    Application.put_env(
      :alternera,
      :pipeline_execution_buffer,
      Keyword.merge(previous, high_water_rows: 3, low_water_rows: 1)
    )

    on_exit(fn ->
      Application.put_env(:alternera, :pipeline_execution_buffer, previous)
      :ets.delete_all_objects(@table)
    end)

    :ets.delete_all_objects(@table)

    # Passes only when the test sends one, so the fillers (which a pass
    # would quarantine, being no executions) never meet a drain.
    Process.flag(:trap_exit, true)
    {:ok, pid} = ExecutionBuffer.start_link(flush_interval_ms: 60_000)

    # Stopped even when the setup fails below: a flusher left running holds
    # the name, and every later test's start fails `:already_started`.
    on_exit(fn ->
      try do
        GenServer.stop(pid)
      catch
        :exit, _gone -> :ok
      end
    end)

    await_first_pass(pid)

    %{pid: pid}
  end

  test "a producer below high water is not held" do
    # Above low water, far below high water. The table is the node's own,
    # and a pipeline run outside this test (a process another module left
    # running) can add a row to it: with a high mark of 3, one such row
    # held this producer until a drain the test never sends.
    config = Application.get_env(:alternera, :pipeline_execution_buffer, [])

    Application.put_env(
      :alternera,
      :pipeline_execution_buffer,
      Keyword.put(config, :high_water_rows, 1_000)
    )

    fill(2)
    id = make_ref()

    assert Task.await(Task.async(fn -> ExecutionBuffer.enqueue([%{id: id}]) end), 1_000) == :ok
    assert :ets.member(@table, id)
  end

  test "a producer above high water queues its records and waits for low water", %{pid: pid} do
    fill(3)
    id = make_ref()
    producer = Task.async(fn -> ExecutionBuffer.enqueue([%{id: id}]) end)
    refute Task.yield(producer, 150), "the producer was not held above high water"

    # The records are queued before the wait: waiting sheds nothing.
    assert :ets.member(@table, id)

    # The drain brings the table to low water: the producer is let go.
    :ets.delete_all_objects(@table)
    send(pid, :flush_tick)
    assert Task.await(producer, 1_000) == :ok
    assert %{held_producers: 0} = ExecutionBuffer.stats()
  end

  # The first pass is scheduled at once (`schedule_flush(0)`) and runs when
  # its message arrives, which can be after the test's rows are in: waiting
  # for the idle timer it leaves behind makes the next pass the test's. Up to
  # 10 s: on a loaded CI runner the first pass took longer than 2.
  defp await_first_pass(pid, turns \\ 1_000) do
    case Process.read_timer(:sys.get_state(pid).flush_timer) do
      left when is_integer(left) and left > 10_000 ->
        :ok

      _not_yet when turns > 0 ->
        # No row is this test's yet. One that a process another module left
        # running put in after the setup emptied the table keeps the
        # flusher on its short retry for as long as the row cannot be
        # written, and the long timer waited for here never comes.
        :ets.delete_all_objects(@table)
        Process.sleep(10)
        await_first_pass(pid, turns - 1)

      _not_yet ->
        flunk("the flusher's first pass did not run")
    end
  end

  # Rows no drain pass sees in this test.
  defp fill(count) do
    for _ <- 1..count, do: :ets.insert(@table, {{:filler, make_ref()}, :filler})
    :ok
  end
end

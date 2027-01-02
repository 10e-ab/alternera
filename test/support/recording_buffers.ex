defmodule Alternera.RecordingBuffers do
  @moduledoc """
  Holds the node's recording buffers still for a test of the outage flag.

  Every recording buffer reports to the node's flag
  (`Alternera.Proxy.RecordingOutage`) through
  `RecordingRetry.insert_classified/3`: a flush that lands calls
  `database_up/0`, and one whose pool checkout exits calls `database_down/1`.
  Rows an earlier test left buffered flushed in the middle of the outage
  tests and cleared the outage they had just set; on a loaded runner a
  flush queued behind the test's shared connection set it before the test
  did. A buffer writes in tasks of its own (`RecordingFlusher`), which go on
  when it is suspended, so those are waited for as well.

  A row written without a buffer (a certificate error, an exchange whose
  buffer is not running) goes through the same insert on a
  `RecordingTasks` process, and one an earlier test started clears the flag
  just as well. Those are waited for before the buffers are suspended,
  since they may be handing a buffer their row.
  """

  use Boundary, top_level?: true, check: [in: false, out: false]

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Alternera.Proxy.RecordingTasks

  # A writer an earlier test killed leaks its slot for the life of the node
  # (`RecordingTasks`): the wait is then spent, and the test goes on.
  @drain_ms 2_000

  @buffers [
    Alternera.Proxy.ExchangeBuffer,
    Alternera.Proxy.ConnectionBuffer,
    Alternera.Proxy.WebSocketMessageBuffer,
    Alternera.Proxy.WebSocketSessionBuffer,
    Alternera.Pipelines.ExecutionBuffer,
    Alternera.Testing.TestExecutionBuffer
  ]

  @doc """
  Waits for the recording writers in flight, then suspends every running
  recording buffer but those in `except` until the test exits. Call it from
  `setup`, before the test starts a buffer of its own under one of these names.
  """
  def suspend(except \\ []) do
    RecordingTasks.await_drain(@drain_ms)
    suspended = for name <- @buffers -- except, pid = Process.whereis(name), do: pid
    Enum.each(suspended, &:sys.suspend/1)
    on_exit(fn -> Enum.each(suspended, &resume/1) end)
    suspended |> Enum.flat_map(&write_tasks/1) |> Enum.each(&await_end/1)
    :ok
  end

  @doc "The tasks in which the buffer `pid` is writing now."
  def write_tasks(pid) do
    case Process.info(pid, :links) do
      {:links, links} -> for link <- links, is_pid(link), started_by?(link, pid), do: link
      nil -> []
    end
  end

  # A task names the process that started it first among its callers; the
  # buffer's supervisor, linked too, names nobody.
  defp started_by?(task, pid) do
    case Process.info(task, :dictionary) do
      {:dictionary, dictionary} -> List.first(dictionary[:"$callers"] || []) == pid
      nil -> false
    end
  end

  defp await_end(task) do
    ref = Process.monitor(task)

    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> :ok
    after
      @drain_ms -> Process.demonitor(ref, [:flush])
    end
  end

  # A buffer that stopped meanwhile (its supervisor restarted it) has
  # nothing to resume.
  defp resume(pid) do
    :sys.resume(pid)
  catch
    :exit, _ -> :ok
  end
end

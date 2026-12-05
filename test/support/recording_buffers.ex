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
  did. Suspended between callbacks, a buffer has no flush in flight.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @buffers [
    Alternera.Proxy.ExchangeBuffer,
    Alternera.Proxy.WebsocketMessageBuffer,
    Alternera.Proxy.WebsocketSessionBuffer,
    Alternera.Pipelines.ExecutionBuffer,
    Alternera.Testing.TestExecutionBuffer
  ]

  @doc """
  Suspends every running recording buffer but those in `except` until the
  test exits. Call it from `setup`, before the test starts a buffer of its
  own under one of these names.
  """
  def suspend(except \\ []) do
    suspended = for name <- @buffers -- except, pid = Process.whereis(name), do: pid
    Enum.each(suspended, &:sys.suspend/1)
    on_exit(fn -> Enum.each(suspended, &resume/1) end)
    :ok
  end

  # A buffer that stopped meanwhile (its supervisor restarted it) has
  # nothing to resume.
  defp resume(pid) do
    :sys.resume(pid)
  catch
    :exit, _ -> :ok
  end
end

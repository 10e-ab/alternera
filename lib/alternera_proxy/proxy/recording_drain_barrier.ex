defmodule AlterneraProxy.Proxy.RecordingDrainBarrier do
  @moduledoc """
  Holds the recording island's shutdown open until every in-flight recording
  writer has finished.

  Recording writes run on unlinked processes (`RecordingTasks.start/1`), so the
  supervision tree does not otherwise know to wait for them. This child does
  nothing at all while the node runs — it exists for its `terminate/2`.

  ## Placement (do not move)

  LAST in `RecordingAndCleanupSupervisor`'s child list. Children terminate in
  REVERSE start order, so last-started is first-terminated, and that is the
  order this needs: the writers finish and reach the buffer ETS tables, and
  only then do the buffers terminate and drain those tables to the DB. Move
  this earlier in the list and it would wait AFTER the buffers had already
  drained, so every row it waited for would be written into a table nobody
  reads again — the exact loss it is here to prevent, made slower.

  Everything a writer needs stays alive for the wait: `TrafficRepo` is in the
  application supervisor, and the buffer tables are owned by
  `RecordingBufferTables`, both outside this island.
  """

  use GenServer
  require Logger

  alias AlterneraProxy.Proxy.RecordingTasks

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc false
  # The supervisor must give `terminate/2` at least the drain budget, or it
  # kills this child mid-wait and the wait was pointless. The margin covers
  # the poll interval and the final log line.
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: RecordingTasks.default_drain_ms() + 1_000
    }
  end

  @impl true
  def init(_opts) do
    # Without this the supervisor's shutdown signal kills the process outright
    # and `terminate/2` never runs — the same contract
    # `RecordingBufferTables.draining_child_spec/2` documents for the buffers.
    Process.flag(:trap_exit, true)
    {:ok, %{}}
  end

  @impl true
  def terminate(_reason, state) do
    case RecordingTasks.in_flight() do
      0 ->
        :ok

      running ->
        Logger.info(
          "[recording-shutdown] waiting for #{running} in-flight recording " <>
            "writer(s) before the buffers drain"
        )

        wait(running)
    end

    state
  end

  defp wait(running) do
    case RecordingTasks.await_drain() do
      {:ok, waited_ms} ->
        Logger.info("[recording-shutdown] #{running} writer(s) finished in #{waited_ms}ms")

      {:timeout, still_running} ->
        # Either a writer is genuinely stuck (a DB that never answers) or a
        # counter slot leaked from an untrappable kill. Both are worth a loud
        # line: the rows those writers held are about to be lost, and a leak
        # would otherwise show up only as every shutdown taking the full budget.
        Logger.error(
          "[recording-shutdown] #{still_running} recording writer(s) still running after " <>
            "#{RecordingTasks.default_drain_ms()}ms — their rows are lost. A DB that never " <>
            "answers explains this; so does a writer killed with an untrappable exit, which " <>
            "leaks its slot in RecordingTasks."
        )
    end
  end
end

defmodule ReactiveProxy.Proxy.RecordingBufferTables do
  @moduledoc """
  Owns the ETS tables behind the recording buffers so queued-but-unflushed
  rows survive a buffer GenServer crash (docs/WS_RECORDER_DROP_RETHINK.md).

  Each buffer used to create (and therefore own) its tables in its own
  `init/1` — a crash in a flush loop destroyed every buffered recording row
  along with the process. This process starts before the buffers in
  `ReactiveProxy.Proxy.Supervisor`, creates the tables from each buffer's
  `ets_table_specs/0`, and then does nothing: table lifetime is tied to a
  deliberately logic-free process instead of the crash-prone flush loops.
  The tables are `:public`, so the buffers read/write them without owning
  them, and each buffer drains any leftover rows it finds at init.

  The buffers keep a fallback `create_ets_tables/0` for standalone starts in
  tests; rows then die with the buffer process, which is acceptable there.
  """

  use GenServer

  require Logger

  @buffer_modules [
    ReactiveProxy.Proxy.ExchangeBuffer,
    ReactiveProxy.Proxy.WebSocketMessageBuffer,
    ReactiveProxy.Proxy.WebSocketSessionBuffer,
    ReactiveProxy.Testing.TestExecutionBuffer,
    # L3: per-session recording counters (seq/bytes/messages) — written
    # inline from relay processes, must survive recorder restarts.
    ReactiveProxy.Proxy.WebSocketRecorder,
    # Metrics table written by telemetry handlers that run in the EMITTING
    # process (StreamBuffer's hot path) — must survive metrics-process
    # restarts or the handlers badarg and permanently detach.
    ReactiveProxy.Telemetry.StreamBufferMetrics
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    for module <- @buffer_modules, {name, opts} <- module.ets_table_specs() do
      if :ets.whereis(name) == :undefined do
        :ets.new(name, opts)
      end
    end

    {:ok, %{}}
  end
end

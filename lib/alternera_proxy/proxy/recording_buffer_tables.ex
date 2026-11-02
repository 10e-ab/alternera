defmodule AlterneraProxy.Proxy.RecordingBufferTables do
  @moduledoc """
  Owns the ETS tables behind the recording buffers so queued-but-unflushed
  rows survive a buffer GenServer crash (docs/WS_RECORDER_DROP_RETHINK.md).

  Each buffer used to create (and therefore own) its tables in its own
  `init/1` — a crash in a flush loop destroyed every buffered recording row
  along with the process. This process starts before the buffers in
  `AlterneraProxy.Proxy.Supervisor`, creates the tables from each buffer's
  `ets_table_specs/0`, and then does nothing: table lifetime is tied to a
  deliberately logic-free process instead of the crash-prone flush loops.
  The tables are `:public`, so the buffers read/write them without owning
  them, and each buffer drains any leftover rows it finds at init.

  Ownership is enforced structurally, not by comment: `init/1` raises if a
  table already exists (some other process created it first and would own
  it — its next crash would delete the table under data-plane writers), and
  the buffers call `ensure_tables!/1` from their own `init/1`, which raises
  if a table is missing instead of silently creating (and owning) it.
  Standalone (test) starts must start this process first, e.g.
  `start_supervised(AlterneraProxy.Proxy.RecordingBufferTables)`.
  """

  use GenServer

  alias AlterneraProxy.Proxy.Interceptors.PipelineHook
  alias AlterneraProxy.Proxy.Interceptors.TestHook

  @buffer_modules [
    AlterneraProxy.Proxy.ExchangeBuffer,
    # The shed counts of a database outage, written by producers at the
    # buffers' watermark and read when the database returns.
    AlterneraProxy.Proxy.RecordingOutage,
    AlterneraProxy.Proxy.WebSocketMessageBuffer,
    AlterneraProxy.Proxy.WebSocketSessionBuffer,
    # L3: per-session recording counters (seq/bytes/messages) — written
    # inline from relay processes, must survive recorder restarts.
    AlterneraProxy.Proxy.WebSocketRecorder,
    # Metrics table written by telemetry handlers that run in the EMITTING
    # process (StreamBuffer's hot path) — must survive metrics-process
    # restarts or the handlers badarg and permanently detach.
    AlterneraProxy.Telemetry.StreamBufferMetrics,
    # Connection-row writer ordering: id -> pid of the writer inserting that
    # row, so a close/auth-stamp/flush waits for its insert instead of
    # racing it. Written from short-lived spawned writers on the data plane,
    # so it must outlive every one of them.
    AlterneraProxy.Proxy.ConnectionRecorder
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    {_label, executions, _table} = PipelineHook.recording_buffer()
    {_label, test_executions, _table} = TestHook.recording_buffer()

    for module <- [executions, test_executions | @buffer_modules],
        {name, opts} <- module.ets_table_specs() do
      case :ets.whereis(name) do
        :undefined ->
          :ets.new(name, opts)

        tid ->
          case :ets.info(tid, :owner) do
            owner when owner == self() ->
              raise "duplicate recording-buffer ETS table spec #{inspect(name)}: " <>
                      "#{inspect(module)} declares a table name another module in " <>
                      "@buffer_modules already declared — table names must be unique."

            owner ->
              raise "recording-buffer ETS table #{inspect(name)} (for #{inspect(module)}) " <>
                      "already exists, owned by #{inspect(owner)} — " <>
                      "#{inspect(__MODULE__)} must be the owner. A buffer child started " <>
                      "before this process; fix the child ordering in AlterneraProxy.Proxy.Supervisor."
          end
      end
    end

    {:ok, %{}}
  end

  @doc """
  Supervisor `shutdown:` budget (ms) shared by the four recording buffers.

  Each buffer's `terminate/2` flushes what is still in its ETS table, and
  that flush is DB round trips with retry — well past the 5000ms default a
  `use GenServer` child spec gets, after which the supervisor `:brutal_kill`s
  the buffer mid-drain. Configurable via `:recording_buffer_shutdown_ms`.
  """
  @spec shutdown_budget_ms() :: pos_integer()
  def shutdown_budget_ms do
    Application.get_env(:alternera_proxy, :recording_buffer_shutdown_ms, 30_000)
  end

  @doc """
  Child spec for a recording buffer that drains its table in `terminate/2`.

  Two things have to be true for that drain to actually run, and neither is
  the default: the buffer must trap exits (`Process.flag(:trap_exit, true)` in
  its `init/1`), or its supervisor's shutdown signal kills it without calling
  `terminate/2` at all; and its shutdown budget must be `shutdown_budget_ms/0`
  rather than the 5000ms a `use GenServer` child spec gets, or the supervisor
  `:brutal_kill`s it mid-flush. This helper is the second half, so a buffer
  writes `def child_spec(opts), do:
  RecordingBufferTables.draining_child_spec(__MODULE__, opts)` instead of
  hand-copying the map — and a new member of this family that forgets either
  half silently drops everything still buffered on each clean shutdown.
  """
  @spec draining_child_spec(module(), term()) :: Supervisor.child_spec()
  def draining_child_spec(module, opts) do
    %{
      id: module,
      start: {module, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: shutdown_budget_ms()
    }
  end

  @doc """
  Asserts that `module`'s recording-buffer ETS tables exist (created and
  owned by this process). Buffer children call this from `init/1` instead
  of creating tables themselves: a missing table means the child started
  before #{inspect(__MODULE__)}, and silently creating it would make the
  child the table owner — its next crash would then delete the table out
  from under data-plane writers. Raises with the fix instead.
  """
  @spec ensure_tables!(module()) :: :ok
  def ensure_tables!(module) do
    for {name, _opts} <- module.ets_table_specs() do
      if :ets.whereis(name) == :undefined do
        raise "recording-buffer ETS table #{inspect(name)} for #{inspect(module)} does not " <>
                "exist. #{inspect(__MODULE__)} owns these tables and must start first — " <>
                "in the app tree it precedes the recording island in " <>
                "AlterneraProxy.Proxy.Supervisor; for standalone (test) starts, run " <>
                "start_supervised(#{inspect(__MODULE__)}) before starting #{inspect(module)}."
      end
    end

    :ok
  end
end

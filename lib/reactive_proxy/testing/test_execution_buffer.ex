defmodule ReactiveProxy.Testing.TestExecutionBuffer do
  @moduledoc """
  Batches test execution inserts to reduce DB pool pressure under high load.

  Instead of spawning a Task + DB insert per mock hit, execution data is
  buffered in ETS and flushed periodically in bulk. Broadcasts happen
  after successful insert, just like ExchangeBuffer.

  ## Configuration

  - `flush_interval`: Ms between flushes (default: 200)
  - `flush_batch_size`: Max records per flush (default: 50)
  """

  use GenServer
  require Logger

  alias ReactiveProxy.Proxy.RecordingBufferTables
  alias ReactiveProxy.Proxy.RecordingRetry
  alias ReactiveProxy.Testing.TestExecutionRecorder

  @buffer_table :test_execution_buffer
  @default_flush_interval 200
  @default_flush_batch_size 50

  @doc false
  # Consumed by RecordingBufferTables, which creates (and owns) this table
  # before this buffer starts so buffered rows survive a crash of this process.
  def ets_table_specs do
    [
      {@buffer_table,
       [:named_table, :public, :set, {:write_concurrency, true}, {:read_concurrency, true}]}
    ]
  end

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc false
  # `terminate/2` drains the buffer table to the DB; give it the shared
  # recording-buffer budget instead of the 5000ms `use GenServer` default,
  # which would `:brutal_kill` the flush mid-drain on a clean SIGTERM.
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: RecordingBufferTables.shutdown_budget_ms()
    }
  end

  @doc """
  Buffers an execution for async batch insert.

  `execution_data` is the map that would be passed to `TestExecutionRecorder.create/1`.
  `broadcast_fn` is a 1-arity function called with the record_id after successful insert.
  """
  def record_async(execution_data, broadcast_fn) do
    # Caller-side write into the RecordingBufferTables-owned buffer table —
    # survives a restart of this GenServer (the periodic flusher drains
    # whatever is in the table). The cast only maintains a stats counter.
    {record_id, db_record} = TestExecutionRecorder.build_db_record(execution_data)
    # Capture time (wall clock) — gates the live-tail broadcast at flush so a
    # backlog draining late doesn't stream stale "test executed" events as new.
    ts = DateTime.utc_now()
    :ets.insert(@buffer_table, {record_id, {db_record, execution_data, broadcast_fn, ts}})

    GenServer.cast(__MODULE__, :note_recorded)
    :ok
  rescue
    ArgumentError ->
      Logger.error(
        "[TestExecutionBuffer] buffer table missing on insert — execution not buffered"
      )

      :ok
  end

  @doc """
  Forces an immediate flush of the buffer. Useful in tests.
  """
  def flush do
    GenServer.call(__MODULE__, :flush, 30_000)
  end

  @doc """
  Returns current buffer statistics.
  """
  def stats do
    GenServer.call(__MODULE__, :stats)
  end

  # Server Implementation

  @impl true
  def init(opts) do
    # Without this the supervisor's `:shutdown` exit signal kills the process
    # outright and `terminate/2` never runs — rows still in the ETS table at
    # a clean SIGTERM were lost, and the flush-on-shutdown below was dead
    # code. Trapping turns the signal into the parent-EXIT message that
    # GenServer routes to `terminate/2`.
    Process.flag(:trap_exit, true)
    RecordingBufferTables.ensure_tables!(__MODULE__)

    config = %{
      flush_interval: Keyword.get(opts, :flush_interval, @default_flush_interval),
      flush_batch_size: Keyword.get(opts, :flush_batch_size, @default_flush_batch_size)
    }

    schedule_flush(config.flush_interval)

    Logger.info(
      "[TestExecutionBuffer] Started with flush_interval=#{config.flush_interval}ms, " <>
        "batch_size=#{config.flush_batch_size}"
    )

    {:ok, %{config: config, stats: %{total: 0, flushed: 0, flushes: 0}}}
  end

  @impl true
  def handle_cast(:note_recorded, state) do
    # Row already inserted caller-side in record_async/2; this only counts it.
    {:noreply, put_in(state, [:stats, :total], state.stats.total + 1)}
  end

  @impl true
  def handle_call(:flush, _from, state) do
    {flushed, state} = do_flush(state)
    {:reply, {:ok, flushed}, state}
  end

  @impl true
  def handle_call(:stats, _from, state) do
    buffer_size = :ets.info(@buffer_table, :size)
    {:reply, Map.put(state.stats, :buffer_size, buffer_size), state}
  end

  @impl true
  def handle_info(:flush_timer, state) do
    {_flushed, state} = do_flush(state)
    schedule_flush(state.config.flush_interval)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    {flushed, _state} = do_flush(state)

    if flushed > 0 do
      Logger.info("[TestExecutionBuffer] Flushed #{flushed} records on shutdown")
    end

    :ok
  end

  # Private

  defp do_flush(state) do
    records = :ets.tab2list(@buffer_table)

    if Enum.empty?(records) do
      {0, state}
    else
      records
      |> Enum.chunk_every(state.config.flush_batch_size)
      |> Enum.reduce({0, state}, fn batch, {total_flushed, acc_state} ->
        {flushed, acc_state} = flush_batch(batch, acc_state)
        {total_flushed + flushed, acc_state}
      end)
    end
  end

  defp flush_batch(batch, state) do
    batch_size = length(batch)

    db_records =
      Enum.map(batch, fn {_id, {db_record, _data, _broadcast_fn, _ts}} -> db_record end)

    # Rows are only ever removed from the buffer table when they are durable
    # in the DB or individually quarantined as poison — never deleted
    # wholesale on failure (docs/WS_RECORDER_DROP_RETHINK.md). Transient
    # failures leave the rows for the next flush tick (always scheduled).
    case RecordingRetry.insert_classified("test_executions", db_records) do
      {:ok, _inserted} ->
        Enum.each(batch, fn {record_id, {_db_record, execution_data, broadcast_fn, ts}} ->
          :ets.delete(@buffer_table, record_id)
          run_broadcast(broadcast_fn, record_id, execution_data, ts)
        end)

        state = put_in(state, [:stats, :flushed], state.stats.flushed + batch_size)
        state = put_in(state, [:stats, :flushes], state.stats.flushes + 1)
        {batch_size, state}

      {:error, class, e} ->
        # The retry/salvage/quarantine policy is shared by every recording
        # buffer — see RecordingRetry.handle_failed_batch/4.
        durable =
          RecordingRetry.handle_failed_batch(class, e, retry_rows(batch), retry_ctx(batch))

        state =
          if durable > 0 do
            state
            |> put_in([:stats, :flushed], state.stats.flushed + durable)
            |> put_in([:stats, :flushes], state.stats.flushes + 1)
          else
            state
          end

        {durable, state}
    end
  end

  # Rows leave the buffer table only when durably inserted or discarded.
  defp retry_ctx(batch) do
    by_id = Map.new(batch)

    %{
      table: "test_executions",
      log_prefix: "[TestExecutionBuffer]",
      durable: fn id ->
        {_db_record, execution_data, broadcast_fn, ts} = Map.fetch!(by_id, id)
        :ets.delete(@buffer_table, id)
        run_broadcast(broadcast_fn, id, execution_data, ts)
      end,
      discard: fn id -> :ets.delete(@buffer_table, id) end
    }
  end

  defp retry_rows(batch) do
    Enum.map(batch, fn {id, {db_record, _data, _fn, ts}} -> {id, db_record, ts} end)
  end

  # Live-tail freshness gate (StreamBuffer.fresh?/1): a backlog draining
  # after a DB stall must not stream stale "test executed" events as new —
  # the rows are recorded and visible in history regardless.
  defp run_broadcast(broadcast_fn, record_id, execution_data, captured_at) do
    if ReactiveProxy.StreamBuffer.fresh?(captured_at) do
      broadcast_fn.(record_id, execution_data)
    else
      :ok
    end
  rescue
    error ->
      Logger.error("[TestExecutionBuffer] Broadcast failed: #{inspect(error)}")
  end

  defp schedule_flush(interval) do
    Process.send_after(self(), :flush_timer, interval)
  end
end

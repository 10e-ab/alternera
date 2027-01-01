defmodule Alternera.Testing.TestExecutionBuffer do
  @moduledoc """
  Buffer for test execution inserts, drained by the same flusher as
  `Proxy.ExchangeBuffer` (`Proxy.RecordingFlusher`).

  Instead of one task and one insert per mock hit, an execution waits in ETS
  and each chunk's task (`flush_chunk/1`) writes many in one insert. The
  broadcast of an execution runs once its row is durable. It holds no
  producers (`watermark/0` is nil).

  ## Configuration (`config :alternera, :test_execution_buffer`)

  - `flush_interval`: ms between drain passes when idle (default: 200)
  - `flush_batch_size`: rows per `insert_all` (default: 50)
  - `flush_concurrency`: concurrent inserts (default: 2)
  - `max_rows_per_tick`: ids picked at a time (default: 5000)
  """

  @behaviour Alternera.Proxy.RecordingFlusher

  require Logger

  alias Alternera.Proxy.RecordingBufferTables
  alias Alternera.Proxy.RecordingFlusher
  alias Alternera.Proxy.RecordingRetry
  alias Alternera.Testing.TestExecutionRecorder

  @buffer_table :test_execution_buffer

  @doc false
  # Consumed by RecordingBufferTables, which creates (and owns) this table
  # before this buffer starts so buffered rows survive a crash of the flusher.
  def ets_table_specs do
    [
      # Buffer table: {id, {db_record, execution_data, broadcast_fn, captured_at}}
      {@buffer_table,
       [:named_table, :public, :set, {:write_concurrency, true}, {:read_concurrency, true}]}
    ]
  end

  # Client API

  def start_link(opts \\ []) do
    RecordingFlusher.start_link(__MODULE__, %{
      flush_interval: Keyword.get(opts, :flush_interval, 200),
      flush_batch_size: Keyword.get(opts, :flush_batch_size, 50),
      flush_concurrency: Keyword.get(opts, :flush_concurrency, 2),
      max_rows_per_tick: Keyword.get(opts, :max_rows_per_tick, 5_000)
    })
  end

  @doc false
  # The flusher drains when it stops, so it needs the recording buffers' shutdown budget.
  def child_spec(opts), do: RecordingBufferTables.draining_child_spec(__MODULE__, opts)

  @doc """
  Buffers an execution for async batch insert.

  `execution_data` is the map that would be passed to `TestExecutionRecorder.create/1`.
  `broadcast_fn` is a 2-arity function called with the record id and
  `execution_data` after a successful insert.
  """
  def record_async(execution_data, broadcast_fn) do
    # Caller-side write into the RecordingBufferTables-owned buffer table, so it
    # survives a restart of the flusher, which drains whatever is in the table.
    {record_id, db_record} = TestExecutionRecorder.build_db_record(execution_data)
    # Capture time (wall clock) — gates the live-tail broadcast at flush so a
    # backlog draining late doesn't stream stale "test executed" events as new.
    ts = DateTime.utc_now()
    :ets.insert(@buffer_table, {record_id, {db_record, execution_data, broadcast_fn, ts}})
    :ok
  rescue
    ArgumentError ->
      Logger.error(
        "[TestExecutionBuffer] buffer table missing on insert — execution not buffered"
      )

      :ok
  end

  @doc "Drains the buffer to the database now. Returns `{:ok, flushed_count}`."
  def flush, do: RecordingFlusher.flush(__MODULE__)

  @doc "Current buffer statistics."
  def stats, do: RecordingFlusher.stats(__MODULE__)

  # The buffer's side of the flusher (`RecordingFlusher`)

  @impl RecordingFlusher
  def watermark, do: nil

  @impl RecordingFlusher
  def event_prefix, do: [:alternera, :test_execution_buffer]

  @impl RecordingFlusher
  def buffered_count, do: RecordingFlusher.count_rows(@buffer_table)

  @impl RecordingFlusher
  def select_ids(max), do: RecordingFlusher.ids(__MODULE__, @buffer_table, max)

  # One chunk, in its task.
  @impl RecordingFlusher
  def flush_chunk(ids) do
    batch = RecordingFlusher.rows(__MODULE__, @buffer_table, ids)
    db_records = Enum.map(batch, fn {_id, {db_record, _data, _fn, _ts}} -> db_record end)

    case RecordingRetry.insert_classified("test_executions", db_records) do
      {:ok, _inserted} ->
        Enum.each(batch, fn {record_id, {_db_record, execution_data, broadcast_fn, ts}} ->
          :ets.delete(@buffer_table, record_id)
          run_broadcast(broadcast_fn, record_id, execution_data, ts)
        end)

        {:flushed, length(batch)}

      {:error, class, e} ->
        # The retry/salvage/quarantine policy is shared by every recording
        # buffer — see RecordingRetry.handle_failed_batch/4.
        {:flushed,
         RecordingRetry.handle_failed_batch(class, e, retry_rows(batch), retry_ctx(batch))}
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
    if Alternera.StreamBuffer.fresh?(captured_at) do
      broadcast_fn.(record_id, execution_data)
    else
      :ok
    end
  rescue
    error ->
      Logger.error("[TestExecutionBuffer] Broadcast failed: #{inspect(error)}")
  end
end

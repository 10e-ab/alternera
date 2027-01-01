defmodule Alternera.Proxy.WebSocketSessionBuffer do
  @moduledoc """
  Buffer for WebSocket session inserts, drained by the same flusher as
  `ExchangeBuffer` (`RecordingFlusher`).

  `record_session_async/2` writes the row into a public ETS table from the
  caller's process. The flusher hands out chunks of ids, and each chunk's task
  (`flush_chunk/1`) reads its rows, writes them in one insert and broadcasts
  them: a session is announced once its row is durable, or at once while the
  database is away. A row leaves the table
  only then, or when the database has refused it for good
  (`RecordingRetry.handle_failed_batch/4`). The table is owned by
  `RecordingBufferTables`, so waiting rows survive a crash of the flusher.

  A change to a session whose row still waits here matches nothing in the
  database, and `WebSocketRecorder` then flushes this buffer and tries again.
  The first change, the upgrade's answer, can come within a few milliseconds,
  so a row that finds the table empty wakes the flusher instead of waiting for
  its tick.

  It holds no producers (`watermark/0` is nil): there is one row per session,
  where `WebSocketMessageBuffer` has one per message.

  ## Configuration (`config :alternera, :websocket_session_buffer`)
  - `flush_interval_ms`: ms between drain passes when idle (default: 50)
  - `flush_batch_size`: rows per `insert_all` (default: 50)
  - `flush_concurrency`: concurrent inserts (default: 2)
  - `max_rows_per_tick`: ids picked at a time (default: 5000)
  """

  @behaviour Alternera.Proxy.RecordingFlusher

  require Logger

  alias Alternera.Proxy.RecordingBufferTables
  alias Alternera.Proxy.RecordingFlusher
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.RecordingRetry
  alias Alternera.Proxy.WebSocketRecorder
  alias Alternera.Settings.Defaults
  alias Alternera.StreamBuffer

  @buffer_table :websocket_session_buffer

  # Client API

  def start_link(opts \\ []) do
    get = fn key, default ->
      Keyword.get(opts, key, Defaults.websocket_session_buffer(key, default))
    end

    RecordingFlusher.start_link(__MODULE__, %{
      flush_interval: get.(:flush_interval_ms, 50),
      flush_batch_size: get.(:flush_batch_size, 50),
      flush_concurrency: get.(:flush_concurrency, 2),
      max_rows_per_tick: get.(:max_rows_per_tick, 5_000)
    })
  end

  @doc false
  # The flusher drains when it stops, so it needs the recording buffers' shutdown budget.
  def child_spec(opts), do: RecordingBufferTables.draining_child_spec(__MODULE__, opts)

  @doc """
  Queues a session's row for a durable insert, from the calling process.
  Fire-and-forget: the row survives a restart of the flusher.
  """
  def record_session_async(db_record, session_attrs) do
    session_attrs = tell_early(session_attrs)

    :ets.insert(
      @buffer_table,
      {db_record.id, {db_record, session_attrs, System.monotonic_time(:millisecond)}}
    )

    # Only the first row wakes the flusher: under load the ticks batch.
    if RecordingFlusher.count_rows(@buffer_table) == 1, do: RecordingFlusher.wake(__MODULE__)
    :ok
  rescue
    ArgumentError ->
      Logger.error(
        "[WebSocketSessionBuffer] buffer table missing on insert — session not buffered"
      )

      :ok
  end

  @doc "Current buffer statistics."
  def stats, do: RecordingFlusher.stats(__MODULE__)

  @doc "Drains the buffer to the database now. Returns `{:ok, flushed_count}`."
  def flush, do: RecordingFlusher.flush(__MODULE__)

  @doc false
  # Consumed by RecordingBufferTables, which creates (and owns) this table
  # before this buffer starts so buffered rows survive a crash of the flusher.
  def ets_table_specs do
    [
      # Buffer table: {id, {db_record, session_attrs, monotonic_ms}}
      {@buffer_table,
       [:named_table, :public, :set, {:write_concurrency, true}, {:read_concurrency, true}]}
    ]
  end

  # The buffer's side of the flusher (`RecordingFlusher`)

  @impl RecordingFlusher
  def watermark, do: nil

  @impl RecordingFlusher
  def event_prefix, do: [:alternera, :websocket_session_buffer]

  @impl RecordingFlusher
  def buffered_count, do: RecordingFlusher.count_rows(@buffer_table)

  @impl RecordingFlusher
  def select_ids(max), do: RecordingFlusher.ids(__MODULE__, @buffer_table, max)

  # One chunk, in its task.
  @impl RecordingFlusher
  def flush_chunk(ids) do
    batch = RecordingFlusher.rows(__MODULE__, @buffer_table, ids)
    start = System.monotonic_time(:microsecond)
    db_records = Enum.map(batch, fn {_id, {db_record, _attrs, _ts}} -> db_record end)

    case RecordingRetry.insert_classified("websocket_sessions", db_records) do
      {:ok, _inserted} ->
        {:flushed, flushed(batch, System.monotonic_time(:microsecond) - start)}

      {:error, class, e} ->
        # The retry/salvage/quarantine policy is shared by every recording
        # buffer — see RecordingRetry.handle_failed_batch/4.
        {:flushed,
         RecordingRetry.handle_failed_batch(class, e, retry_rows(batch), retry_ctx(batch))}
    end
  end

  defp flushed([], _duration), do: 0

  defp flushed(batch, duration) do
    batch_size = length(batch)
    now = System.monotonic_time(:millisecond)
    waits = Enum.map(batch, fn {_id, {_db_record, _attrs, ts}} -> now - ts end)

    Enum.each(batch, fn {id, {_db_record, session_attrs, _ts}} ->
      :ets.delete(@buffer_table, id)
      broadcast_session_created(session_attrs)
    end)

    emit_insert_telemetry(:bulk, batch_size, duration)
    emit_flush_telemetry(batch_size, Enum.sum(waits) / batch_size, Enum.max(waits))
    batch_size
  end

  # Rows leave the buffer table only when durably inserted or discarded.
  defp retry_ctx(batch) do
    by_id = Map.new(batch)

    %{
      table: "websocket_sessions",
      log_prefix: "[WebSocketSessionBuffer]",
      durable: fn id ->
        {_db_record, session_attrs, _ts} = Map.fetch!(by_id, id)
        :ets.delete(@buffer_table, id)
        broadcast_session_created(session_attrs)
      end,
      discard: fn id -> :ets.delete(@buffer_table, id) end,
      telemetry: &emit_error_telemetry/1
    }
  end

  defp retry_rows(batch) do
    Enum.map(batch, fn {id, {db_record, _session_attrs, ts}} -> {id, db_record, ts} end)
  end

  # With the database away the row may be durable hours from now, and the
  # monitor is open.
  defp tell_early(session_attrs) do
    if RecordingOutage.down?() do
      broadcast_session_created(session_attrs)
      Map.put(session_attrs, :told, true)
    else
      session_attrs
    end
  end

  # Live-tail freshness gate — see WebSocketMessageBuffer's twin and
  # StreamBuffer.fresh?/1: late-landing rows (backlog drain) are recorded
  # but not broadcast as news.
  defp broadcast_session_created(%{told: true}), do: :ok

  defp broadcast_session_created(session_attrs) do
    if StreamBuffer.fresh?(session_attrs[:connected_at]) do
      do_broadcast_session_created(session_attrs)
    else
      :ok
    end
  end

  defp do_broadcast_session_created(session_attrs) do
    tenant_id = session_attrs.tenant_id
    tenant_id_str = Alternera.StreamTypes.normalize_tenant_id(tenant_id)
    stream_type = Alternera.StreamTypes.websocket_sessions(tenant_id_str)

    # The same description of a new session the raw insert is built from, so
    # the two cannot drift. Spelling it out here a second time is what lost
    # `inbound_connection_id` and with it the monitor's Inbound Conn ID
    # filter on live rows.
    session = WebSocketRecorder.new_session_payload(session_attrs)

    StreamBuffer.add_message(
      stream_type,
      {:websocket_session_created, session},
      %{tenant_id: tenant_id_str}
    )
  end

  defp emit_insert_telemetry(mode, count, duration_us) do
    :telemetry.execute(
      [:alternera, :websocket_session_buffer, :insert],
      %{
        count: count,
        duration_us: duration_us,
        per_record_us: div(duration_us, max(count, 1))
      },
      %{mode: mode}
    )
  end

  defp emit_flush_telemetry(count, avg_buffer_latency_ms, max_buffer_latency_ms) do
    :telemetry.execute(
      [:alternera, :websocket_session_buffer, :flush],
      %{
        count: count,
        avg_buffer_latency_ms: avg_buffer_latency_ms,
        max_buffer_latency_ms: max_buffer_latency_ms
      },
      %{}
    )
  end

  defp emit_error_telemetry(error_type) do
    :telemetry.execute(
      [:alternera, :websocket_session_buffer, :error],
      %{count: 1},
      %{error_type: error_type}
    )
  end
end

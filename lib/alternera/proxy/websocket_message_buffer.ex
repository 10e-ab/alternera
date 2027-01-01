defmodule Alternera.Proxy.WebSocketMessageBuffer do
  @moduledoc """
  Buffer for WebSocket message inserts, drained by the same flusher as
  `ExchangeBuffer` (`RecordingFlusher`).

  Producers (the relay/recorder) write each prepared row DIRECTLY into a public
  ETS buffer table via `record_message_async/2`: there is no GenServer hop on
  the ingest path, so message ingest can never queue behind DB work. The
  flusher hands out chunks of ids, and each chunk's task (`flush_chunk/1`)
  reads its rows, writes them in one insert and broadcasts them. While the
  database is away a row is broadcast as it comes.

  Never-drop (`docs/design/WS_RECORDER_DROP_RETHINK.md`): a row leaves the buffer table
  only when it is durably inserted or individually quarantined as poison. A
  transient DB error keeps the rows for the next pass. The buffer table is owned
  by `RecordingBufferTables`, so parked rows survive a crash of the flusher.

  ## The watermark

  The table is bounded by holding its producers, not by shedding rows
  (`docs/design/WS_RECORDER_DROP_RETHINK.md` §L4, `Proxy.RecordingWatermark`). A
  producer inserts its row and reads the table's size; above
  `high_water_rows` it calls the flusher and waits its turn, until the drain
  has made room for it under the mark. The producer is the relay
  process, so a held producer is a relay that has stopped reading its
  sockets, and the peers' TCP windows fill: the clients slow down to the
  rate the database takes rows at. Every queued row is size-bounded before
  it is queued, so the depth is a bound on memory. While the database is
  away nothing drains, and the producers stay held until it returns. The
  room above `low_water_rows` is divided per tenant, by the count of buffered
  rows per tenant this buffer keeps beside its rows (the watermark's
  moduledoc has the rules).

  ## Configuration
  - `flush_interval`: ms between drain passes when idle (default: 50)
  - `flush_batch_size`: rows per `insert_all` round-trip (default: 200)
  - `flush_concurrency`: concurrent inserts per drain pass (default: 10)
  - `max_rows_per_tick`: ids picked at a time (default: 5000)
  - `high_water_rows`: depth above which producers are held (default: 200000)
  - `low_water_rows`: depth above which a tenant over its share of
    `high_water_rows` is held (default: 100000)

  The two marks are read from `config :alternera,
  :websocket_message_buffer` each time they are used, by the producers as
  well as by the flusher.
  """

  @behaviour Alternera.Proxy.RecordingFlusher

  require Logger

  alias Alternera.Proxy.RecordingBufferTables
  alias Alternera.Proxy.RecordingFlusher
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.RecordingRetry
  alias Alternera.Proxy.RecordingSpool
  alias Alternera.Proxy.RecordingWatermark
  alias Alternera.Settings.Defaults
  alias Alternera.StreamBuffer

  @buffer_table :websocket_message_buffer

  # Buffered rows per tenant: `{tenant_id, count}`, counted up by the
  # producer and down by the flusher as rows leave the buffer table.
  @tenant_rows_table :websocket_message_buffer_tenant_rows

  defp default_flush_interval, do: Defaults.websocket_message_buffer(:flush_interval_ms, 50)
  defp default_flush_batch_size, do: Defaults.websocket_message_buffer(:flush_batch_size, 200)

  # Concurrent bulk-insert chunks per drain pass, across the TrafficRepo pool
  # (size 20). One serial flusher drains only ~5k rows/sec while Postgres sits
  # ~idle; fanning the round-trips out lifts drain ~10x. Kept below the pool size
  # so other writers still get connections.
  defp default_flush_concurrency, do: Defaults.websocket_message_buffer(:flush_concurrency, 10)

  # Upper bound on rows drained in a single pass, so a huge backlog is drained
  # incrementally (the GenServer stays responsive) instead of in one giant call.
  defp default_max_rows_per_tick, do: Defaults.websocket_message_buffer(:max_rows_per_tick, 5_000)

  # The watermark, in rows. The marks come from the load tiers measured in
  # docs/design/WS_RECORDER_DROP_RETHINK.md: the heavy tier peaks at about 120,000
  # buffered rows and drains in seconds, so it stays under the high mark and
  # is never held; the overload tier peaks at about 400,000 rows and 1 GB,
  # and is held at half of that.
  defp high_water_rows, do: Defaults.websocket_message_buffer(:high_water_rows, 200_000)

  defp low_water_rows do
    min(Defaults.websocket_message_buffer(:low_water_rows, 100_000), high_water_rows())
  end

  # This buffer as the shared watermark sees it (`RecordingWatermark`).
  @impl RecordingFlusher
  def watermark do
    %{
      flusher: __MODULE__,
      table: @buffer_table,
      tenant_rows: @tenant_rows_table,
      high_water: &high_water_rows/0,
      low_water: &low_water_rows/0,
      policy: &RecordingSpool.outage_policy/1,
      kind: :messages,
      event: [:alternera, :websocket_message_buffer, :backpressure],
      label: "[WebSocketMessageBuffer]"
    }
  end

  # Client API

  def start_link(opts \\ []) do
    RecordingFlusher.start_link(__MODULE__, %{
      flush_interval: Keyword.get(opts, :flush_interval, default_flush_interval()),
      flush_batch_size: Keyword.get(opts, :flush_batch_size, default_flush_batch_size()),
      flush_concurrency: Keyword.get(opts, :flush_concurrency, default_flush_concurrency()),
      max_rows_per_tick: Keyword.get(opts, :max_rows_per_tick, default_max_rows_per_tick())
    })
  end

  @doc false
  # The flusher drains when it stops, so it needs the recording buffers' shutdown budget.
  def child_spec(opts), do: RecordingBufferTables.draining_child_spec(__MODULE__, opts)

  @doc """
  Buffer a WebSocket message for durable insert. Writes straight into the ETS
  buffer table (no GenServer round-trip); the flusher drains it. Fire-and-forget.
  """
  def record_message_async(db_record, message_attrs) do
    buffer_insert(db_record, message_attrs)
    :ok
  end

  @doc "Synchronous alias — buffers the row and returns immediately."
  def record_message(db_record, message_attrs) do
    buffer_insert(db_record, message_attrs)
    {:ok, :buffered}
  end

  @doc "Current buffer statistics."
  def stats, do: RecordingFlusher.stats(__MODULE__)

  @doc "Force a drain of the buffer to the DB. Returns `{:ok, flushed_count}`."
  def flush, do: RecordingFlusher.flush(__MODULE__)

  @doc "Compatibility shim: this buffer always batches now."
  def buffering_active?, do: true

  @doc false
  # Consumed by RecordingBufferTables, which creates (and owns) this table before
  # the buffer starts so buffered rows survive a crash of this process.
  def ets_table_specs do
    [
      # Buffer table: {id, {db_record, message_attrs, monotonic_ms}}
      {@buffer_table,
       [:named_table, :public, :set, {:write_concurrency, true}, {:read_concurrency, true}]},
      {@tenant_rows_table,
       [:named_table, :public, :set, {:write_concurrency, true}, {:read_concurrency, true}]}
    ]
  end

  # The buffer's side of the flusher (`RecordingFlusher`)

  @impl RecordingFlusher
  def event_prefix, do: [:alternera, :websocket_message_buffer]

  @impl RecordingFlusher
  def buffered_count, do: RecordingFlusher.count_rows(@buffer_table)

  @impl RecordingFlusher
  def select_ids(max), do: RecordingFlusher.ids(__MODULE__, @buffer_table, max)

  # One chunk, in its task. A row that is gone was taken out by its shed
  # producer and is done. One that is not a buffered message (only ever from a
  # bug or a test fixture) is left in place, and its batchmates are written.
  @impl RecordingFlusher
  def flush_chunk(ids) do
    rows = RecordingFlusher.rows(__MODULE__, @buffer_table, ids)
    batch = Enum.filter(rows, &match?({_id, {_db_record, _attrs, _ts}}, &1))
    {:flushed, length(ids) - length(rows) + insert(batch)}
  end

  # Private

  defp buffer_insert(db_record, message_attrs) do
    tenant = Map.get(message_attrs, :tenant_id)

    if insert_row(db_record, message_attrs) == :ok do
      # The row is already in the table, so the wait sheds nothing; it
      # only keeps this process from producing the next one. Shed (the
      # database away, the tenant's policy not to hold), the row comes
      # out again, unless a pass wrote it during the wait.
      RecordingWatermark.count_tenant_row(watermark(), tenant, 1)

      RecordingWatermark.hold(watermark(), tenant, fn -> take_row(db_record.id, message_attrs) end)
    end

    :ok
  end

  # Takes a row out of the buffer table and says whether it was there. The
  # flusher and a shed producer can both reach for one row, and only the one
  # that took it counts it down.
  defp take_row(id, message_attrs) do
    taken? = :ets.select_delete(@buffer_table, [{{id, :_}, [], [true]}]) == 1

    if taken?,
      do: RecordingWatermark.count_tenant_row(watermark(), Map.get(message_attrs, :tenant_id), -1)

    taken?
  end

  defp insert_row(db_record, message_attrs) do
    message_attrs = tell_early(message_attrs)

    :ets.insert(
      @buffer_table,
      {db_record.id, {db_record, message_attrs, System.monotonic_time(:millisecond)}}
    )

    :ok
  rescue
    # The table is created by RecordingBufferTables before any relay runs; this
    # only trips in a boot-time race, when no producers exist yet.
    ArgumentError ->
      Logger.error(
        "[WebSocketMessageBuffer] buffer table missing on insert — message not buffered"
      )

      :error
  end

  defp insert([]), do: 0

  defp insert(batch) do
    start = System.monotonic_time(:microsecond)
    db_records = Enum.map(batch, fn {_id, {db_record, _attrs, _ts}} -> db_record end)

    case RecordingRetry.insert_classified("websocket_messages", db_records) do
      {:ok, _inserted} ->
        flushed(batch, System.monotonic_time(:microsecond) - start)

      {:error, class, e} ->
        # The retry/salvage/quarantine policy is shared by every recording
        # buffer — see RecordingRetry.handle_failed_batch/4.
        RecordingRetry.handle_failed_batch(class, e, retry_rows(batch), retry_ctx(batch))
    end
  end

  defp flushed(batch, duration) do
    batch_size = length(batch)
    now = System.monotonic_time(:millisecond)
    waits = Enum.map(batch, fn {_id, {_db_record, _attrs, ts}} -> now - ts end)

    Enum.each(batch, fn {id, {_db_record, message_attrs, _ts}} ->
      take_row(id, message_attrs)
      broadcast_message_created(message_attrs)
    end)

    emit_insert_telemetry(:bulk, batch_size, duration)
    emit_flush_telemetry(batch_size, Enum.sum(waits) / batch_size, Enum.max(waits))
    batch_size
  end

  # Rows leave the buffer table only when durably inserted or discarded.
  defp retry_ctx(batch) do
    by_id = Map.new(batch)

    %{
      table: "websocket_messages",
      log_prefix: "[WebSocketMessageBuffer]",
      durable: fn id ->
        {_db_record, message_attrs, _ts} = Map.fetch!(by_id, id)
        take_row(id, message_attrs)
        broadcast_message_created(message_attrs)
      end,
      discard: fn id ->
        {_db_record, message_attrs, _ts} = Map.fetch!(by_id, id)
        take_row(id, message_attrs)
      end,
      telemetry: &emit_error_telemetry/1
    }
  end

  defp retry_rows(batch) do
    Enum.map(batch, fn {id, {db_record, _message_attrs, ts}} -> {id, db_record, ts} end)
  end

  # With the database away the row may be durable hours from now, and the
  # monitor is open.
  defp tell_early(message_attrs) do
    if RecordingOutage.down?() do
      broadcast_message_created(message_attrs)
      Map.put(message_attrs, :told, true)
    else
      message_attrs
    end
  end

  # Skip the LIVE-tail broadcast for rows landing long after capture (a backlog
  # draining after a burst) — they're recorded and appear in history views, but
  # streaming minutes-old messages into the monitor as "new" is noise.
  defp broadcast_message_created(%{told: true}), do: :ok

  defp broadcast_message_created(message_attrs) do
    if StreamBuffer.fresh?(message_attrs.timestamp) do
      do_broadcast_message_created(message_attrs)
    else
      :ok
    end
  end

  defp do_broadcast_message_created(message_attrs) do
    tenant_id = message_attrs.tenant_id
    tenant_id_str = Alternera.StreamTypes.normalize_tenant_id(tenant_id)
    stream_type = Alternera.StreamTypes.websocket_messages(tenant_id_str)

    message = %{
      id: message_attrs.id,
      session_id: message_attrs.session_id,
      direction: message_attrs.direction,
      message_type: message_attrs.message_type,
      payload_size: message_attrs.payload_size,
      payload_preview: message_attrs.payload_preview,
      sequence_number: message_attrs.sequence_number,
      timestamp: message_attrs.timestamp,
      tenant_id: tenant_id,
      is_truncated: Map.get(message_attrs, :is_truncated, false),
      is_masked: Map.get(message_attrs, :is_masked, false),
      is_compressed: Map.get(message_attrs, :is_compressed, false),
      is_fragmented: Map.get(message_attrs, :is_fragmented, false),
      opcode: message_attrs.opcode,
      session: %{upstream_url: Map.get(message_attrs, :upstream_url)}
    }

    StreamBuffer.add_message(
      stream_type,
      {:websocket_message_created, message},
      %{tenant_id: tenant_id_str}
    )
  end

  defp emit_insert_telemetry(mode, count, duration_us) do
    :telemetry.execute(
      [:alternera, :websocket_message_buffer, :insert],
      %{count: count, duration_us: duration_us, per_record_us: div(duration_us, max(count, 1))},
      %{mode: mode}
    )
  end

  defp emit_flush_telemetry(count, avg_buffer_latency_ms, max_buffer_latency_ms) do
    :telemetry.execute(
      [:alternera, :websocket_message_buffer, :flush],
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
      [:alternera, :websocket_message_buffer, :error],
      %{count: 1},
      %{error_type: error_type}
    )
  end
end

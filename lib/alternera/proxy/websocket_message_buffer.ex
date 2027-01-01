defmodule Alternera.Proxy.WebSocketMessageBuffer do
  @moduledoc """
  Decoupled buffer + flusher for WebSocket message inserts.

  Producers (the relay/recorder) write each prepared row DIRECTLY into a public
  ETS buffer table via `record_message_async/2` — there is no GenServer hop on
  the ingest path, so message ingest can never queue behind DB work. This
  GenServer is the FLUSHER: on a short interval it drains the buffer in BOUNDED,
  parallel batches (`flush_concurrency` chunks of `flush_batch_size` rows against
  the TrafficRepo pool), then drains again immediately while a backlog remains
  and idles at `flush_interval` once caught up. It never copies the whole table
  and never blocks ingest.

  Never-drop (`docs/design/WS_RECORDER_DROP_RETHINK.md`): a row leaves the buffer table
  only when it is durably inserted or individually quarantined as poison. A
  transient DB error keeps the rows for the next pass. The buffer table is owned
  by `RecordingBufferTables`, so parked rows survive a crash of this process.

  ## The watermark

  The table is bounded by holding its producers, not by shedding rows
  (`docs/design/WS_RECORDER_DROP_RETHINK.md` §L4, `Proxy.RecordingWatermark`). A
  producer inserts its row and reads the table's size; above
  `high_water_rows` it calls this process and waits its turn, until a drain
  pass has made room for it under the mark. The producer is the relay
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
  - `max_rows_per_tick`: rows drained per pass before yielding (default: 5000)
  - `high_water_rows`: depth above which producers are held (default: 200000)
  - `low_water_rows`: depth above which a tenant over its share of
    `high_water_rows` is held (default: 100000)

  The two marks are read from `config :alternera,
  :websocket_message_buffer` each time they are used, by the producers as
  well as by this process.
  """

  use GenServer
  require Logger

  alias Alternera.Proxy.RecordingBufferTables
  alias Alternera.Proxy.RecordingRetry
  alias Alternera.Proxy.RecordingWatermark
  alias Alternera.Settings
  alias Alternera.Settings.Defaults
  alias Alternera.StreamBuffer

  @buffer_table :websocket_message_buffer

  # Buffered rows per tenant: `{tenant_id, count}`, counted up by the
  # producer and down by the flusher as rows leave the buffer table.
  @tenant_rows_table :websocket_message_buffer_tenant_rows

  # When a drain pass makes no progress but rows remain (transient DB error),
  # back off this long before retrying instead of hot-spinning.
  @retry_interval_ms 1_000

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
  defp watermark do
    %{
      flusher: __MODULE__,
      table: @buffer_table,
      tenant_rows: @tenant_rows_table,
      high_water: &high_water_rows/0,
      low_water: &low_water_rows/0,
      policy: &Settings.get_database_outage_policy/1,
      kind: :messages,
      event: [:alternera, :websocket_message_buffer, :backpressure],
      label: "[WebSocketMessageBuffer]"
    }
  end

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc false
  # `terminate/2` drains the buffer table to the DB, so this needs the shared
  # recording-buffer shutdown budget rather than the 5000ms `use GenServer`
  # default — see `RecordingBufferTables.draining_child_spec/2`, which also
  # names the other half of the contract (trapping exits in `init/1`).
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
  def stats do
    GenServer.call(__MODULE__, :stats)
  end

  @doc "Force a drain of the buffer to the DB. Returns `{:ok, flushed_count}`."
  def flush do
    GenServer.call(__MODULE__, :flush, 30_000)
  end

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

  # Server (the flusher)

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
      flush_interval: Keyword.get(opts, :flush_interval, default_flush_interval()),
      flush_batch_size: Keyword.get(opts, :flush_batch_size, default_flush_batch_size()),
      flush_concurrency: Keyword.get(opts, :flush_concurrency, default_flush_concurrency()),
      max_rows_per_tick: Keyword.get(opts, :max_rows_per_tick, default_max_rows_per_tick())
    }

    Logger.info(
      "[WebSocketMessageBuffer] Started (decoupled flusher): flush_interval=#{config.flush_interval}ms, " <>
        "batch_size=#{config.flush_batch_size}, concurrency=#{config.flush_concurrency}, " <>
        "max_rows_per_tick=#{config.max_rows_per_tick}"
    )

    state = %{
      config: config,
      flush_timer: schedule_flush(0),
      flushes: 0,
      waiters: RecordingWatermark.none_held()
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:flush, _from, state) do
    {total, state} = drain_until_stalled(state, 0)
    {:reply, {:ok, total}, release_waiters(state)}
  end

  @impl true
  def handle_call(:stats, _from, state) do
    stats = %{
      buffer_size: :ets.info(@buffer_table, :size),
      flushes: state.flushes,
      held_producers: RecordingWatermark.held_count(state.waiters)
    }

    {:reply, stats, state}
  end

  # A producer that is held: `:high_water` because the table is above the
  # high mark, `:tenant_share` because its tenant holds more than its share
  # above the low mark. It is answered here when there is room for it,
  # and otherwise by `release_waiters/1` after the drain pass that ends it.
  @impl true
  def handle_call({:await_capacity, tenant, reason}, from, state) do
    case RecordingWatermark.await(watermark(), state.waiters, from, tenant, reason) do
      {:reply, :ok, waiters} -> {:reply, :ok, %{state | waiters: waiters}}
      {:noreply, waiters} -> {:noreply, %{state | waiters: waiters}}
    end
  end

  @impl true
  def handle_info(:flush_tick, state) do
    max_rows = Map.get(state.config, :max_rows_per_tick, default_max_rows_per_tick())
    {drained, state} = drain(state, max_rows)
    RecordingWatermark.resync_tenant_rows(watermark())
    state = release_waiters(state)

    emit_buffer_telemetry()
    # :ets.info/2 returns the atom :undefined if the table is missing, and
    # `:undefined > 0` is TRUE under Erlang term ordering (atom > integer) —
    # guard so a missing table falls to the normal idle cadence instead of
    # pinning the flusher in the retry branch forever.
    remaining =
      case :ets.info(@buffer_table, :size) do
        n when is_integer(n) -> n
        _ -> 0
      end

    delay =
      cond do
        # Made progress and more remains — keep draining immediately.
        drained > 0 and remaining > 0 -> 0
        # Rows remain but none flushed (transient DB error) — back off, don't spin.
        remaining > 0 -> @retry_interval_ms
        # Caught up — idle tick.
        true -> state.config.flush_interval
      end

    {:noreply, %{state | flush_timer: schedule_flush(delay)}}
  end

  @impl true
  def terminate(_reason, state) do
    {flushed, _state} = drain_until_stalled(state, 0)

    if flushed > 0 do
      Logger.info("[WebSocketMessageBuffer] Flushed #{flushed} records on shutdown")
    end

    :ok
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

  defp release_waiters(state),
    do: %{state | waiters: RecordingWatermark.release(watermark(), state.waiters)}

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

  # Drain up to `max_rows` from the buffer in bounded parallel batches. Only the
  # DB round-trips run in Tasks; all ETS row deletes / broadcasts / stats /
  # salvage stay in this process so the never-drop accounting is race-free. Rows
  # leave the buffer table ONLY on durable success; a failed or crashed chunk
  # leaves its rows for the next pass.
  defp drain(state, max_rows) do
    # Skip any row that isn't the expected `{id, {db_record, attrs, ts}}` shape.
    # A malformed row (only ever from a bug or a test fixture) must never crash a
    # flush task or block the rest of its batch — leave it in place (never delete)
    # and flush everything valid around it.
    rows = Enum.filter(select_batch(max_rows), &match?({_, {_, _, _}}, &1))

    case rows do
      [] ->
        {0, state}

      rows ->
        concurrency =
          max(Map.get(state.config, :flush_concurrency, default_flush_concurrency()), 1)

        results =
          rows
          |> Enum.chunk_every(state.config.flush_batch_size)
          |> Task.async_stream(
            fn batch ->
              start = System.monotonic_time(:microsecond)
              db_records = Enum.map(batch, fn {_id, {db_record, _a, _t}} -> db_record end)
              result = RecordingRetry.insert_classified("websocket_messages", db_records)
              {batch, result, System.monotonic_time(:microsecond) - start}
            end,
            max_concurrency: concurrency,
            ordered: false,
            timeout: :infinity
          )
          |> Enum.to_list()

        Enum.reduce(results, {0, state}, fn
          {:ok, {batch, result, duration}}, {total, acc} ->
            {flushed, acc} = apply_flush_result(batch, result, duration, acc)
            {total + flushed, acc}

          {:exit, reason}, {total, acc} ->
            Logger.error(
              "[WebSocketMessageBuffer] flush task exited (#{inspect(reason)}); rows kept for retry"
            )

            emit_error_telemetry(:bulk_insert_retrying)
            {total, acc}
        end)
    end
  end

  # Drain repeatedly until a pass makes no progress (buffer empty, or only
  # transient-failing rows remain). Bounded per pass; used by flush/0 + shutdown.
  defp drain_until_stalled(state, acc) do
    {n, state} =
      drain(state, Map.get(state.config, :max_rows_per_tick, default_max_rows_per_tick()))

    if n > 0 do
      drain_until_stalled(state, acc + n)
    else
      {acc, state}
    end
  end

  # Select up to `max_rows` `{id, value}` objects — bounded, never the whole table.
  defp select_batch(max_rows) do
    case :ets.select(@buffer_table, [{{:"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}], max_rows) do
      {rows, _continuation} -> rows
      :"$end_of_table" -> []
    end
  rescue
    ArgumentError ->
      Logger.error(
        "[WebSocketMessageBuffer] buffer table missing on select_batch — nothing to flush"
      )

      []
  end

  # Apply one chunk's insert RESULT — the DB round-trip already ran in the Task.
  # Rows leave the buffer table only when durably inserted or quarantined.
  defp apply_flush_result(batch, insert_result, duration, state) do
    batch_size = length(batch)

    buffer_latencies =
      Enum.map(batch, fn {_id, {_db_record, _message_attrs, ts}} ->
        System.monotonic_time(:millisecond) - ts
      end)

    avg_buffer_latency = Enum.sum(buffer_latencies) / max(batch_size, 1)
    max_buffer_latency = Enum.max(buffer_latencies, fn -> 0 end)

    case insert_result do
      {:ok, _inserted} ->
        Enum.each(batch, fn {id, {_db_record, message_attrs, _ts}} ->
          take_row(id, message_attrs)
          broadcast_message_created(message_attrs)
        end)

        emit_insert_telemetry(:bulk, batch_size, duration)
        emit_flush_telemetry(batch_size, avg_buffer_latency, max_buffer_latency)

        {batch_size, %{state | flushes: state.flushes + 1}}

      {:error, class, e} ->
        # The retry/salvage/quarantine policy is shared by every recording
        # buffer — see RecordingRetry.handle_failed_batch/4.
        {RecordingRetry.handle_failed_batch(class, e, retry_rows(batch), retry_ctx(batch)), state}
    end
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

  # Skip the LIVE-tail broadcast for rows landing long after capture (a backlog
  # draining after a burst) — they're recorded and appear in history views, but
  # streaming minutes-old messages into the monitor as "new" is noise.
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

  defp schedule_flush(interval) do
    Process.send_after(self(), :flush_tick, interval)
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

  defp emit_buffer_telemetry do
    :telemetry.execute(
      [:alternera, :websocket_message_buffer, :buffer_size],
      %{size: :ets.info(@buffer_table, :size)},
      %{}
    )
  end
end

defmodule Alternera.Proxy.ExchangeBuffer do
  @moduledoc """
  Decoupled buffer + flusher for HTTP exchange inserts.

  Producers (`HttpExchangeRecorder`) write each prepared row DIRECTLY into a
  public ETS buffer table via `record_exchange_async/3` — there is no GenServer
  hop on the ingest path, so exchange ingest can never queue behind DB work. This
  GenServer is the FLUSHER: on a short interval it drains the buffer in BOUNDED,
  parallel batches (`flush_concurrency` chunks of `flush_batch_size` rows against
  the TrafficRepo pool), each finished chunk making room for the next while a
  backlog remains, and idles at `flush_interval` once caught up. It never copies
  the whole table and never blocks ingest.

  Never-drop (`docs/design/WS_RECORDER_DROP_RETHINK.md`): a row leaves the buffer table
  only when it is durably inserted or individually quarantined as poison. A
  transient DB error keeps the rows for the next pass. The buffer table is owned
  by `RecordingBufferTables`, so parked rows survive a crash of this process.

  ## The watermark

  The table is bounded by holding its producers, not by shedding rows
  (`Proxy.RecordingWatermark`, the message buffer's design). The producer
  is the connection process about to hand an exchange to the recorder
  (`HttpExchangeRecorder.build_and_record_async/4` and
  `record_exchange_async/4` call `hold_producer/1` before they start the
  recording task): above `high_water_rows` it waits its turn, and is let go
  when a finished chunk has made room for it under the mark, so its
  connection stops reading and the client slows to the rate the database
  takes rows at.
  The recording task itself is never held: a held task would hold its
  row's memory just as the table does. The room above `low_water_rows` is
  divided per tenant, by the count of buffered rows per tenant kept
  beside the rows (`:exchange_buffer_tenant_rows`). A database outage
  therefore costs memory up to the high mark and traffic after it, for
  the exchanges that are recorded; nothing is dropped.

  ## Configuration
  - `flush_interval`: ms between drain passes when idle (default: 100)
  - `flush_batch_size`: most rows per statement (default: 500,
    `EXCHANGE_BUFFER_BATCH_SIZE`); rows with large bodies go fewer at a time,
    at most 12.5 MiB to a statement
  - `copy_min_rows`: rows from which a batch goes with `COPY` instead of
    `insert_all` (default: 20)
  - `flush_concurrency`: concurrent inserts (default: 10)
  - `max_rows_per_tick`: row ids picked at a time (default: 5000)
  - `watchdog_interval`: ms between checks that the drain passes still run
    (default: 5000)
  - `high_water_rows`: depth above which producers are held (default: 100000)
  - `low_water_rows`: depth above which a tenant over its share of
    `high_water_rows` is held (default: 50000)

  `copy_min_rows` and the two marks are read from `config :alternera, :exchange_buffer`
  each time they are used.

  ## The watchdog

  Every `:flush_tick` schedules the next, so a tick that never comes stops
  the chain, and with it every row's way to the database: the
  rows wait in the table, never dropped and never written, and the monitor
  shows them pending for good. That happened once on a dev node with the
  process alive, no restart and nothing logged. An independent interval
  (`:watchdog`) checks the last tick; when none came for `stall_after_ms/1`
  it logs the stall at error level and starts the chain again. Each tick
  cancels any other pending tick, so a restarted chain never runs beside a
  surviving one.
  """

  use GenServer
  require Logger

  alias Alternera.Proxy.HttpExchangeRecorder
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.RecordingBufferTables
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.RecordingRetry
  alias Alternera.Proxy.RecordingWatermark
  alias Alternera.Settings
  alias Alternera.Settings.Defaults
  alias Alternera.StreamBuffer
  alias Alternera.StreamTypes

  @buffer_table :exchange_buffer

  # Buffered rows per tenant: `{tenant_id, count}`, counted up as a row is
  # queued and down by the flusher as it leaves the buffer table.
  @tenant_rows_table :exchange_buffer_tenant_rows

  # When a drain pass makes no progress but rows remain (transient DB error),
  # back off this long before retrying instead of hot-spinning.
  @retry_interval_ms 1_000

  defp default_flush_interval, do: Defaults.exchange_buffer(:flush_interval_ms, 100)
  defp default_flush_batch_size, do: Defaults.exchange_buffer(:flush_batch_size, 500)

  # Below this a `COPY`'s extra round trips cost more than its rows save: one
  # row took 0.25 ms against 0.17, five about the same, twenty 0.50 against
  # 0.65 (`RecordingCopy`).
  defp copy_min_rows, do: Defaults.exchange_buffer(:copy_min_rows, 20)

  # The most one statement sends, whatever the batch size: 100 rows with both
  # bodies at the default inline threshold of 64 KiB. A statement that is too
  # large for the query timeout would be retried whole and time out again.
  @max_statement_bytes 100 * 2 * 65_536

  # Concurrent bulk-insert chunks per drain pass, across the TrafficRepo pool.
  defp default_flush_concurrency, do: Defaults.exchange_buffer(:flush_concurrency, 10)

  # Upper bound on rows drained per pass, so a huge backlog is drained
  # incrementally (the GenServer stays responsive) instead of in one giant call.
  defp default_max_rows_per_tick, do: Defaults.exchange_buffer(:max_rows_per_tick, 5_000)

  @default_watchdog_interval_ms 5_000

  # The watermark, in rows. An exchange row carries its headers and up to
  # the inline threshold of each body as a preview, so a row is larger than
  # a message row and the marks sit lower than the message buffer's: the
  # measured insert rate (`load_test/TUNING.md`) drains the high mark in a
  # few seconds.
  defp high_water_rows, do: Defaults.exchange_buffer(:high_water_rows, 100_000)

  defp low_water_rows do
    min(Defaults.exchange_buffer(:low_water_rows, 50_000), high_water_rows())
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
      kind: :exchanges,
      event: [:alternera, :exchange_buffer, :backpressure],
      label: "[ExchangeBuffer]"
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
  Whether a row handed to `record_exchange_async/3` can actually become durable:
  the buffer table must exist AND a flusher must be alive to drain it.

  Both halves are load-bearing and neither is implied by the config flag. The
  table is owned by `RecordingBufferTables`, OUTSIDE this process's supervision
  island, so it can be gone while the flag says yes; and the flusher's child
  spec is decided once at supervisor init, so a flag flipped afterwards would
  otherwise park rows in a table nobody drains. Producers consult this and fall
  back to a direct insert — a parked row nobody drains is a lost row.
  """
  @spec available?() :: boolean()
  def available? do
    :ets.whereis(@buffer_table) != :undefined and Process.whereis(__MODULE__) != nil
  end

  @doc """
  Buffer an HTTP exchange for durable insert. Writes straight into the ETS buffer
  table (no GenServer round-trip); the flusher drains it.

  Returns `:ok` when the row is parked, `:error` when it could not be — the
  caller owes the row a direct insert in that case, never a drop.
  """
  def record_exchange_async(db_record, exchange, opts \\ []) do
    buffer_insert(db_record, exchange, opts)
  end

  @doc """
  Holds the calling process, a connection process about to hand an
  exchange of `tenant_id` to the recorder, while the buffer is past its
  watermark (the moduledoc). Returns at once below it, at the cost of one
  `:ets.info/2`; a missing table or flusher holds nobody. `:shed` when the
  database is away and the tenant's `database_outage_policy` does not
  hold (`RecordingWatermark.hold/2`): the exchange is then not recorded.
  """
  @spec hold_producer(String.t() | nil) :: :ok | :shed
  def hold_producer(tenant_id), do: RecordingWatermark.hold(watermark(), tenant_id)

  @doc """
  Whether a request of `tenant_id` is refused at its door right now: the
  database is away, the tenant's `database_outage_policy` is `:refuse`,
  and the buffer is where `hold_producer/1` would hold the tenant. The
  codecs ask before a request is matched or dialled and answer 503
  (`Proxy.RecordingOutage`). Costs one atomics read while the database
  is reachable.
  """
  @spec refusing?(String.t() | nil) :: boolean()
  def refusing?(nil), do: false

  def refusing?(tenant_id) do
    RecordingOutage.down?() and Settings.get_database_outage_policy(tenant_id) == :refuse and
      RecordingWatermark.reason_to_hold(watermark(), tenant_id) != nil
  end

  @doc "Synchronous alias — buffers the row and returns immediately."
  def record_exchange(db_record, exchange, opts \\ []) do
    case buffer_insert(db_record, exchange, opts) do
      :ok -> {:ok, :buffered}
      :error -> {:error, :not_buffered}
    end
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
      # Buffer table: {id, {db_record, exchange, opts, monotonic_ms}}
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
      max_rows_per_tick: Keyword.get(opts, :max_rows_per_tick, default_max_rows_per_tick()),
      watchdog_interval: Keyword.get(opts, :watchdog_interval, @default_watchdog_interval_ms)
    }

    Logger.info(
      "[ExchangeBuffer] Started (decoupled flusher): flush_interval=#{config.flush_interval}ms, " <>
        "batch_size=#{config.flush_batch_size}, concurrency=#{config.flush_concurrency}, " <>
        "max_rows_per_tick=#{config.max_rows_per_tick}"
    )

    {:ok, _ref} = :timer.send_interval(config.watchdog_interval, :watchdog)

    state = %{
      config: config,
      flush_timer: schedule_flush(0),
      flushes: 0,
      last_tick_mono: System.monotonic_time(:millisecond),
      waiters: RecordingWatermark.none_held(),
      pass: nil
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:flush, _from, state) do
    {total, state} = drain_until_stalled(state, 0)
    {:reply, {:ok, total}, release_waiters(state)}
  end

  # A producer that is held (`RecordingWatermark.await/5`): answered here
  # when there is room, otherwise by `release_waiters/1` after the chunk that
  # makes it.
  def handle_call({:await_capacity, tenant, reason}, from, state) do
    case RecordingWatermark.await(watermark(), waiters(state), from, tenant, reason) do
      {:reply, :ok, waiters} -> {:reply, :ok, Map.put(state, :waiters, waiters)}
      {:noreply, waiters} -> {:noreply, Map.put(state, :waiters, waiters)}
    end
  end

  @impl true
  def handle_call(:stats, _from, state) do
    # `buffering`/`current_rate`/`threshold` are legacy fields kept so
    # PerformanceMetrics' live report still renders — this buffer always batches.
    stats = %{
      buffer_size: :ets.info(@buffer_table, :size),
      flushes: state.flushes,
      held_producers: RecordingWatermark.held_count(waiters(state)),
      buffering: true,
      current_rate: 0.0,
      threshold: 0
    }

    {:reply, stats, state}
  end

  # A tick starts a pass, or picks up rows that arrived during the one that
  # is going: with one slow chunk out, nothing else would before it ends.
  @impl true
  def handle_info(:flush_tick, state) do
    state = if pass(state), do: state, else: start_pass(state)
    {:noreply, state |> reschedule(state.config.flush_interval) |> continue_pass(1)}
  end

  # A chunk's task has answered, or died: its place goes to the next chunk.
  def handle_info({ref, _result} = message, state) when is_reference(ref),
    do: chunk_message(ref, message, state)

  def handle_info({:DOWN, ref, :process, _pid, _reason} = message, state),
    do: chunk_message(ref, message, state)

  # The tasks are linked to this process, so that they end with it; how one
  # ended comes as its `:DOWN`.
  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}

  def handle_info(:watchdog, state) do
    quiet_ms = System.monotonic_time(:millisecond) - Map.get(state, :last_tick_mono, 0)

    if quiet_ms > stall_after_ms(state.config) do
      Logger.error(
        "[ExchangeBuffer] no drain pass for #{quiet_ms}ms (#{buffered_count()} rows buffered, " <>
          "flush timer #{inspect(timer_left(state.flush_timer))}) — the flush chain had " <>
          "stopped; restarting it"
      )

      emit_error_telemetry(:flush_chain_stalled)
      {:noreply, reschedule(state, 0)}
    else
      {:noreply, state}
    end
  end

  # A message nobody sends this process on purpose (a stray exit from a
  # linked process, a late reply): logged rather than crashing the flusher.
  def handle_info(message, state), do: ignore_message(message, state)

  defp ignore_message(message, state) do
    Logger.warning("[ExchangeBuffer] unexpected message ignored: #{inspect(message, limit: 20)}")
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    {flushed, _state} = drain_until_stalled(state, 0)

    if flushed > 0 do
      Logger.info("[ExchangeBuffer] Flushed #{flushed} records on shutdown")
    end

    :ok
  end

  # Private

  defp buffer_insert(db_record, exchange, opts) do
    :ets.insert(
      @buffer_table,
      {db_record.id, {db_record, exchange, opts, System.monotonic_time(:millisecond)}}
    )

    RecordingWatermark.count_tenant_row(watermark(), Map.get(exchange, :tenant_id), 1)
    :ok
  rescue
    # The table can vanish between `available?/0` and this insert (its owner,
    # RecordingBufferTables, sits outside this process's supervision island).
    # Report the failure instead of swallowing it: the producer's fallback is
    # what keeps the row (docs/design/WS_RECORDER_DROP_RETHINK.md).
    ArgumentError ->
      Logger.error("[ExchangeBuffer] buffer table missing on insert — exchange not buffered")
      :error
  end

  # A drain pass: chunks of ids, at most `flush_concurrency` of them in a
  # task of their own at a time. This process only picks the ids; each
  # chunk's task reads its own rows, inserts them and, once they are durable,
  # deletes them and does their post-insert work (`flush_chunk/2`). The
  # chunks hold disjoint ids, so no two tasks touch one row. A chunk that
  # fails is salvaged in its task (`RecordingRetry.handle_failed_batch/4`):
  # row by row it can take seconds, in which this process has other chunks to
  # start and producers to let go. A crashed chunk leaves its rows for the
  # next pass. Rows leave the buffer table ONLY on durable success or as
  # quarantined poison.
  #
  # The pass is not waited for: each finished chunk is a message, on which
  # the next chunk starts and held producers are let go. When every chunk is
  # taken and rows remain, the pass picks more ids instead of ending, so a
  # slow chunk keeps no other from starting. (Passes of 5,000 rows used to
  # end with their slowest chunk, the other connections idle and every
  # producer held for that long.) While chunks are running it picks only full
  # ones, so light traffic is not written a few rows at a time; the next tick
  # takes what is left. A chunk that leaves a row behind stops the picking:
  # the next pass, after the back-off when nothing was drained, takes that
  # row again.
  #
  # Why the tasks do the row work: with this process selecting the rows and
  # handing each chunk to its task, every pass copied up to `max_rows_per_tick`
  # rows of several KB twice (out of the table, then into the tasks) and ran
  # every row's broadcast and execution enqueue one after another. Sampled
  # 2026-12-01 under a 20,000+ req/s cached GET load, this process was busy
  # half the time doing that alone while the database waited.
  defp start_pass(state),
    do: Map.put(state, :pass, %{chunks: [], running: %{}, drained: 0, refill?: true})

  # Starts chunks up to the concurrency; ends the pass when none is running
  # and none is left. `at_least`: the rows worth picking while others run.
  defp continue_pass(state, at_least \\ nil) do
    state = state |> refill_pass(at_least || state.config.flush_batch_size) |> start_chunks()

    if map_size(state.pass.running) == 0, do: end_pass(state), else: state
  end

  defp refill_pass(%{pass: %{chunks: [], refill?: true} = pass} = state, at_least) do
    emit_buffer_telemetry()
    taken = pass.running |> Map.values() |> Enum.concat() |> MapSet.new()

    # The rows of running chunks are still in the table: asked for on top,
    # and left out.
    ids =
      (max_rows_per_tick(state) + MapSet.size(taken))
      |> select_ids()
      |> Enum.reject(&MapSet.member?(taken, &1))

    if pass.running == %{} or length(ids) >= at_least do
      chunks = Enum.chunk_every(ids, state.config.flush_batch_size)
      %{state | pass: %{pass | chunks: chunks}}
    else
      state
    end
  end

  defp refill_pass(state, _at_least), do: state

  defp start_chunks(%{pass: %{chunks: [ids | rest], running: running} = pass} = state) do
    if map_size(running) < flush_concurrency(state) do
      task = Task.async(fn -> flush_chunk(ids) end)
      pass = %{pass | chunks: rest, running: Map.put(running, task.ref, ids)}
      start_chunks(%{state | pass: pass})
    else
      state
    end
  end

  defp start_chunks(state), do: state

  defp chunk_message(ref, message, state) do
    case pass(state) do
      %{running: %{^ref => _ids}} -> {:noreply, state |> finish_chunk(message) |> continue_pass()}
      _other -> ignore_message(message, state)
    end
  end

  defp finish_chunk(state, message) do
    {ref, count, state} =
      case message do
        {ref, {:flushed, count}} when is_reference(ref) ->
          Process.demonitor(ref, [:flush])
          {ref, count, %{state | flushes: state.flushes + min(count, 1)}}

        {:DOWN, ref, :process, _pid, reason} ->
          Logger.error(
            "[ExchangeBuffer] flush task exited (#{inspect(reason)}); rows kept for retry"
          )

          emit_error_telemetry(:bulk_insert_retrying)
          {ref, 0, state}
      end

    {ids, running} = Map.pop!(state.pass.running, ref)
    pass = state.pass

    pass = %{
      pass
      | running: running,
        drained: pass.drained + count,
        refill?: pass.refill? and count == length(ids)
    }

    release_waiters(%{state | pass: pass})
  end

  defp end_pass(%{pass: %{drained: drained}} = state) do
    RecordingWatermark.resync_tenant_rows(watermark())
    state = release_waiters(%{state | pass: nil})
    emit_buffer_telemetry()

    delay =
      cond do
        buffered_count() == 0 -> state.config.flush_interval
        drained > 0 -> 0
        true -> @retry_interval_ms
      end

    reschedule(state, delay)
  end

  # One chunk, in its task: `{:flushed, count}` with the rows that are durable
  # now. One statement, or several for rows with large bodies.
  defp flush_chunk(ids, flushed \\ 0) do
    case take_rows(ids) do
      {[], _none} ->
        {:flushed, flushed}

      {batch, rest} ->
        case flush_statement(batch) do
          {:ok, count} -> flush_chunk(rest, flushed + count)
          # The database is away or too slow: the rest would wait as long.
          {:retry, count} -> {:flushed, flushed + count}
        end
    end
  end

  defp flush_statement(batch) do
    start = System.monotonic_time(:microsecond)
    db_records = Enum.map(batch, fn {_id, {db_record, _e, _o, _t}} -> db_record end)

    case RecordingRetry.insert_classified("http_exchanges", db_records,
           copy_min_rows: copy_min_rows()
         ) do
      {:ok, _inserted} ->
        {:ok, flushed(batch, System.monotonic_time(:microsecond) - start)}

      {:error, class, e} ->
        count = RecordingRetry.handle_failed_batch(class, e, retry_rows(batch), retry_ctx(batch))
        {if(class == :retriable, do: :retry, else: :ok), count}
    end
  end

  # The rows of the next statement, up to `@max_statement_bytes` but at least
  # one, and the ids after them. A row counts only when it is still there and
  # has the expected `{id, {db_record, exchange, opts, ts}}` shape: a malformed
  # row must never crash a flush task or block its batch. Only a chunk's own
  # task deletes its rows, so every id is still there; a missing one is skipped
  # regardless.
  defp take_rows(ids) do
    take_rows(ids, [], 0)
  rescue
    ArgumentError ->
      Logger.error("[ExchangeBuffer] buffer table missing on lookup; chunk skipped")
      {[], []}
  end

  defp take_rows([], batch, _bytes), do: {Enum.reverse(batch), []}

  defp take_rows([id | rest] = ids, batch, bytes) do
    case :ets.lookup(@buffer_table, id) do
      [{_id, {db_record, _exchange, _opts, _ts}} = row] ->
        bytes = bytes + :erlang.external_size(db_record)

        if batch != [] and bytes > @max_statement_bytes,
          do: {Enum.reverse(batch), ids},
          else: take_rows(rest, [row | batch], bytes)

      _missing_or_malformed ->
        take_rows(rest, batch, bytes)
    end
  end

  # Drain repeatedly until a pass makes no progress (buffer empty, or only
  # transient-failing rows remain), waiting for each chunk here; used by
  # flush/0 + shutdown. A pass that is going is finished first, and says
  # nothing about the rows that came after it began: whatever it saved, a
  # pass of its own follows.
  defp drain_until_stalled(state, acc) do
    going? = pass(state) != nil
    state = if going?, do: state, else: start_pass(state)
    {n, state} = finish_pass(continue_pass(state), state.pass.drained)

    if n > 0 or going?, do: drain_until_stalled(state, acc + n), else: {acc, state}
  end

  defp finish_pass(%{pass: nil} = state, drained), do: {drained, state}

  defp finish_pass(%{pass: %{running: running}} = state, _drained) do
    receive do
      {ref, _result} = message when is_map_key(running, ref) ->
        finish_waited(state, message)

      {:DOWN, ref, :process, _pid, _reason} = message when is_map_key(running, ref) ->
        finish_waited(state, message)
    end
  end

  defp finish_waited(state, message) do
    state = finish_chunk(state, message)
    finish_pass(continue_pass(state), state.pass.drained)
  end

  # Up to `max_rows` ids, bounded, never the whole table; the rows stay in it
  # until a chunk's task reads them (`lookup_rows/1`).
  defp select_ids(max_rows) do
    case :ets.select(@buffer_table, [{{:"$1", :_}, [], [:"$1"]}], max_rows) do
      {ids, _continuation} -> ids
      :"$end_of_table" -> []
    end
  rescue
    ArgumentError ->
      Logger.error("[ExchangeBuffer] buffer table missing on select_ids; returning no ids")
      []
  end

  # An exchange's execution records, built in its chunk's task once its row
  # is durable (`Pipelines.Engine.build_execution_records/3`: redaction, ids);
  # nil when no pipeline ran. A row the salvage finds durable has its records
  # built in a task of their own (`Pipelines.Engine.save_pipeline_executions/4`).
  defp execution_records(exchange, opts) do
    case Keyword.get(opts, :matching_pipelines, []) do
      [] ->
        nil

      rows ->
        rows
        |> PipelineHook.build_execution_records(
          exchange.id,
          exchange.tenant_id,
          Keyword.get(opts, :redaction)
        )
        |> PipelineHook.put_exchange_outcome(exchange)
    end
  end

  # A durable chunk, in its task: its rows leave the table and get their
  # post-insert work. Returns how many there were.
  defp flushed(batch, duration) do
    batch_size = length(batch)
    now = System.monotonic_time(:millisecond)

    {sum, max} =
      Enum.reduce(batch, {0, 0}, fn {_id, {_db_record, _exchange, _opts, ts}}, {sum, max} ->
        {sum + (now - ts), max(max, now - ts)}
      end)

    Enum.each(batch, fn {id, {db_record, exchange, opts, _ts}} ->
      delete_row(id, exchange)
      handle_post_insert(db_record, exchange, opts, execution_records(exchange, opts))
    end)

    emit_insert_telemetry(:bulk, batch_size, duration)
    emit_flush_telemetry(batch_size, sum / batch_size, max)
    batch_size
  end

  # Rows leave the buffer table only when durably inserted or discarded.
  defp retry_ctx(batch) do
    by_id = Map.new(batch)

    %{
      table: "http_exchanges",
      log_prefix: "[ExchangeBuffer]",
      durable: fn id ->
        {db_record, exchange, opts, _ts} = Map.fetch!(by_id, id)
        delete_row(id, exchange)
        handle_post_insert(db_record, exchange, opts, nil)
      end,
      discard: fn id ->
        {_db_record, exchange, _opts, _ts} = Map.fetch!(by_id, id)
        delete_row(id, exchange)
      end,
      telemetry: &emit_error_telemetry/1
    }
  end

  # A row that has left the buffer table.
  defp delete_row(id, exchange) do
    :ets.delete(@buffer_table, id)
    RecordingWatermark.count_tenant_row(watermark(), Map.get(exchange, :tenant_id), -1)
    :ok
  end

  # `Map.get`, as `reschedule/2` reads its field: a flusher whose state
  # predates `waiters` (a code reload under a running node) must not crash.
  defp waiters(state), do: Map.get(state, :waiters, RecordingWatermark.none_held())

  # The pass that is going, nil between passes.
  defp pass(state), do: Map.get(state, :pass)

  defp max_rows_per_tick(state),
    do: Map.get(state.config, :max_rows_per_tick, default_max_rows_per_tick())

  defp flush_concurrency(state),
    do: max(Map.get(state.config, :flush_concurrency, default_flush_concurrency()), 1)

  defp release_waiters(state),
    do: Map.put(state, :waiters, RecordingWatermark.release(watermark(), waiters(state)))

  defp retry_rows(batch) do
    Enum.map(batch, fn {id, {db_record, _exchange, _opts, ts}} -> {id, db_record, ts} end)
  end

  # `executions`: the exchange's execution records when its chunk built
  # them, nil when they are still to build.
  defp handle_post_insert(db_record, exchange, opts, executions) do
    tenant_id = exchange.tenant_id

    # Broadcast completed exchange
    broadcast_complete_exchange(db_record, exchange, tenant_id)

    # Handle test execution if present
    maybe_create_test_execution(exchange, opts)

    # Save pipeline executions if present
    maybe_save_pipeline_executions(exchange, opts, executions)
  end

  # Live-tail freshness gate — see StreamBuffer.fresh?/1: exchanges landing long
  # after they completed (backlog drain) are recorded but not broadcast as news.
  #
  # Built only when somebody watches: a live row is some seventy fields, and
  # `StreamBuffer.add_message/3` would drop it unread.
  defp broadcast_complete_exchange(db_record, exchange, tenant_id) do
    stream_type = tenant_id |> StreamTypes.normalize_tenant_id() |> StreamTypes.http_exchanges()

    if StreamBuffer.watched?(stream_type) and
         StreamBuffer.fresh?(Map.get(exchange, :responded_at) || Map.get(exchange, :requested_at)) do
      db_record
      |> HttpExchangeRecorder.live_exchange(exchange)
      |> do_broadcast_complete_exchange(tenant_id, stream_type)
    else
      :ok
    end
  end

  defp do_broadcast_complete_exchange(exchange, tenant_id, stream_type) do
    broadcast_exchange = %{
      id: exchange.id,
      method: exchange.method,
      url: exchange.url,
      status_code: exchange.status_code,
      response_time_us: exchange.response_time_us,
      requested_at: exchange.requested_at,
      responded_at: exchange.responded_at,
      client_ip: exchange.client_ip,
      client_protocol: Map.get(exchange, :client_protocol, "HTTP/1.1"),
      upstream_protocol: Map.get(exchange, :upstream_protocol),
      protocol_negotiated: Map.get(exchange, :protocol_negotiated, false),
      alpn_protocol: Map.get(exchange, :alpn_protocol),
      http2_stream_id: Map.get(exchange, :http2_stream_id),
      http2_multiplexed: Map.get(exchange, :http2_multiplexed, false),
      tenant_id: tenant_id,
      request_headers: exchange.request_headers,
      response_headers: exchange.response_headers,
      # What a reverse site dropped from the request: the live Headers
      # filter matches it, and an expanded live row lists it.
      dropped_request_headers: Map.get(exchange, :dropped_request_headers),
      query_params: exchange.query_params,
      request_body_preview: Map.get(exchange, :request_body_preview),
      response_body_preview: Map.get(exchange, :response_body_preview),
      request_content_type: exchange.request_content_type,
      response_content_type: exchange.response_content_type,
      request_body_size: Map.get(exchange, :request_body_size, 0),
      response_body_size: Map.get(exchange, :response_body_size, 0),
      request_storage_type: Map.get(exchange, :request_storage_type),
      response_storage_type: Map.get(exchange, :response_storage_type),
      request_is_truncated: Map.get(exchange, :request_is_truncated, false),
      response_is_truncated: Map.get(exchange, :response_is_truncated, false),
      request_body_decompressed: Map.get(exchange, :request_body_decompressed, false),
      response_body_decompressed: Map.get(exchange, :response_body_decompressed, false),
      pipelines_applied: Map.get(exchange, :pipelines_applied, false),
      applied_pipeline_ids: Map.get(exchange, :applied_pipeline_ids, []),
      applied_pipeline_revisions: Map.get(exchange, :applied_pipeline_revisions, %{}),
      # The rest of what HttpTab.exchange_base_fields/0 takes off a live row.
      # Map.take/2 drops silently, so a field missing here is not an error —
      # it is a column that renders blank until the operator reloads the page
      # and the row is refetched from the DB. Keep this map a superset of that
      # list.
      client_id: Map.get(exchange, :client_id),
      client_ref: Map.get(exchange, :client_ref),
      client_name: Map.get(exchange, :client_name),
      usage_plan_id: Map.get(exchange, :usage_plan_id),
      environment_id: Map.get(exchange, :environment_id),
      pipeline_evaluation_mode: Map.get(exchange, :pipeline_evaluation_mode),
      pipeline_evaluation_time_us: Map.get(exchange, :pipeline_evaluation_time_us),
      test_matching_time_us: Map.get(exchange, :test_matching_time_us),
      test_matching_mode: Map.get(exchange, :test_matching_mode),
      compiled_pipelines_version: Map.get(exchange, :compiled_pipelines_version),
      inbound_connection_id: Map.get(exchange, :inbound_connection_id),
      outbound_connection_id: Map.get(exchange, :outbound_connection_id),
      test_executed: Map.get(exchange, :test_executed, false),
      executed_test_id: Map.get(exchange, :executed_test_id),
      test_execution_id: Map.get(exchange, :test_execution_id),
      test_assertion_failed: Map.get(exchange, :test_assertion_failed, false),
      # A pipeline's own answer: the monitor's badge and filter.
      answered_by: Map.get(exchange, :answered_by),
      # What happened to the upstream and whether On error ran: the
      # monitor's badge and filters.
      upstream: Map.get(exchange, :upstream),
      on_error: Map.get(exchange, :on_error),
      # The monitor's "called by" link and the child-call filter.
      parent_exchange_id: Map.get(exchange, :parent_exchange_id),
      # The trace filter on live rows; nil when the exchange's own id is
      # its trace (`Proxy.TraceContext`).
      trace_id: Map.get(exchange, :trace_id),
      # The correlation filter on live rows (`Proxy.CorrelationHeader`).
      correlation_id: Map.get(exchange, :correlation_id),
      # The Simulated pill and filter on live rows.
      simulation_run_id: Map.get(exchange, :simulation_run_id),
      # What the exchange's metadata records (`Proxy.ExchangeMetadata`):
      # the detail's Metadata field and the test badge's kind.
      metadata: Map.get(exchange, :metadata, %{}),
      # Traffic direction (feature 026): lets the monitor's live-stream
      # handler apply the direction filter and render the in/out badge
      # without a DB round-trip. Builders that predate the field omit it —
      # default matches the NOT NULL DB column default ('forward').
      direction: Map.get(exchange, :direction, :forward),
      # Feature 038: lets the live-stream handler apply the termination
      # filter and render the abort chip without a refetch.
      termination: Map.get(exchange, :termination),
      termination_phase: Map.get(exchange, :termination_phase),
      termination_reason: Map.get(exchange, :termination_reason),
      response_delivered_bytes: Map.get(exchange, :response_delivered_bytes),
      response_advertised_bytes: Map.get(exchange, :response_advertised_bytes)
    }

    StreamBuffer.add_message(
      stream_type,
      {:new_exchange, broadcast_exchange},
      %{tenant_id: StreamTypes.normalize_tenant_id(tenant_id)}
    )
  end

  defp maybe_create_test_execution(exchange, opts) do
    test_result = Keyword.get(opts, :test_result)

    if test_result && test_result.test_executed do
      test_result_with_ids =
        test_result
        |> Map.put(:exchange_id, exchange.id)
        |> Map.put(:tenant_id, exchange.tenant_id)

      HttpExchangeRecorder.create_test_execution_from_result(test_result_with_ids)
    end
  end

  defp maybe_save_pipeline_executions(exchange, _opts, [_ | _] = records),
    do: PipelineHook.save_execution_records(records, exchange.id)

  defp maybe_save_pipeline_executions(exchange, opts, _unbuilt) do
    matching_pipelines = Keyword.get(opts, :matching_pipelines, [])
    tenant_id = exchange.tenant_id

    if matching_pipelines != [] do
      # The recorder's rows (`Engine.execution_rows/2`), already free of
      # the exchange's token.
      PipelineHook.save_pipeline_executions(matching_pipelines, exchange.id, tenant_id,
        unstamped: true,
        redaction: Keyword.get(opts, :redaction),
        outcome: PipelineHook.exchange_outcome(exchange)
      )
    end
  end

  defp schedule_flush(interval) do
    Process.send_after(self(), :flush_tick, interval)
  end

  # The next pass, with any other pending tick cancelled: one chain only.
  # `Map.put`, not the update syntax: a flusher whose state predates
  # `last_tick_mono` (a code reload under a running node) must not crash.
  defp reschedule(state, delay) do
    if state.flush_timer, do: Process.cancel_timer(state.flush_timer)

    state
    |> Map.put(:flush_timer, schedule_flush(delay))
    |> Map.put(:last_tick_mono, System.monotonic_time(:millisecond))
  end

  # How long without a pass counts as stopped: well past the slowest normal
  # cadence (the retry back-off), and never under one watchdog interval.
  @doc false
  def stall_after_ms(config),
    do: Enum.max([config.watchdog_interval, 3 * @retry_interval_ms, 10 * config.flush_interval])

  defp timer_left(nil), do: nil
  defp timer_left(ref), do: Process.read_timer(ref)

  defp buffered_count do
    case :ets.info(@buffer_table, :size) do
      n when is_integer(n) -> n
      _ -> 0
    end
  end

  defp emit_insert_telemetry(mode, count, duration_us) do
    :telemetry.execute(
      [:alternera, :exchange_buffer, :insert],
      %{count: count, duration_us: duration_us, per_record_us: div(duration_us, max(count, 1))},
      %{mode: mode}
    )
  end

  defp emit_flush_telemetry(count, avg_buffer_latency_ms, max_buffer_latency_ms) do
    :telemetry.execute(
      [:alternera, :exchange_buffer, :flush],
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
      [:alternera, :exchange_buffer, :error],
      %{count: 1},
      %{error_type: error_type}
    )
  end

  defp emit_buffer_telemetry do
    :telemetry.execute(
      [:alternera, :exchange_buffer, :buffer_size],
      %{size: :ets.info(@buffer_table, :size)},
      %{}
    )
  end
end

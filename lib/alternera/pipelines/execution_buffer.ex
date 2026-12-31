defmodule Alternera.Pipelines.ExecutionBuffer do
  @moduledoc """
  Buffer and flusher for `pipeline_executions` inserts, the same design as
  `Proxy.ExchangeBuffer`.

  An exchange that pipelines applied to writes one execution row per
  applied pipeline once its own row is durable. They used to go out as one
  unlinked task and one `insert_all` per exchange, beside the exchange
  rows' batched flush: at load that is a task, a pool checkout and a round
  trip per exchange. Measured on `script:full` compiled at the heavy https
  tier, those writes cost about 15% of the throughput and 40% of the
  proxy's CPU per request.

  Producers (`Pipelines.Engine.save_execution_records/2`) write each built
  record straight into a public ETS table, one row per execution keyed by
  its id; there is no GenServer hop on the way in. The records come built:
  an exchange's are redacted together (`Engine.build_execution_records/3`,
  a header variable is masked in every execution that shows it), so the
  queue never splits that work. `ExchangeBuffer` builds them in its
  parallel insert chunks, off its own process.

  This process is the flusher: on `flush_interval` it drains the table in
  bounded parallel batches (`flush_concurrency` chunks of
  `flush_batch_size` rows, at most `max_rows_per_tick` a pass), drains
  again at once while a backlog remains, and backs off for a second when
  a pass makes no progress. A row leaves the table only when it is durable
  or quarantined as poison (`RecordingRetry.handle_failed_batch/4`); the
  table is owned by `RecordingBufferTables`, so it survives a crash of
  this process. Each durable row is broadcast on its tenant's
  `:pipeline_executions` stream, unless it waited so long that the live
  tail would show it as news (`StreamBuffer.fresh?/1`).

  It starts before `ExchangeBuffer`, so it stops after it: the executions
  `ExchangeBuffer` queues while it drains at shutdown are still written.

  The table is bounded by holding its producers at a watermark
  (`Proxy.RecordingWatermark`, the two node-wide marks and no tenant
  share): `enqueue/1` queues its records and then waits, above
  `high_water_rows`, until a drain pass has made room for it under the
  mark. The producer is the `ExchangeBuffer` flush task that made the
  exchange rows durable, so with every such task held the exchange buffer
  stops draining, grows to its own high mark and
  holds the connection processes in turn: the chain ends at the clients.

  ## Configuration (`config :alternera, :pipeline_execution_buffer`)
  - `flush_interval_ms`: ms between drain passes when idle (default: 100)
  - `flush_batch_size`: rows per `insert_all` (default: 100)
  - `flush_concurrency`: concurrent inserts per pass (default: 4)
  - `max_rows_per_tick`: rows drained per pass before yielding (default: 5000)
  - `watchdog_interval`: ms between checks that the passes still run (default: 5000)
  - `high_water_rows`: depth above which producers are held (default: 200000)
  - `low_water_rows`: depth at which a stretch of holding counts as over, for
    the log (default: 100000)
  """

  use GenServer
  require Logger

  alias Alternera.Pipelines.Engine
  alias Alternera.Proxy.RecordingBufferTables
  alias Alternera.Proxy.RecordingRetry
  alias Alternera.Proxy.RecordingWatermark
  alias Alternera.StreamBuffer

  @buffer_table :pipeline_execution_buffer
  @retry_interval_ms 1_000
  @default_watchdog_interval_ms 5_000

  defp default(key, value) do
    :alternera
    |> Application.get_env(:pipeline_execution_buffer, [])
    |> Keyword.get(key, value)
  end

  # The watermark, in rows: an execution row is small, and there is one per
  # pipeline an exchange applied, so the marks are the message buffer's.
  defp high_water_rows, do: default(:high_water_rows, 200_000)
  defp low_water_rows, do: min(default(:low_water_rows, 100_000), high_water_rows())

  # This buffer as the shared watermark sees it (`RecordingWatermark`).
  defp watermark do
    %{
      flusher: __MODULE__,
      table: @buffer_table,
      tenant_rows: nil,
      high_water: &high_water_rows/0,
      low_water: &low_water_rows/0,
      # Executions carry no tenant at the watermark: held under every
      # policy. The exchange their rows belong to was already let through
      # or shed at the exchange buffer's.
      policy: fn _tenant -> :hold end,
      kind: :executions,
      event: [:alternera, :pipeline_execution_buffer, :backpressure],
      label: "[ExecutionBuffer]"
    }
  end

  # Client API

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc false
  # Drains in `terminate/2`, so it needs the recording buffers' shutdown budget.
  def child_spec(opts), do: RecordingBufferTables.draining_child_spec(__MODULE__, opts)

  @doc """
  Whether a queued record can become durable: the table must exist and a
  flusher must be alive to drain it. A producer that finds it false writes
  directly instead; a row parked where nobody drains it is a lost row.
  """
  @spec available?() :: boolean()
  def available? do
    :ets.whereis(@buffer_table) != :undefined and Process.whereis(__MODULE__) != nil
  end

  @doc """
  Queues built execution records (`Engine.build_execution_records/3`), and
  holds the caller while the table is past its watermark (the moduledoc):
  the records are queued before the wait, so nothing is shed. `:error`
  when the table is gone: the caller owes them a direct insert.
  """
  @spec enqueue([map()]) :: :ok | :error
  def enqueue(records) when is_list(records) do
    at = DateTime.utc_now()
    mono = System.monotonic_time(:millisecond)
    :ets.insert(@buffer_table, Enum.map(records, &{&1.id, {&1, at, mono}}))
    RecordingWatermark.hold(watermark(), nil)
    :ok
  rescue
    # The table gone (its owner sits outside this process's supervision), or
    # a row :ets refused: the caller writes the records directly.
    error in ArgumentError ->
      Logger.error(
        "[ExecutionBuffer] executions not buffered, written directly instead: " <>
          Exception.message(error)
      )

      :error
  end

  @doc "Rows waiting in the table and drain passes run."
  def stats, do: GenServer.call(__MODULE__, :stats)

  @doc "Drains the table to the database now. `{:ok, flushed_count}`."
  def flush, do: GenServer.call(__MODULE__, :flush, 30_000)

  @doc false
  # Created and owned by RecordingBufferTables, so queued rows survive a crash here.
  def ets_table_specs do
    [
      # {id, {db_record, queued_at, queued_mono_ms}}: the wall clock gates the
      # live-tail broadcast, the monotonic time ages the row for the retry policy
      {@buffer_table,
       [:named_table, :public, :set, {:write_concurrency, true}, {:read_concurrency, true}]}
    ]
  end

  # Server (the flusher)

  @impl true
  def init(opts) do
    # Without it the supervisor's shutdown kills the process and terminate/2,
    # the drain, never runs (`RecordingBufferTables.draining_child_spec/2`).
    Process.flag(:trap_exit, true)
    RecordingBufferTables.ensure_tables!(__MODULE__)

    config = %{
      flush_interval: Keyword.get(opts, :flush_interval_ms, default(:flush_interval_ms, 100)),
      flush_batch_size: Keyword.get(opts, :flush_batch_size, default(:flush_batch_size, 100)),
      flush_concurrency: Keyword.get(opts, :flush_concurrency, default(:flush_concurrency, 4)),
      max_rows_per_tick:
        Keyword.get(opts, :max_rows_per_tick, default(:max_rows_per_tick, 5_000)),
      watchdog_interval: Keyword.get(opts, :watchdog_interval, @default_watchdog_interval_ms)
    }

    Logger.info(
      "[ExecutionBuffer] Started: flush_interval=#{config.flush_interval}ms, " <>
        "batch_size=#{config.flush_batch_size}, concurrency=#{config.flush_concurrency}"
    )

    {:ok, _ref} = :timer.send_interval(config.watchdog_interval, :watchdog)

    {:ok,
     %{
       config: config,
       flush_timer: schedule_flush(0),
       flushes: 0,
       last_tick_mono: System.monotonic_time(:millisecond),
       waiters: RecordingWatermark.none_held()
     }}
  end

  @impl true
  def handle_call(:flush, _from, state) do
    {total, state} = drain_until_stalled(state, 0)
    {:reply, {:ok, total}, release_waiters(state)}
  end

  def handle_call(:stats, _from, state) do
    stats = %{
      buffer_size: buffered_count(),
      flushes: state.flushes,
      held_producers: RecordingWatermark.held_count(waiters(state))
    }

    {:reply, stats, state}
  end

  # A producer that is held (`RecordingWatermark.await/5`): answered here
  # when there is room for it, otherwise by `release_waiters/1` after
  # the drain pass that ends it.
  def handle_call({:await_capacity, tenant, reason}, from, state) do
    case RecordingWatermark.await(watermark(), waiters(state), from, tenant, reason) do
      {:reply, :ok, waiters} -> {:reply, :ok, Map.put(state, :waiters, waiters)}
      {:noreply, waiters} -> {:noreply, Map.put(state, :waiters, waiters)}
    end
  end

  @impl true
  def handle_info(:flush_tick, state) do
    {drained, state} = drain(state, state.config.max_rows_per_tick)
    state = release_waiters(state)
    remaining = buffered_count()

    delay =
      cond do
        drained > 0 and remaining > 0 -> 0
        remaining > 0 -> @retry_interval_ms
        true -> state.config.flush_interval
      end

    {:noreply, reschedule(state, delay)}
  end

  # The chain of passes stops if one is never scheduled; the rows would wait
  # for good. Restart it when no pass ran for `stall_after_ms/1`.
  def handle_info(:watchdog, state) do
    quiet_ms = System.monotonic_time(:millisecond) - state.last_tick_mono

    if quiet_ms > stall_after_ms(state.config) do
      Logger.error(
        "[ExecutionBuffer] no drain pass for #{quiet_ms}ms (#{buffered_count()} rows buffered) " <>
          "— the flush chain had stopped; restarting it"
      )

      emit_error_telemetry(:flush_chain_stalled)
      {:noreply, reschedule(state, 0)}
    else
      {:noreply, state}
    end
  end

  def handle_info(message, state) do
    Logger.warning("[ExecutionBuffer] unexpected message ignored: #{inspect(message, limit: 20)}")
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    {flushed, _state} = drain_until_stalled(state, 0)
    if flushed > 0, do: Logger.info("[ExecutionBuffer] Flushed #{flushed} executions on shutdown")
    :ok
  end

  @doc false
  def stall_after_ms(config),
    do: Enum.max([config.watchdog_interval, 3 * @retry_interval_ms, 10 * config.flush_interval])

  # Only the inserts run in tasks; the deletes, broadcasts and salvage stay in
  # this process, so a row leaves the table exactly once.
  defp drain(state, max_rows) do
    case select_batch(max_rows) do
      [] ->
        {0, state}

      rows ->
        repo = Engine.traffic_repo()

        rows
        |> Enum.chunk_every(state.config.flush_batch_size)
        |> Task.async_stream(
          fn batch ->
            start = System.monotonic_time(:microsecond)
            records = Enum.map(batch, fn {_id, {record, _at, _mono}} -> record end)
            result = RecordingRetry.insert_classified("pipeline_executions", records, repo: repo)
            {batch, result, System.monotonic_time(:microsecond) - start}
          end,
          max_concurrency: max(state.config.flush_concurrency, 1),
          ordered: false,
          timeout: :infinity
        )
        |> Enum.reduce({0, state}, fn
          {:ok, {batch, result, duration}}, {total, acc} ->
            {flushed, acc} = apply_result(batch, result, duration, acc)
            {total + flushed, acc}

          {:exit, reason}, {total, acc} ->
            Logger.error(
              "[ExecutionBuffer] flush task exited (#{inspect(reason)}); rows kept for retry"
            )

            emit_error_telemetry(:bulk_insert_retrying)
            {total, acc}
        end)
    end
  end

  defp drain_until_stalled(state, acc) do
    case drain(state, state.config.max_rows_per_tick) do
      {0, state} -> {acc, state}
      {n, state} -> drain_until_stalled(state, acc + n)
    end
  end

  defp select_batch(max_rows) do
    case :ets.select(@buffer_table, [{{:"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}], max_rows) do
      {rows, _continuation} -> Enum.filter(rows, &insertable?/1)
      :"$end_of_table" -> []
    end
  rescue
    ArgumentError ->
      Logger.error("[ExecutionBuffer] buffer table missing on select; nothing drained")
      []
  end

  # A row in any other shape (one queued before a code reload changed it)
  # can never be inserted. Kept, it would crash no flush but sit in the table
  # for good, holding the flusher at its retry back-off; it is quarantined
  # as a poison row is: logged at error level and removed.
  defp insertable?({_id, {%{}, _at, _mono}}), do: true

  defp insertable?({id, value}) do
    Logger.error(
      "[ExecutionBuffer] QUARANTINED row #{inspect(id)} — not a queued execution " <>
        "(#{inspect(value, limit: 5)}) and will NOT be recorded"
    )

    :ets.delete(@buffer_table, id)
    emit_error_telemetry(:malformed_row_quarantined)
    false
  end

  defp apply_result(batch, {:ok, _inserted}, duration, state) do
    Enum.each(batch, fn {id, {record, at, _mono}} -> durable(id, record, at) end)
    emit_insert_telemetry(length(batch), duration)
    {length(batch), %{state | flushes: state.flushes + 1}}
  end

  # The retry, salvage and quarantine policy every recording buffer shares.
  defp apply_result(batch, {:error, class, error}, _duration, state) do
    by_id = Map.new(batch)

    ctx = %{
      table: "pipeline_executions",
      log_prefix: "[ExecutionBuffer]",
      insert: &RecordingRetry.insert_classified(&1, &2, repo: Engine.traffic_repo()),
      durable: fn id ->
        {record, at, _mono} = Map.fetch!(by_id, id)
        durable(id, record, at)
      end,
      discard: fn id -> :ets.delete(@buffer_table, id) end,
      telemetry: &emit_error_telemetry/1
    }

    rows = Enum.map(batch, fn {id, {record, _at, mono}} -> {id, record, mono} end)
    {RecordingRetry.handle_failed_batch(class, error, rows, ctx), state}
  end

  defp durable(id, record, at) do
    :ets.delete(@buffer_table, id)
    Engine.execution_written(record)
    if StreamBuffer.fresh?(at), do: Engine.broadcast_execution(record)
  end

  defp schedule_flush(interval), do: Process.send_after(self(), :flush_tick, interval)

  # One chain only: any other pending tick is cancelled.
  defp reschedule(state, delay) do
    if state.flush_timer, do: Process.cancel_timer(state.flush_timer)

    %{
      state
      | flush_timer: schedule_flush(delay),
        last_tick_mono: System.monotonic_time(:millisecond)
    }
  end

  defp buffered_count do
    case :ets.info(@buffer_table, :size) do
      n when is_integer(n) -> n
      _missing -> 0
    end
  end

  # `Map.get`: a flusher whose state predates `waiters` (a code reload
  # under a running node) must not crash.
  defp waiters(state), do: Map.get(state, :waiters, RecordingWatermark.none_held())

  defp release_waiters(state),
    do: Map.put(state, :waiters, RecordingWatermark.release(watermark(), waiters(state)))

  defp emit_insert_telemetry(count, duration_us) do
    :telemetry.execute(
      [:alternera, :pipeline_execution_buffer, :insert],
      %{count: count, duration_us: duration_us},
      %{}
    )
  end

  defp emit_error_telemetry(error_type) do
    :telemetry.execute(
      [:alternera, :pipeline_execution_buffer, :error],
      %{count: 1},
      %{error_type: error_type}
    )
  end
end

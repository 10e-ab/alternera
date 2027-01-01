defmodule Alternera.Pipelines.ExecutionBuffer do
  @moduledoc """
  Buffer for `pipeline_executions` inserts, drained by the same flusher as
  `Proxy.ExchangeBuffer` (`Proxy.RecordingFlusher`).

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

  The flusher hands out chunks of ids, and each chunk's task
  (`flush_chunk/1`) reads its rows, writes them in one insert and does the
  work after it. A row leaves the table only when it is durable
  or quarantined as poison (`RecordingRetry.handle_failed_batch/4`); the
  table is owned by `RecordingBufferTables`, so it survives a crash of
  the flusher. Each durable row is broadcast on its tenant's
  `:pipeline_executions` stream, unless it waited so long that the live
  tail would show it as news (`StreamBuffer.fresh?/1`).

  It starts before `ExchangeBuffer`, so it stops after it: the executions
  `ExchangeBuffer` queues while it drains at shutdown are still written.

  The table is bounded by holding its producers at a watermark
  (`Proxy.RecordingWatermark`, the two node-wide marks and no tenant
  share): `enqueue/1` queues its records and then waits, above
  `high_water_rows`, until the drain has made room for it under the
  mark. The producer is the `ExchangeBuffer` flush task that made the
  exchange rows durable, so with every such task held the exchange buffer
  stops draining, grows to its own high mark and
  holds the connection processes in turn: the chain ends at the clients.

  ## Configuration (`config :alternera, :pipeline_execution_buffer`)
  - `flush_interval_ms`: ms between drain passes when idle (default: 100)
  - `flush_batch_size`: rows per `insert_all` (default: 100)
  - `flush_concurrency`: concurrent inserts per pass (default: 4)
  - `max_rows_per_tick`: ids picked at a time (default: 5000)
  - `watchdog_interval`: ms between checks that the passes still run (default: 5000)
  - `high_water_rows`: depth above which producers are held (default: 200000)
  - `low_water_rows`: depth at which a stretch of holding counts as over, for
    the log (default: 100000)
  """

  @behaviour Alternera.Proxy.RecordingFlusher

  require Logger

  alias Alternera.Pipelines.Engine
  alias Alternera.Proxy.RecordingBufferTables
  alias Alternera.Proxy.RecordingFlusher
  alias Alternera.Proxy.RecordingRetry
  alias Alternera.Proxy.RecordingSpool
  alias Alternera.Proxy.RecordingWatermark
  alias Alternera.StreamBuffer

  @buffer_table :pipeline_execution_buffer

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
  @impl RecordingFlusher
  def watermark do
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

  @impl RecordingFlusher
  def event_prefix, do: [:alternera, :pipeline_execution_buffer]

  # Client API

  def start_link(opts \\ []) do
    get = fn key, value -> Keyword.get(opts, key, default(key, value)) end

    RecordingFlusher.start_link(__MODULE__, %{
      flush_interval: get.(:flush_interval_ms, 100),
      flush_batch_size: get.(:flush_batch_size, 100),
      flush_concurrency: get.(:flush_concurrency, 4),
      max_rows_per_tick: get.(:max_rows_per_tick, 5_000),
      watchdog_interval: get.(:watchdog_interval, 5_000)
    })
  end

  @doc false
  # The flusher drains when it stops, so it needs the recording buffers' shutdown budget.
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

  @doc "Rows waiting in the table, chunks written and producers held."
  def stats, do: RecordingFlusher.stats(__MODULE__)

  @doc "Drains the table to the database now. `{:ok, flushed_count}`."
  def flush, do: RecordingFlusher.flush(__MODULE__)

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

  # The buffer's side of the flusher (`RecordingFlusher`)

  @impl RecordingFlusher
  def buffered_count, do: RecordingFlusher.count_rows(@buffer_table)

  @impl RecordingFlusher
  def select_ids(max), do: RecordingFlusher.ids(__MODULE__, @buffer_table, max)

  @impl RecordingFlusher
  def spoolable(max, accept?) do
    RecordingFlusher.pick(
      @buffer_table,
      {:"$1", {%{tenant_id: :"$2"}, :_, :_}},
      max,
      &accept?.(Ecto.UUID.load!(&1))
    )
  end

  @impl RecordingFlusher
  def spool_chunk(tenant, ids, opts) do
    rows = Enum.flat_map(ids, &:ets.lookup(@buffer_table, &1))
    records = Enum.map(rows, fn {_id, {record, _at, _mono}} -> record end)
    entries = [{:rows, "pipeline_executions", records}]

    case RecordingSpool.append(Ecto.UUID.load!(tenant), length(records), entries, opts) do
      :ok ->
        Enum.each(rows, fn {id, {record, at, _mono}} -> durable(id, record, at) end)
        {:flushed, length(rows)}

      {:error, _reason} ->
        {:flushed, 0}
    end
  end

  # One chunk, in its task. A quarantined row counts as done: it is gone.
  @impl RecordingFlusher
  def flush_chunk(ids) do
    rows = RecordingFlusher.rows(__MODULE__, @buffer_table, ids)
    {batch, malformed} = Enum.split_with(rows, &match?({_id, {%{}, _at, _mono}}, &1))

    Enum.each(malformed, &quarantine/1)
    {:flushed, length(malformed) + insert(batch)}
  end

  # A row in any other shape (one queued before a code reload changed it)
  # can never be inserted. Kept, it would sit in the table for good, holding
  # the flusher at its retry back-off; it is quarantined as a poison row is:
  # logged at error level and removed.
  defp quarantine({id, value}) do
    Logger.error(
      "[ExecutionBuffer] QUARANTINED row #{inspect(id)} — not a queued execution " <>
        "(#{inspect(value, limit: 5)}) and will NOT be recorded"
    )

    :ets.delete(@buffer_table, id)
    emit_error_telemetry(:malformed_row_quarantined)
  end

  defp insert([]), do: 0

  defp insert(batch) do
    start = System.monotonic_time(:microsecond)
    records = Enum.map(batch, fn {_id, {record, _at, _mono}} -> record end)

    case insert_records("pipeline_executions", records) do
      {:ok, _inserted} ->
        duration = System.monotonic_time(:microsecond) - start
        Enum.each(batch, fn {id, {record, at, _mono}} -> durable(id, record, at) end)
        emit_insert_telemetry(length(batch), duration)
        length(batch)

      {:error, class, error} ->
        salvage(class, error, batch)
    end
  end

  defp insert_records(table, records),
    do: RecordingRetry.insert_classified(table, records, repo: Engine.traffic_repo())

  # The retry, salvage and quarantine policy every recording buffer shares.
  defp salvage(class, error, batch) do
    by_id = Map.new(batch)
    rows = Enum.map(batch, fn {id, {record, _at, mono}} -> {id, record, mono} end)

    RecordingRetry.handle_failed_batch(class, error, rows, %{
      table: "pipeline_executions",
      log_prefix: "[ExecutionBuffer]",
      insert: &insert_records/2,
      durable: fn id ->
        {record, at, _mono} = Map.fetch!(by_id, id)
        durable(id, record, at)
      end,
      discard: fn id -> :ets.delete(@buffer_table, id) end,
      telemetry: &emit_error_telemetry/1
    })
  end

  defp durable(id, record, at) do
    :ets.delete(@buffer_table, id)
    Engine.execution_written(record)
    if StreamBuffer.fresh?(at), do: Engine.broadcast_execution(record)
  end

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

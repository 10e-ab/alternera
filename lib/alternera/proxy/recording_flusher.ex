defmodule Alternera.Proxy.RecordingFlusher do
  @moduledoc """
  The process that drains a recording buffer's ETS table to the database,
  shared by every recording buffer: `ExchangeBuffer`, `ConnectionBuffer`,
  `WebSocketSessionBuffer`, `WebSocketMessageBuffer`,
  `Pipelines.ExecutionBuffer` and `Testing.TestExecutionBuffer`.

  A buffer is a module with this behaviour: it owns the shape of its rows,
  how they are queued and how a chunk of them is written. This process,
  registered under the buffer's name, owns when that happens: it ticks on
  `flush_interval`, hands chunks of ids to tasks, keeps going while a
  backlog remains, backs off when nothing drains, lets held producers go
  (`RecordingWatermark`), restarts a stopped chain of ticks and drains what
  is left when it stops.

  ## The passes

  A drain pass is chunks of ids, at most `flush_concurrency` of them in a
  task of their own at a time. This process only picks the ids; each chunk's
  task reads its own rows, writes them and, once they are durable, deletes
  them and does their post-insert work (`c:flush_chunk/1`). The chunks hold
  disjoint ids, so no two tasks touch one row. A chunk that fails is salvaged
  in its task (`RecordingRetry.handle_failed_batch/4`): row by row it can
  take seconds, in which this process has other chunks to start and producers
  to let go. A crashed chunk leaves its rows for the next pass. Rows leave
  the buffer table ONLY on durable success or as quarantined poison.

  The pass is not waited for: each finished chunk is a message, on which the
  next chunk starts and held producers are let go. When every chunk is taken
  and rows remain, the pass picks more ids instead of ending, so a slow chunk
  keeps no other from starting. (Passes of 5,000 rows used to end with their
  slowest chunk, the other connections idle and every producer held for that
  long.) While chunks are running it picks only full ones, so light traffic is
  not written a few rows at a time; the next tick takes what is left. A chunk
  that leaves a row behind stops the picking: the next pass, after the
  back-off when nothing was drained, takes that row again.

  Why the tasks do the row work: with this process selecting the rows and
  handing each chunk to its task, every pass copied up to `max_rows_per_tick`
  rows of several KB twice (out of the table, then into the tasks) and ran
  every row's broadcast and execution enqueue one after another. Sampled
  2026-12-01 under a 20,000+ req/s cached GET load, the exchange buffer's
  process was busy half the time doing that alone while the database waited.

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

  alias Alternera.Proxy.RecordingBufferTables
  alias Alternera.Proxy.RecordingWatermark

  @typedoc "How a buffer is drained; `watchdog_interval` may be left out."
  @type config :: %{
          required(:flush_interval) => pos_integer(),
          required(:flush_batch_size) => pos_integer(),
          required(:flush_concurrency) => pos_integer(),
          required(:max_rows_per_tick) => pos_integer(),
          optional(:watchdog_interval) => pos_integer()
        }

  @doc "The watermark the buffer holds its producers at, nil when it holds none."
  @callback watermark() :: RecordingWatermark.spec() | nil

  @doc "The telemetry prefix of the buffer's `:buffer_size` and `:error` events."
  @callback event_prefix() :: [atom(), ...]

  @doc "How many rows wait in the buffer, 0 when its table is missing."
  @callback buffered_count() :: non_neg_integer()

  @doc "Up to `max` ids of waiting rows, never more; the rows stay in the table."
  @callback select_ids(max :: pos_integer()) :: [term()]

  @doc """
  Writes the rows of `ids`, in the task this process started for it, and
  answers how many of the ids are done. Fewer than were given means some are
  kept for a later pass.
  """
  @callback flush_chunk(ids :: [term()]) :: {:flushed, non_neg_integer()}

  # When a drain pass makes no progress but rows remain (transient DB error),
  # back off this long before retrying instead of hot-spinning.
  @retry_interval_ms 1_000

  @default_watchdog_interval_ms 5_000

  # What `flush/1` asks `c:select_ids/1` for. Not the count of rows: with others
  # arriving, that many could leave out one that was waiting.
  @every_row 1_000_000_000

  # Client API

  @doc "Starts the flusher of `buffer`, registered under the buffer's name."
  @spec start_link(module(), config()) :: GenServer.on_start()
  def start_link(buffer, config) do
    config = Map.put_new(config, :watchdog_interval, @default_watchdog_interval_ms)
    GenServer.start_link(__MODULE__, {buffer, config}, name: buffer)
  end

  @doc "`buffer_size`, `flushes` and `held_producers` of `buffer`."
  @spec stats(module()) :: map()
  def stats(buffer), do: GenServer.call(buffer, :stats)

  @doc """
  Writes the rows that wait in `buffer` now and returns `{:ok, flushed_count}`;
  those the database does not take yet stay. Rows that arrive meanwhile are left to the next pass:
  draining until nothing is left would keep the caller for as long as rows keep
  coming, and one caller (`WebSocketRecorder`) serves every tenant.
  """
  @spec flush(module()) :: {:ok, non_neg_integer()}
  def flush(buffer), do: GenServer.call(buffer, :flush, 30_000)

  @doc """
  Has `buffer` pick rows now rather than at its next tick, for a row that
  something waits for. Does nothing while the flusher is restarting: it starts
  with a tick.
  """
  @spec wake(module()) :: :ok
  def wake(buffer) do
    if pid = Process.whereis(buffer), do: send(pid, :flush_tick)
    :ok
  end

  # What the buffers' callbacks share

  @doc "The rows in `table`, 0 when it is missing (`c:buffered_count/0`)."
  @spec count_rows(atom()) :: non_neg_integer()
  def count_rows(table) do
    case :ets.info(table, :size) do
      n when is_integer(n) -> n
      # `:undefined`, which is greater than any number.
      _missing -> 0
    end
  end

  @doc """
  Up to `max` ids of a table of `{id, value}` rows (`c:select_ids/1`).
  """
  @spec ids(module(), atom(), pos_integer()) :: [term()]
  def ids(buffer, table, max) do
    case :ets.select(table, [{{:"$1", :_}, [], [:"$1"]}], max) do
      {ids, _continuation} -> ids
      :"$end_of_table" -> []
    end
  rescue
    ArgumentError ->
      Logger.error("#{label(buffer)} buffer table missing on select_ids; returning no ids")
      []
  end

  @doc "The rows of `ids` that are still in `table`, for a chunk's task."
  @spec rows(module(), atom(), [term()]) :: [tuple()]
  def rows(buffer, table, ids) do
    Enum.flat_map(ids, &:ets.lookup(table, &1))
  rescue
    ArgumentError ->
      Logger.error("#{label(buffer)} buffer table missing on lookup; chunk skipped")
      []
  end

  # How long without a pass counts as stopped: well past the slowest normal
  # cadence (the retry back-off), and never under one watchdog interval.
  @doc false
  def stall_after_ms(config),
    do: Enum.max([config.watchdog_interval, 3 * @retry_interval_ms, 10 * config.flush_interval])

  # Server

  @impl true
  def init({buffer, config}) do
    # Without this the supervisor's `:shutdown` exit signal kills the process
    # outright and `terminate/2` never runs — rows still in the ETS table at
    # a clean SIGTERM were lost, and the flush-on-shutdown below was dead
    # code. Trapping turns the signal into the parent-EXIT message that
    # GenServer routes to `terminate/2`.
    Process.flag(:trap_exit, true)
    RecordingBufferTables.ensure_tables!(buffer)

    Logger.info(
      "#{label(buffer)} Started (decoupled flusher): flush_interval=#{config.flush_interval}ms, " <>
        "batch_size=#{config.flush_batch_size}, concurrency=#{config.flush_concurrency}, " <>
        "max_rows_per_tick=#{config.max_rows_per_tick}"
    )

    {:ok, _ref} = :timer.send_interval(config.watchdog_interval, :watchdog)

    {:ok,
     %{
       buffer: buffer,
       config: config,
       flush_timer: schedule_flush(0),
       flushes: 0,
       last_tick_mono: System.monotonic_time(:millisecond),
       waiters: RecordingWatermark.none_held(),
       pass: nil
     }}
  end

  @impl true
  def handle_call(:flush, _from, state) do
    {total, state} = drain_waiting(state)
    {:reply, {:ok, total}, release_waiters(state)}
  end

  # A producer that is held (`RecordingWatermark.await/5`): answered here
  # when there is room, otherwise by `release_waiters/1` after the chunk that
  # makes it.
  def handle_call({:await_capacity, tenant, reason}, from, state) do
    case RecordingWatermark.await(
           state.buffer.watermark(),
           state.waiters,
           from,
           tenant,
           reason
         ) do
      {:reply, :ok, waiters} -> {:reply, :ok, %{state | waiters: waiters}}
      {:noreply, waiters} -> {:noreply, %{state | waiters: waiters}}
    end
  end

  def handle_call(:stats, _from, state) do
    stats = %{
      buffer_size: state.buffer.buffered_count(),
      flushes: state.flushes,
      held_producers: RecordingWatermark.held_count(state.waiters)
    }

    {:reply, stats, state}
  end

  # A tick starts a pass, or picks up rows that arrived during the one that
  # is going: with one slow chunk out, nothing else would before it ends.
  @impl true
  def handle_info(:flush_tick, state) do
    state = if state.pass, do: state, else: start_pass(state)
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
    quiet_ms = System.monotonic_time(:millisecond) - state.last_tick_mono

    if quiet_ms > stall_after_ms(state.config) do
      Logger.error(
        "#{label(state.buffer)} no drain pass for #{quiet_ms}ms " <>
          "(#{state.buffer.buffered_count()} rows buffered, " <>
          "flush timer #{inspect(Process.read_timer(state.flush_timer))}) — the flush chain had " <>
          "stopped; restarting it"
      )

      emit_error(state.buffer, :flush_chain_stalled)
      {:noreply, reschedule(state, 0)}
    else
      {:noreply, state}
    end
  end

  # A message nobody sends this process on purpose (a stray exit from a
  # linked process, a late reply): logged rather than crashing the flusher.
  def handle_info(message, state), do: ignore_message(message, state)

  defp ignore_message(message, state) do
    Logger.warning(
      "#{label(state.buffer)} unexpected message ignored: #{inspect(message, limit: 20)}"
    )

    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    {flushed, _state} = drain_until_stalled(state, 0)

    if flushed > 0 do
      Logger.info("#{label(state.buffer)} Flushed #{flushed} records on shutdown")
    end

    :ok
  end

  # ── a pass ──────────────────────────────────────────────────────────────

  defp start_pass(state),
    do: %{state | pass: %{chunks: [], running: %{}, drained: 0, refill?: true}}

  # Starts chunks up to the concurrency; ends the pass when none is running
  # and none is left. `at_least`: the rows worth picking while others run.
  defp continue_pass(state, at_least \\ nil) do
    state = state |> refill_pass(at_least || state.config.flush_batch_size) |> start_chunks()

    if map_size(state.pass.running) == 0, do: end_pass(state), else: state
  end

  defp refill_pass(%{pass: %{chunks: [], refill?: true} = pass} = state, at_least) do
    emit_size(state.buffer)
    taken = pass.running |> Map.values() |> Enum.concat() |> MapSet.new()

    # The rows of running chunks are still in the table: asked for on top,
    # and left out.
    ids =
      (state.config.max_rows_per_tick + MapSet.size(taken))
      |> state.buffer.select_ids()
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
    if map_size(running) < max(state.config.flush_concurrency, 1) do
      buffer = state.buffer
      task = Task.async(fn -> buffer.flush_chunk(ids) end)
      pass = %{pass | chunks: rest, running: Map.put(running, task.ref, ids)}
      start_chunks(%{state | pass: pass})
    else
      state
    end
  end

  defp start_chunks(state), do: state

  defp chunk_message(ref, message, state) do
    case state.pass do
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
            "#{label(state.buffer)} flush task exited (#{inspect(reason)}); rows kept for retry"
          )

          emit_error(state.buffer, :bulk_insert_retrying)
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
    if watermark = state.buffer.watermark(), do: RecordingWatermark.resync_tenant_rows(watermark)
    state = release_waiters(%{state | pass: nil})
    emit_size(state.buffer)

    delay =
      cond do
        state.buffer.buffered_count() == 0 -> state.config.flush_interval
        drained > 0 -> 0
        true -> @retry_interval_ms
      end

    reschedule(state, delay)
  end

  # Drains the ids that wait now, waited for here (`flush/1`). The running
  # chunks of a pass that is going are finished first, and the rows it had not
  # started are among those picked after it.
  defp drain_waiting(%{pass: nil} = state) do
    ids = state.buffer.select_ids(@every_row)
    drain_ids(state, ids, MapSet.new(ids), 0)
  end

  defp drain_waiting(%{pass: pass} = state) do
    state = %{state | pass: %{pass | chunks: [], refill?: false}}
    {before, state} = finish_pass(continue_pass(state), pass.drained)
    {n, state} = drain_waiting(state)
    {before + n, state}
  end

  # Pass after pass over `waiting` alone, until none of it is left or a pass
  # makes no progress: an id can need two, as a connection does whose close came
  # while its row was being written. Without ids it is an empty pass, which puts
  # the next tick a full interval away as any other does.
  defp drain_ids(state, ids, waiting, acc) do
    chunks = Enum.chunk_every(ids, state.config.flush_batch_size)
    state = %{state | pass: %{chunks: chunks, running: %{}, drained: 0, refill?: false}}
    {n, state} = finish_pass(continue_pass(state), 0)

    if n > 0 do
      left = @every_row |> state.buffer.select_ids() |> Enum.filter(&MapSet.member?(waiting, &1))
      drain_ids(state, left, waiting, acc + n)
    else
      {acc, state}
    end
  end

  # Drain repeatedly until a pass makes no progress (buffer empty, or only
  # transient-failing rows remain), waiting for each chunk here; used at
  # shutdown, when no more rows come. A pass that is going is finished first, and says
  # nothing about the rows that came after it began: whatever it saved, a
  # pass of its own follows.
  defp drain_until_stalled(state, acc) do
    going? = state.pass != nil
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

  # ── helpers ─────────────────────────────────────────────────────────────

  defp release_waiters(state) do
    case state.buffer.watermark() do
      nil -> state
      watermark -> %{state | waiters: RecordingWatermark.release(watermark, state.waiters)}
    end
  end

  defp schedule_flush(interval), do: Process.send_after(self(), :flush_tick, interval)

  # The next pass, with any other pending tick cancelled: one chain only.
  defp reschedule(state, delay) do
    Process.cancel_timer(state.flush_timer)

    %{
      state
      | flush_timer: schedule_flush(delay),
        last_tick_mono: System.monotonic_time(:millisecond)
    }
  end

  defp label(buffer), do: "[#{buffer |> Module.split() |> List.last()}]"

  defp emit_error(buffer, error_type) do
    :telemetry.execute(buffer.event_prefix() ++ [:error], %{count: 1}, %{error_type: error_type})
  end

  defp emit_size(buffer) do
    :telemetry.execute(
      buffer.event_prefix() ++ [:buffer_size],
      %{size: buffer.buffered_count()},
      %{}
    )
  end
end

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

  alias ReactiveProxy.Testing.TestExecutionRecorder
  alias ReactiveProxy.TrafficRepo

  @buffer_table :test_execution_buffer
  @default_flush_interval 200
  @default_flush_batch_size 50

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Buffers an execution for async batch insert.

  `execution_data` is the map that would be passed to `TestExecutionRecorder.create/1`.
  `broadcast_fn` is a 1-arity function called with the record_id after successful insert.
  """
  def record_async(execution_data, broadcast_fn) do
    GenServer.cast(__MODULE__, {:record, execution_data, broadcast_fn})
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
    if :ets.whereis(@buffer_table) == :undefined do
      :ets.new(@buffer_table, [
        :named_table,
        :public,
        :set,
        {:write_concurrency, true},
        {:read_concurrency, true}
      ])
    end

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
  def handle_cast({:record, execution_data, broadcast_fn}, state) do
    {record_id, db_record} = TestExecutionRecorder.build_db_record(execution_data)
    ts = System.monotonic_time(:millisecond)
    :ets.insert(@buffer_table, {record_id, {db_record, execution_data, broadcast_fn, ts}})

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
    db_records =
      Enum.map(batch, fn {_id, {db_record, _data, _broadcast_fn, _ts}} -> db_record end)

    try do
      case TrafficRepo.insert_all("test_executions", db_records) do
        {n, _} when n > 0 ->
          Enum.each(batch, fn {record_id, {_db_record, execution_data, broadcast_fn, _ts}} ->
            :ets.delete(@buffer_table, record_id)

            try do
              broadcast_fn.(record_id, execution_data)
            rescue
              error ->
                Logger.error("[TestExecutionBuffer] Broadcast failed: #{inspect(error)}")
            end
          end)

          state = put_in(state, [:stats, :flushed], state.stats.flushed + n)
          state = put_in(state, [:stats, :flushes], state.stats.flushes + 1)
          {n, state}

        error ->
          Logger.error("[TestExecutionBuffer] Bulk insert failed: #{inspect(error)}")
          {0, state}
      end
    rescue
      e in Postgrex.Error ->
        Logger.warning(
          "[TestExecutionBuffer] Batch insert failed, retrying individually: #{inspect(e)}"
        )

        flush_individually(batch, state)
    end
  end

  defp flush_individually(batch, state) do
    Enum.reduce(batch, {0, state}, fn {record_id, {db_record, execution_data, broadcast_fn, _ts}},
                                      {flushed, acc_state} ->
      try do
        case TrafficRepo.insert_all("test_executions", [db_record]) do
          {1, _} ->
            :ets.delete(@buffer_table, record_id)

            try do
              broadcast_fn.(record_id, execution_data)
            rescue
              error ->
                Logger.error("[TestExecutionBuffer] Broadcast failed: #{inspect(error)}")
            end

            acc_state = put_in(acc_state, [:stats, :flushed], acc_state.stats.flushed + 1)
            {flushed + 1, acc_state}

          _ ->
            :ets.delete(@buffer_table, record_id)
            {flushed, acc_state}
        end
      rescue
        e in Postgrex.Error ->
          Logger.error(
            "[TestExecutionBuffer] Discarding record #{record_id}: #{inspect(e.postgres[:detail])}"
          )

          :ets.delete(@buffer_table, record_id)
          {flushed, acc_state}
      end
    end)
    |> then(fn {flushed, state} ->
      if flushed > 0 do
        put_in(state, [:stats, :flushes], state.stats.flushes + 1)
      else
        state
      end
      |> then(&{flushed, &1})
    end)
  end

  defp schedule_flush(interval) do
    Process.send_after(self(), :flush_timer, interval)
  end
end

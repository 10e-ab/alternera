defmodule ReactiveProxy.Proxy.ExchangeBuffer do
  @moduledoc """
  Adaptive buffer for HTTP exchange inserts.

  Under normal load: Single inserts for immediate visibility.
  Under high load: Buffers records and bulk inserts to reduce DB pool pressure.

  ## How it works

  1. Tracks insert rate using a sliding window counter
  2. When rate exceeds threshold, switches to buffering mode
  3. In buffering mode, records accumulate in ETS and flush periodically
  4. When rate drops below threshold, switches back to single inserts
  5. Broadcasts happen AFTER successful DB insert (preserving current behavior)

  ## Configuration

  - `buffer_threshold`: Inserts/sec to trigger buffering (default: 500)
  - `flush_interval`: Ms between flushes when buffering (default: 100)
  - `flush_batch_size`: Max records per flush (default: 100)
  - `rate_window`: Seconds for rate calculation (default: 5)
  """

  use GenServer
  require Logger

  alias ReactiveProxy.Proxy.HttpExchangeRecorder
  alias ReactiveProxy.Proxy.RecordingRetry
  alias ReactiveProxy.Proxy.RoutingRuleEngine
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.StreamBuffer

  # Configuration defaults
  defp default_buffer_threshold,
    do: Defaults.exchange_buffer(:buffer_threshold, 500)

  defp default_flush_interval,
    do: Defaults.exchange_buffer(:flush_interval_ms, 100)

  defp default_flush_batch_size,
    do: Defaults.exchange_buffer(:flush_batch_size, 100)

  defp default_rate_window, do: Defaults.exchange_buffer(:rate_window_s, 5)

  defp default_cooldown_threshold,
    do: Defaults.exchange_buffer(:cooldown_threshold, 300)

  # ETS tables
  @buffer_table :exchange_buffer
  @rate_table :exchange_rate_counter

  # Interval between retry flushes while failed rows are parked in the buffer
  # table outside buffering mode (transient DB errors — see RecordingRetry).
  @retry_interval_ms 1_000

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Records an exchange, either directly or via buffer depending on load.

  Returns:
  - `{:ok, :inserted}` - Single insert completed
  - `{:ok, :buffered}` - Added to buffer for later flush
  - `{:error, reason}` - Insert failed
  """
  def record_exchange(db_record, exchange, opts \\ []) do
    GenServer.call(__MODULE__, {:record, db_record, exchange, opts})
  end

  @doc """
  Async version - doesn't wait for result.
  """
  def record_exchange_async(db_record, exchange, opts \\ []) do
    GenServer.cast(__MODULE__, {:record, db_record, exchange, opts})
  end

  @doc """
  Returns current buffer statistics.
  """
  def stats do
    GenServer.call(__MODULE__, :stats)
  end

  @doc """
  Forces an immediate flush of the buffer.
  """
  def flush do
    GenServer.call(__MODULE__, :flush, 30_000)
  end

  @doc """
  Returns whether buffering is currently active.
  """
  def buffering_active? do
    GenServer.call(__MODULE__, :buffering_active?)
  end

  # Server Implementation

  @impl true
  def init(opts) do
    # Create ETS tables
    create_ets_tables()

    # Configuration
    config = %{
      buffer_threshold: Keyword.get(opts, :buffer_threshold, default_buffer_threshold()),
      cooldown_threshold: Keyword.get(opts, :cooldown_threshold, default_cooldown_threshold()),
      flush_interval: Keyword.get(opts, :flush_interval, default_flush_interval()),
      flush_batch_size: Keyword.get(opts, :flush_batch_size, default_flush_batch_size()),
      rate_window: Keyword.get(opts, :rate_window, default_rate_window())
    }

    state = %{
      config: config,
      buffering: false,
      flush_timer: nil,
      retry_timer: nil,
      stats: %{
        total_inserts: 0,
        buffered_inserts: 0,
        direct_inserts: 0,
        flushes: 0,
        mode_switches: 0
      }
    }

    # Schedule rate cleanup
    schedule_rate_cleanup(config.rate_window * 1000)

    Logger.info(
      "[ExchangeBuffer] Started with threshold=#{config.buffer_threshold}/sec, " <>
        "flush_interval=#{config.flush_interval}ms, batch_size=#{config.flush_batch_size}"
    )

    # Rows can survive a crash of this process (the table is owned by
    # RecordingBufferTables) — drain anything a previous incarnation left.
    state =
      case :ets.info(@buffer_table, :size) do
        0 ->
          state

        leftover ->
          Logger.info(
            "[ExchangeBuffer] #{leftover} buffered records survived a restart, draining"
          )

          ensure_retry_scheduled(state, 0)
      end

    {:ok, state}
  end

  @impl true
  def handle_call({:record, db_record, exchange, opts}, _from, state) do
    # Increment rate counter
    increment_rate_counter()

    # Check current rate and decide mode
    current_rate = calculate_current_rate(state.config.rate_window)
    state = maybe_switch_mode(state, current_rate)

    {result, state} =
      if state.buffering do
        # Buffer the record
        buffer_record(db_record, exchange, opts)
        {{:ok, :buffered}, update_stats(state, :buffered)}
      else
        # Direct insert
        case do_single_insert(db_record, exchange, opts) do
          :ok ->
            {{:ok, :inserted}, update_stats(state, :direct)}

          :buffered_for_retry ->
            {{:ok, :buffered}, state |> update_stats(:buffered) |> ensure_retry_scheduled()}

          {:error, reason} ->
            {{:error, reason}, state}
        end
      end

    {:reply, result, state}
  end

  @impl true
  def handle_call(:stats, _from, state) do
    current_rate = calculate_current_rate(state.config.rate_window)
    buffer_size = :ets.info(@buffer_table, :size)

    stats =
      Map.merge(state.stats, %{
        buffering: state.buffering,
        current_rate: current_rate,
        buffer_size: buffer_size,
        threshold: state.config.buffer_threshold
      })

    {:reply, stats, state}
  end

  @impl true
  def handle_call(:flush, _from, state) do
    {flushed, state} = do_flush(state)
    {:reply, {:ok, flushed}, maybe_schedule_retry(state)}
  end

  @impl true
  def handle_call(:buffering_active?, _from, state) do
    {:reply, state.buffering, state}
  end

  @impl true
  def handle_cast({:record, db_record, exchange, opts}, state) do
    # Increment rate counter
    increment_rate_counter()

    # Check current rate and decide mode
    current_rate = calculate_current_rate(state.config.rate_window)
    state = maybe_switch_mode(state, current_rate)

    state =
      if state.buffering do
        buffer_record(db_record, exchange, opts)
        update_stats(state, :buffered)
      else
        case do_single_insert(db_record, exchange, opts) do
          :ok -> update_stats(state, :direct)
          :buffered_for_retry -> state |> update_stats(:buffered) |> ensure_retry_scheduled()
          {:error, _reason} -> state
        end
      end

    {:noreply, state}
  end

  @impl true
  def handle_info(:flush_timer, state) do
    {_flushed, state} = do_flush(state)

    # Reschedule if still buffering
    state =
      if state.buffering do
        %{state | flush_timer: schedule_flush(state.config.flush_interval)}
      else
        %{state | flush_timer: nil}
      end

    {:noreply, maybe_schedule_retry(state)}
  end

  @impl true
  def handle_info(:retry_timer, state) do
    state = %{state | retry_timer: nil}
    {_flushed, state} = do_flush(state)
    {:noreply, maybe_schedule_retry(state)}
  end

  @impl true
  def handle_info(:rate_cleanup, state) do
    cleanup_old_rate_entries(state.config.rate_window)
    schedule_rate_cleanup(state.config.rate_window * 1000)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    # Flush remaining records on shutdown
    {flushed, _state} = do_flush(state)

    if flushed > 0 do
      Logger.info("[ExchangeBuffer] Flushed #{flushed} records on shutdown")
    end

    :ok
  end

  # Private Functions

  @doc false
  # Consumed by RecordingBufferTables, which creates (and owns) these tables
  # before this buffer starts so buffered rows survive a crash of this process.
  def ets_table_specs do
    [
      # Buffer table: stores {id, {db_record, exchange, opts, timestamp}}
      {@buffer_table,
       [:named_table, :public, :set, {:write_concurrency, true}, {:read_concurrency, true}]},
      # Rate counter: stores {second_timestamp, count}
      {@rate_table, [:named_table, :public, :set, {:write_concurrency, true}]}
    ]
  end

  defp create_ets_tables do
    # Fallback for standalone starts (tests) — in the application tree the
    # tables already exist, created by RecordingBufferTables.
    for {name, opts} <- ets_table_specs() do
      if :ets.whereis(name) == :undefined do
        :ets.new(name, opts)
      end
    end
  end

  defp increment_rate_counter do
    second = System.system_time(:second)
    :ets.update_counter(@rate_table, second, {2, 1}, {second, 0})
  end

  defp calculate_current_rate(window_seconds) do
    now = System.system_time(:second)
    start_time = now - window_seconds

    # Sum all counts in the window
    :ets.foldl(
      fn {second, count}, acc ->
        if second >= start_time, do: acc + count, else: acc
      end,
      0,
      @rate_table
    ) / window_seconds
  end

  defp cleanup_old_rate_entries(window_seconds) do
    cutoff = System.system_time(:second) - window_seconds - 1

    :ets.foldl(
      fn {second, _count}, acc ->
        if second < cutoff do
          :ets.delete(@rate_table, second)
        end

        acc
      end,
      nil,
      @rate_table
    )
  end

  defp maybe_switch_mode(state, current_rate) do
    cond do
      # Switch to buffering if rate exceeds threshold
      not state.buffering and current_rate >= state.config.buffer_threshold ->
        Logger.info(
          "[ExchangeBuffer] Switching to BUFFERING mode (rate=#{Float.round(current_rate, 1)}/sec)"
        )

        emit_mode_change(:buffering, current_rate)

        %{
          state
          | buffering: true,
            flush_timer: schedule_flush(state.config.flush_interval),
            stats: Map.update!(state.stats, :mode_switches, &(&1 + 1))
        }

      # Switch back to direct if rate drops below cooldown threshold
      state.buffering and current_rate < state.config.cooldown_threshold ->
        Logger.info(
          "[ExchangeBuffer] Switching to DIRECT mode (rate=#{Float.round(current_rate, 1)}/sec)"
        )

        emit_mode_change(:direct, current_rate)

        # Cancel flush timer
        if state.flush_timer, do: Process.cancel_timer(state.flush_timer)

        # Final flush before switching
        {_flushed, state} = do_flush(state)

        %{
          state
          | buffering: false,
            flush_timer: nil,
            stats: Map.update!(state.stats, :mode_switches, &(&1 + 1))
        }
        # If the final flush failed (transient DB error), the rows are still
        # in the table — keep the retry tick alive in direct mode.
        |> maybe_schedule_retry()

      true ->
        state
    end
  end

  defp buffer_record(db_record, exchange, opts) do
    id = db_record.id
    timestamp = System.monotonic_time(:millisecond)
    :ets.insert(@buffer_table, {id, {db_record, exchange, opts, timestamp}})

    # Emit buffer size telemetry periodically (every 100 inserts)
    buffer_size = :ets.info(@buffer_table, :size)

    if rem(buffer_size, 100) == 0 do
      emit_buffer_telemetry()
    end
  end

  defp do_single_insert(db_record, exchange, opts) do
    start_time = System.monotonic_time(:microsecond)

    case RecordingRetry.insert_classified("http_exchanges", [db_record]) do
      {:ok, _} ->
        duration = System.monotonic_time(:microsecond) - start_time
        emit_insert_telemetry(:direct, 1, duration)

        # Broadcast and handle post-insert tasks
        handle_post_insert(exchange, opts)
        :ok

      {:error, :retriable, e} ->
        # Transient failure — park the row in the buffer table so the retry
        # tick lands it later. Never dropped (docs/WS_RECORDER_DROP_RETHINK.md).
        Logger.warning(
          "[ExchangeBuffer] Single insert hit a transient error, buffering for retry: " <>
            Exception.message(e)
        )

        emit_error_telemetry(:insert_retrying)
        buffer_record(db_record, exchange, opts)
        :buffered_for_retry

      {:error, :poison, e} ->
        Logger.error(
          "[ExchangeBuffer] QUARANTINED poison exchange row — the database rejected it " <>
            "permanently and it will NOT be recorded: #{Exception.message(e)}"
        )

        emit_error_telemetry(:poison_row_quarantined)
        {:error, e}
    end
  end

  defp do_flush(state) do
    # Get all buffered records
    records = :ets.tab2list(@buffer_table)

    if Enum.empty?(records) do
      {0, state}
    else
      # Process in batches
      records
      |> Enum.chunk_every(state.config.flush_batch_size)
      |> Enum.reduce({0, state}, fn batch, {total_flushed, acc_state} ->
        {flushed, acc_state} = flush_batch(batch, acc_state)
        {total_flushed + flushed, acc_state}
      end)
    end
  end

  defp flush_batch(batch, state) do
    start_time = System.monotonic_time(:microsecond)
    batch_size = length(batch)

    # Extract db_records for bulk insert
    db_records = Enum.map(batch, fn {_id, {db_record, _exchange, _opts, _ts}} -> db_record end)

    # Calculate buffer latency (time records spent in buffer)
    buffer_latencies =
      Enum.map(batch, fn {_id, {_db_record, _exchange, _opts, ts}} ->
        System.monotonic_time(:millisecond) - ts
      end)

    avg_buffer_latency = Enum.sum(buffer_latencies) / max(batch_size, 1)
    max_buffer_latency = Enum.max(buffer_latencies, fn -> 0 end)

    # Bulk insert. Rows are only ever removed from the buffer table when they
    # are durable in the DB or individually quarantined as poison — never
    # deleted wholesale on failure (docs/WS_RECORDER_DROP_RETHINK.md).
    case RecordingRetry.insert_classified("http_exchanges", db_records) do
      {:ok, _inserted} ->
        duration = System.monotonic_time(:microsecond) - start_time

        # Remove from buffer and handle post-insert for each
        Enum.each(batch, fn {id, {_db_record, exchange, opts, _ts}} ->
          :ets.delete(@buffer_table, id)
          handle_post_insert(exchange, opts)
        end)

        emit_insert_telemetry(:bulk, batch_size, duration)
        emit_flush_telemetry(batch_size, avg_buffer_latency, max_buffer_latency)

        state = %{state | stats: Map.update!(state.stats, :flushes, &(&1 + 1))}
        {batch_size, state}

      {:error, :retriable, e} ->
        Logger.warning(
          "[ExchangeBuffer] Bulk insert of #{batch_size} records hit a transient error, " <>
            "keeping for retry: #{Exception.message(e)}"
        )

        emit_error_telemetry(:bulk_insert_retrying)
        {0, state}

      {:error, :poison, e} ->
        Logger.warning(
          "[ExchangeBuffer] Bulk insert of #{batch_size} records rejected " <>
            "(#{Exception.message(e)}) — salvaging row-by-row"
        )

        emit_error_telemetry(:bulk_insert_rejected)

        by_id = Map.new(batch)
        rows = Enum.map(batch, fn {id, {db_record, _exchange, _opts, _ts}} -> {id, db_record} end)

        %{durable: durable} =
          RecordingRetry.salvage_row_by_row("http_exchanges", rows, "[ExchangeBuffer]", %{
            durable: fn id ->
              {_db_record, exchange, opts, _ts} = Map.fetch!(by_id, id)
              :ets.delete(@buffer_table, id)
              handle_post_insert(exchange, opts)
            end,
            quarantine: fn id, _e ->
              :ets.delete(@buffer_table, id)
              emit_error_telemetry(:poison_row_quarantined)
            end
          })

        {durable, state}
    end
  end

  defp handle_post_insert(exchange, opts) do
    tenant_id = exchange.tenant_id

    # Broadcast completed exchange
    broadcast_complete_exchange(exchange, tenant_id)

    # Handle test execution if present
    maybe_create_test_execution(exchange, opts)

    # Save rule executions if present
    maybe_save_rule_executions(exchange, opts)
  end

  # Live-tail freshness gate — see StreamBuffer.fresh?/1: exchanges landing
  # long after they completed (backlog drain) are recorded but not broadcast
  # as news.
  defp broadcast_complete_exchange(exchange, tenant_id) do
    if StreamBuffer.fresh?(Map.get(exchange, :responded_at) || Map.get(exchange, :requested_at)) do
      do_broadcast_complete_exchange(exchange, tenant_id)
    else
      :ok
    end
  end

  defp do_broadcast_complete_exchange(exchange, tenant_id) do
    # Build broadcast data (drop full bodies, keep previews)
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
      # Protocol information (upstream)
      protocol_version: Map.get(exchange, :protocol_version),
      protocol_negotiated: Map.get(exchange, :protocol_negotiated, false),
      alpn_protocol: Map.get(exchange, :alpn_protocol),
      http2_stream_id: Map.get(exchange, :http2_stream_id),
      http2_multiplexed: Map.get(exchange, :http2_multiplexed, false),
      tenant_id: tenant_id,
      request_headers: exchange.request_headers,
      response_headers: exchange.response_headers,
      query_params: exchange.query_params,
      request_body_preview: Map.get(exchange, :request_body_preview),
      response_body_preview: Map.get(exchange, :response_body_preview),
      request_content_type: exchange.request_content_type,
      response_content_type: exchange.response_content_type,
      # Body size and storage info
      request_body_size: Map.get(exchange, :request_body_size, 0),
      response_body_size: Map.get(exchange, :response_body_size, 0),
      request_storage_type: Map.get(exchange, :request_storage_type),
      response_storage_type: Map.get(exchange, :response_storage_type),
      request_is_truncated: Map.get(exchange, :request_is_truncated, false),
      response_is_truncated: Map.get(exchange, :response_is_truncated, false),
      request_body_decompressed: Map.get(exchange, :request_body_decompressed, false),
      response_body_decompressed: Map.get(exchange, :response_body_decompressed, false),
      rules_applied: Map.get(exchange, :rules_applied, false),
      applied_rule_ids: Map.get(exchange, :applied_rule_ids, []),
      test_executed: Map.get(exchange, :test_executed, false),
      executed_test_id: Map.get(exchange, :executed_test_id),
      test_assertion_failed: Map.get(exchange, :test_assertion_failed, false)
    }

    tenant_id_str = ReactiveProxy.StreamTypes.normalize_tenant_id(tenant_id)
    stream_type = ReactiveProxy.StreamTypes.http_exchanges(tenant_id_str)

    StreamBuffer.add_message(
      stream_type,
      {:new_exchange, broadcast_exchange},
      %{tenant_id: tenant_id_str}
    )
  end

  defp maybe_create_test_execution(exchange, opts) do
    test_result = Keyword.get(opts, :test_result)

    if test_result && test_result.test_executed do
      # Add exchange_id and tenant_id for test execution creation
      test_result_with_ids =
        test_result
        |> Map.put(:exchange_id, exchange.id)
        |> Map.put(:tenant_id, exchange.tenant_id)

      # Delegate to HttpExchangeRecorder for test execution creation
      # This maintains the existing Ash-based test execution logic
      HttpExchangeRecorder.create_test_execution_from_result(test_result_with_ids)
    end
  end

  defp maybe_save_rule_executions(exchange, opts) do
    matching_rules = Keyword.get(opts, :matching_rules, [])
    tenant_id = exchange.tenant_id

    if matching_rules != [] do
      RoutingRuleEngine.save_rule_executions(matching_rules, exchange.id, tenant_id)
    end
  end

  defp schedule_flush(interval) do
    Process.send_after(self(), :flush_timer, interval)
  end

  defp schedule_rate_cleanup(interval) do
    Process.send_after(self(), :rate_cleanup, interval)
  end

  # Retry-tick management: while failed rows are parked in the buffer table
  # and buffering mode is off (no flush timer running), a retry timer keeps
  # draining them. In buffering mode the flush timer already retries.
  defp ensure_retry_scheduled(state, delay \\ @retry_interval_ms)

  defp ensure_retry_scheduled(%{retry_timer: nil} = state, delay) do
    %{state | retry_timer: Process.send_after(self(), :retry_timer, delay)}
  end

  defp ensure_retry_scheduled(state, _delay), do: state

  defp maybe_schedule_retry(state) do
    if not state.buffering and :ets.info(@buffer_table, :size) > 0 do
      ensure_retry_scheduled(state)
    else
      state
    end
  end

  defp update_stats(state, :buffered) do
    %{
      state
      | stats:
          state.stats
          |> Map.update!(:total_inserts, &(&1 + 1))
          |> Map.update!(:buffered_inserts, &(&1 + 1))
    }
  end

  defp update_stats(state, :direct) do
    %{
      state
      | stats:
          state.stats
          |> Map.update!(:total_inserts, &(&1 + 1))
          |> Map.update!(:direct_inserts, &(&1 + 1))
    }
  end

  defp emit_mode_change(mode, rate) do
    :telemetry.execute(
      [:reactive_proxy, :exchange_buffer, :mode_change],
      %{rate: rate},
      %{mode: mode}
    )
  end

  defp emit_insert_telemetry(mode, count, duration_us) do
    :telemetry.execute(
      [:reactive_proxy, :exchange_buffer, :insert],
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
      [:reactive_proxy, :exchange_buffer, :flush],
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
      [:reactive_proxy, :exchange_buffer, :error],
      %{count: 1},
      %{error_type: error_type}
    )
  end

  defp emit_buffer_telemetry do
    buffer_size = :ets.info(@buffer_table, :size)

    :telemetry.execute(
      [:reactive_proxy, :exchange_buffer, :buffer_size],
      %{size: buffer_size},
      %{}
    )
  end
end

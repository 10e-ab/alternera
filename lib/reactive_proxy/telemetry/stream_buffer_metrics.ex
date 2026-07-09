defmodule ReactiveProxy.Telemetry.StreamBufferMetrics do
  @moduledoc """
  Telemetry metrics handler for StreamBuffer performance monitoring.

  Tracks metrics for all stream types:
  - Buffer sizes and capacity
  - Message throughput (added, dropped, batched)
  - Subscriber counts (active, paused)
  - Batch processing performance
  """

  use GenServer
  require Logger

  # Metric storage
  @ets_table :stream_buffer_metrics

  @doc false
  # Consumed by RecordingBufferTables — the table must survive a crash of
  # this process: telemetry handlers run in the EMITTING process (StreamBuffer,
  # a hot path) and write to this table, so an owner-dies-table-dies lifecycle
  # means every event in a crash-restart window raises badarg in the emitter
  # and permanently detaches the handler. Created as a fallback in init/1 for
  # standalone starts (tests).
  def ets_table_specs do
    [{@ets_table, [:named_table, :public, :set]}]
  end

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  @impl true
  def init(_state) do
    # Table is owned by RecordingBufferTables in the proxy tree; create it
    # only when running standalone (tests).
    if :ets.whereis(@ets_table) == :undefined do
      :ets.new(@ets_table, [:named_table, :public, :set])
    end

    # Attach telemetry handlers
    attach_handlers()

    # Schedule periodic reporting (every 60 seconds)
    Process.send_after(self(), :report_metrics, 60_000)

    {:ok, %{}}
  end

  @impl true
  def handle_info(:report_metrics, state) do
    # Generate report
    report_current_metrics()

    # Schedule next report
    Process.send_after(self(), :report_metrics, 60_000)

    {:noreply, state}
  end

  # Public API

  @doc """
  Get current metrics snapshot for all streams or a specific stream.
  """
  def get_metrics(stream_type \\ :all) do
    if stream_type == :all do
      case :ets.lookup(@ets_table, :all_metrics) do
        [{:all_metrics, metrics}] -> metrics
        [] -> %{}
      end
    else
      case :ets.lookup(@ets_table, {:stream_metrics, stream_type}) do
        [{_key, metrics}] -> metrics
        [] -> %{}
      end
    end
  end

  @doc """
  Get historical metrics (last hour).
  """
  def get_historical_metrics(stream_type \\ :all) do
    case :ets.lookup(@ets_table, {:historical, stream_type}) do
      [{_key, metrics}] -> metrics
      [] -> []
    end
  end

  # Private functions

  defp attach_handlers do
    handlers = [
      # Message lifecycle events
      {
        [:reactive_proxy, :stream_buffer, :message_added],
        &__MODULE__.handle_message_added/4
      },
      {
        [:reactive_proxy, :stream_buffer, :message_dropped],
        &__MODULE__.handle_message_dropped/4
      },
      {
        [:reactive_proxy, :stream_buffer, :batch_sent],
        &__MODULE__.handle_batch_sent/4
      },
      # Subscriber lifecycle events
      {
        [:reactive_proxy, :stream_buffer, :subscriber_added],
        &__MODULE__.handle_subscriber_added/4
      },
      {
        [:reactive_proxy, :stream_buffer, :subscriber_removed],
        &__MODULE__.handle_subscriber_removed/4
      }
    ]

    Enum.each(handlers, fn {event_name, handler} ->
      handler_id = "stream-buffer-#{inspect(event_name)}"

      # Idempotent re-attach: on a restart of this process some handlers may
      # still be attached (attach would return {:error, :already_exists} and
      # a later handler failure would then detach them permanently).
      :telemetry.detach(handler_id)

      :telemetry.attach(handler_id, event_name, handler, nil)
    end)

    Logger.info("[StreamBufferMetrics] Telemetry handlers attached")
  end

  def handle_message_added(_event_name, measurements, metadata, _config) do
    stream_type = metadata.stream_type

    # Update counters
    update_counter({:messages_added, stream_type}, measurements.count)
    update_counter(:total_messages_added, measurements.count)

    # Update current buffer size estimate
    update_stream_metric(stream_type, :messages_added_count, measurements.count)
  end

  def handle_message_dropped(_event_name, measurements, metadata, _config) do
    stream_type = metadata.stream_type
    reason = metadata.reason

    # Update dropped counters by reason
    update_counter({:messages_dropped, stream_type}, measurements.count)
    update_counter({:messages_dropped, stream_type, reason}, measurements.count)
    update_counter(:total_messages_dropped, measurements.count)

    # Note: Logging is handled in StreamBuffer.maybe_log_buffer_full (every 100 drops)
    # to avoid spamming logs during high load
  end

  def handle_batch_sent(_event_name, measurements, metadata, _config) do
    stream_type = metadata.stream_type

    # Update batch counters
    update_counter({:batches_sent, stream_type}, 1)
    update_counter(:total_batches_sent, 1)

    # Update batch size stats
    update_stream_metric(stream_type, :last_batch_size, measurements.batch_size)
    update_stream_metric(stream_type, :subscriber_count, measurements.subscribers)

    # Store batch event for historical analysis
    batch_event = %{
      stream_type: stream_type,
      batch_size: measurements.batch_size,
      subscriber_count: measurements.subscribers,
      timestamp: System.system_time(:millisecond)
    }

    store_batch_event(stream_type, batch_event)

    # Log if batch is unusually large (potential backlog)
    if measurements.batch_size > 100 do
      Logger.warning(
        "[StreamBuffer] Large batch sent for #{stream_type}: #{measurements.batch_size} messages to #{measurements.subscribers} subscriber(s)"
      )
    end
  end

  def handle_subscriber_added(_event_name, measurements, metadata, _config) do
    stream_type = metadata.stream_type

    # Update subscriber counters
    update_counter({:subscriber_count, stream_type}, measurements.count)
    update_counter(:total_subscriber_additions, measurements.count)

    Logger.debug(
      "[StreamBuffer] Subscriber added for #{stream_type}: PID #{inspect(metadata.pid)}"
    )
  end

  def handle_subscriber_removed(_event_name, measurements, metadata, _config) do
    # Update global counter
    update_counter(:total_subscriber_removals, measurements.count)

    Logger.debug("[StreamBuffer] Subscriber removed: PID #{inspect(metadata.pid)}")
  end

  defp update_counter(key, increment) do
    :ets.update_counter(@ets_table, key, increment, {key, 0})
  end

  defp update_stream_metric(stream_type, metric_key, value) do
    # Get or initialize stream metrics
    key = {:stream_metrics, stream_type}

    metrics =
      case :ets.lookup(@ets_table, key) do
        [{^key, m}] -> m
        [] -> %{}
      end

    # Update metric
    updated = Map.put(metrics, metric_key, value)
    :ets.insert(@ets_table, {key, updated})
  end

  defp store_batch_event(stream_type, event) do
    # Keep last 100 batch events per stream
    key = {:batch_history, stream_type}

    history =
      case :ets.lookup(@ets_table, key) do
        [{^key, h}] -> h
        [] -> []
      end

    # Add new event and keep last 100
    updated = [event | Enum.take(history, 99)]
    :ets.insert(@ets_table, {key, updated})

    # Also store in all-streams historical data
    one_hour_ago = System.system_time(:millisecond) - 60 * 60 * 1000

    all_history =
      case :ets.lookup(@ets_table, {:historical, :all}) do
        [{_k, h}] -> h
        [] -> []
      end

    all_updated =
      [event | all_history]
      |> Enum.filter(fn e -> e.timestamp > one_hour_ago end)
      |> Enum.take(1000)

    :ets.insert(@ets_table, {{:historical, :all}, all_updated})
  end

  defp report_current_metrics do
    stream_types = [
      :http_exchanges,
      :websocket_messages,
      :certificate_errors,
      :rule_executions,
      :passthrough_stats
    ]

    # Collect metrics for all streams
    stream_metrics =
      Enum.map(stream_types, fn stream_type ->
        messages_added = get_counter({:messages_added, stream_type})
        messages_dropped = get_counter({:messages_dropped, stream_type})
        batches_sent = get_counter({:batches_sent, stream_type})
        subscriber_count = get_counter({:subscriber_count, stream_type})

        # Calculate drop rate
        total_messages = messages_added + messages_dropped
        drop_rate = if total_messages > 0, do: messages_dropped / total_messages * 100, else: 0.0

        {stream_type,
         %{
           messages_added: messages_added,
           messages_dropped: messages_dropped,
           batches_sent: batches_sent,
           subscriber_count: subscriber_count,
           drop_rate: Float.round(drop_rate, 2)
         }}
      end)
      |> Enum.into(%{})

    # Store aggregated metrics
    :ets.insert(@ets_table, {:all_metrics, stream_metrics})

    # Calculate totals
    total_added = get_counter(:total_messages_added)
    total_dropped = get_counter(:total_messages_dropped)
    total_batches = get_counter(:total_batches_sent)

    # Log summary if there's activity
    if total_added > 0 || total_dropped > 0 do
      Logger.info("""
      [StreamBuffer Metrics]
        Total Messages: Added=#{total_added}, Dropped=#{total_dropped}, Batches=#{total_batches}
        HTTP: #{inspect(stream_metrics[:http_exchanges])}
        WebSocket: #{inspect(stream_metrics[:websocket_messages])}
        SSL Errors: #{inspect(stream_metrics[:certificate_errors])}
        Rules: #{inspect(stream_metrics[:rule_executions])}
        Stats: #{inspect(stream_metrics[:passthrough_stats])}
      """)
    end
  end

  defp get_counter(key) do
    case :ets.lookup(@ets_table, key) do
      [{^key, value}] -> value
      [] -> 0
    end
  end
end

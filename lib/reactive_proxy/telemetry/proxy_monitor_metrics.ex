defmodule ReactiveProxy.Telemetry.ProxyMonitorMetrics do
  @moduledoc """
  Telemetry metrics and reporters for ProxyMonitor LiveView performance monitoring.
  """

  use GenServer
  require Logger

  # Metric storage
  @ets_table :proxy_monitor_metrics

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  @impl true
  def init(_state) do
    # Create ETS table for metrics storage
    :ets.new(@ets_table, [:named_table, :public, :set])

    # Attach telemetry handlers
    attach_handlers()

    # Schedule periodic reporting
    # Report every 30 seconds
    Process.send_after(self(), :report_metrics, 30_000)

    {:ok, %{}}
  end

  @impl true
  def handle_info(:report_metrics, state) do
    # Generate report
    report_current_metrics()

    # Schedule next report
    Process.send_after(self(), :report_metrics, 30_000)

    {:noreply, state}
  end

  # Public API

  @doc """
  Get current metrics snapshot
  """
  def get_metrics do
    case :ets.lookup(@ets_table, :current_metrics) do
      [{:current_metrics, metrics}] -> metrics
      [] -> %{}
    end
  end

  @doc """
  Get historical metrics (last hour)
  """
  def get_historical_metrics do
    case :ets.lookup(@ets_table, :historical_metrics) do
      [{:historical_metrics, metrics}] -> metrics
      [] -> []
    end
  end

  # Private functions

  defp attach_handlers do
    handlers = [
      # LiveView lifecycle events
      {
        [:reactive_proxy, :live_view, :proxy_monitor, :mount],
        &handle_mount/4
      },
      {
        [:reactive_proxy, :live_view, :proxy_monitor, :reconnect],
        &handle_reconnect/4
      },
      {
        [:reactive_proxy, :live_view, :proxy_monitor, :health],
        &handle_health/4
      },
      {
        [:reactive_proxy, :live_view, :proxy_monitor, :request_received],
        &handle_request_received/4
      },
      {
        [:reactive_proxy, :live_view, :proxy_monitor, :message_dropped],
        &handle_message_dropped/4
      },
      {
        [:reactive_proxy, :live_view, :proxy_monitor, :queue_overflow],
        &handle_queue_overflow/4
      }
    ]

    Enum.each(handlers, fn {event_name, handler} ->
      :telemetry.attach(
        "proxy-monitor-#{inspect(event_name)}",
        event_name,
        handler,
        nil
      )
    end)

    Logger.info("[ProxyMonitorMetrics] Telemetry handlers attached")
  end

  defp handle_mount(_event_name, _measurements, metadata, _config) do
    connection_type = if metadata.connected, do: :connected, else: :static

    # Update mount counter
    update_counter(:mount_count, 1)
    update_counter(:"mount_#{connection_type}_count", 1)

    Logger.info(
      "[ProxyMonitorMetrics] LiveView mounted - Type: #{connection_type}, PID: #{inspect(metadata.pid)}"
    )
  end

  defp handle_reconnect(_event_name, measurements, metadata, _config) do
    # Update reconnect counter
    update_counter(:reconnect_count, measurements.count)

    Logger.warning(
      "[ProxyMonitorMetrics] WebSocket reconnected - PID: #{inspect(metadata.pid)}, Mount count: #{metadata.mount_count}"
    )

    # Store reconnect event
    reconnect_event = %{
      pid: metadata.pid,
      mount_count: metadata.mount_count,
      timestamp: System.system_time(:millisecond)
    }

    case :ets.lookup(@ets_table, :reconnect_events) do
      [{:reconnect_events, events}] ->
        :ets.insert(@ets_table, {:reconnect_events, [reconnect_event | Enum.take(events, 99)]})

      [] ->
        :ets.insert(@ets_table, {:reconnect_events, [reconnect_event]})
    end
  end

  defp handle_health(_event_name, measurements, metadata, _config) do
    # Store current health metrics
    health_data = %{
      message_queue_len: measurements.message_queue_len,
      memory_bytes: measurements.memory_bytes,
      message_rate: measurements.message_rate,
      dropped_messages: measurements.dropped_messages,
      displayed_count: measurements.displayed_count,
      paused: metadata.paused,
      pid: metadata.pid,
      timestamp: System.system_time(:millisecond)
    }

    # Update current metrics
    update_current_metrics(health_data)

    # Store historical data (keep last hour)
    store_historical_metrics(health_data)

    # Log if rate is high
    if measurements.message_rate > 100 do
      Logger.warning(
        "[ProxyMonitorMetrics] High message rate detected: #{Float.round(measurements.message_rate, 2)}/s"
      )
    end
  end

  defp handle_request_received(_event_name, measurements, metadata, _config) do
    # Update request counters
    update_counter(:total_requests_received, measurements.count)

    if metadata.paused do
      update_counter(:requests_received_while_paused, measurements.count)
    else
      update_counter(:requests_received_while_active, measurements.count)
    end
  end

  defp handle_message_dropped(_event_name, measurements, metadata, _config) do
    # Update dropped message counters
    update_counter(:total_messages_dropped, measurements.count)
    update_counter(:"messages_dropped_#{metadata.reason}", measurements.count)
  end

  defp handle_queue_overflow(_event_name, measurements, _metadata, _config) do
    # Log and track overflow events
    update_counter(:queue_overflow_events, 1)

    Logger.error(
      "[ProxyMonitorMetrics] Queue overflow detected: #{measurements.queue_length} messages"
    )

    # Store overflow event
    overflow_event = %{
      queue_length: measurements.queue_length,
      timestamp: System.system_time(:millisecond)
    }

    case :ets.lookup(@ets_table, :overflow_events) do
      [{:overflow_events, events}] ->
        :ets.insert(@ets_table, {:overflow_events, [overflow_event | Enum.take(events, 99)]})

      [] ->
        :ets.insert(@ets_table, {:overflow_events, [overflow_event]})
    end
  end

  defp update_counter(key, increment) do
    :ets.update_counter(@ets_table, key, increment, {key, 0})
  end

  defp update_current_metrics(health_data) do
    # Get existing metrics or initialize
    current =
      case :ets.lookup(@ets_table, :current_metrics) do
        [{:current_metrics, metrics}] -> metrics
        [] -> %{}
      end

    # Update with new health data
    updated =
      Map.merge(current, %{
        last_health_check: health_data,
        last_update: System.system_time(:millisecond)
      })

    :ets.insert(@ets_table, {:current_metrics, updated})
  end

  defp store_historical_metrics(health_data) do
    # Keep last hour of metrics (1 entry per health check, ~720 entries)
    one_hour_ago = System.system_time(:millisecond) - 60 * 60 * 1000

    historical =
      case :ets.lookup(@ets_table, :historical_metrics) do
        [{:historical_metrics, metrics}] -> metrics
        [] -> []
      end

    # Add new data and filter old
    updated =
      [health_data | historical]
      |> Enum.filter(fn m -> m.timestamp > one_hour_ago end)
      # Max entries for 1 hour at 5-second intervals
      |> Enum.take(720)

    :ets.insert(@ets_table, {:historical_metrics, updated})
  end

  defp report_current_metrics do
    # Get all counters
    counters = [
      :mount_count,
      :mount_connected_count,
      :mount_static_count,
      :reconnect_count,
      :total_requests_received,
      :requests_received_while_paused,
      :requests_received_while_active,
      :total_messages_dropped,
      :messages_dropped_capacity_limit,
      :messages_dropped_paused,
      :queue_overflow_events
    ]

    _metrics =
      Enum.reduce(counters, %{}, fn key, acc ->
        value =
          case :ets.lookup(@ets_table, key) do
            [{^key, val}] -> val
            [] -> 0
          end

        Map.put(acc, key, value)
      end)

    # Get current health
    current = get_metrics()
    _health = Map.get(current, :last_health_check, %{})

    # Calculate averages from historical data
    historical = get_historical_metrics()

    _avg_rate =
      if length(historical) > 0 do
        total = Enum.reduce(historical, 0, fn m, acc -> acc + Map.get(m, :message_rate, 0) end)
        Float.round(total / length(historical), 2)
      else
        0.0
      end

    _avg_memory =
      if length(historical) > 0 do
        total = Enum.reduce(historical, 0, fn m, acc -> acc + Map.get(m, :memory_bytes, 0) end)
        div(total, length(historical))
      else
        0
      end

    # Log comprehensive report (disabled)
    # Logger.info("""

    # ========== ProxyMonitor Metrics Report ==========
    # Note: "Received" counts messages that arrived at the LiveView.
    #       Messages can be received AND dropped if capacity limits are hit.
    # Lifecycle:
    #   Total Mounts: #{metrics.mount_count} (Connected: #{metrics.mount_connected_count}, Static: #{metrics.mount_static_count})
    #   Reconnects: #{metrics.reconnect_count}

    # Request Processing:
    #   Total Received: #{metrics.total_requests_received}
    #   Received While Active: #{metrics.requests_received_while_active}
    #   Received While Paused: #{metrics.requests_received_while_paused}
    #   
    # Dropped Messages:
    #   Dropped (Paused): #{metrics.messages_dropped_paused}
    #   Dropped (Capacity Limit): #{metrics.messages_dropped_capacity_limit}
    #   Total Dropped: #{metrics.total_messages_dropped}

    # Current Health:
    #   Message Rate: #{Float.round(Map.get(health, :message_rate, 0.0), 2)}/s (Avg: #{avg_rate}/s)
    #   Queue Length: #{Map.get(health, :message_queue_len, 0)}
    #   Memory: #{format_bytes(Map.get(health, :memory_bytes, 0))} (Avg: #{format_bytes(avg_memory)})
    #   Displayed Items: #{Map.get(health, :displayed_count, 0)}
    #   Paused: #{Map.get(health, :paused, false)}

    # Warnings:
    #   Queue Overflows: #{metrics.queue_overflow_events}
    # =================================================
    # """)
  end

  defp format_bytes(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_bytes(bytes) when bytes < 1024 * 1024, do: "#{Float.round(bytes / 1024, 2)} KB"
  defp format_bytes(bytes), do: "#{Float.round(bytes / (1024 * 1024), 2)} MB"
end

defmodule ReactiveProxy.Telemetry.PassthroughMetrics do
  @moduledoc """
  Telemetry handler for passthrough traffic metrics.

  Attaches to telemetry events emitted by the proxy server and forwards
  them to the PassthroughStatsCollector for aggregation and persistence.
  """

  require Logger
  alias ReactiveProxy.Proxy.PassthroughStatsCollector

  @events [
    [:reactive_proxy, :passthrough, :connection],
    [:reactive_proxy, :passthrough, :http],
    [:reactive_proxy, :passthrough, :fallback]
  ]

  @doc """
  Attaches telemetry handlers for all passthrough events.
  """
  def attach_handlers do
    Enum.each(@events, fn event ->
      handler_id = handler_id(event)

      :telemetry.attach(
        handler_id,
        event,
        &__MODULE__.handle_event/4,
        nil
      )

      Logger.info("Attached telemetry handler: #{handler_id}")
    end)
  end

  @doc """
  Detaches all telemetry handlers.
  """
  def detach_handlers do
    Enum.each(@events, fn event ->
      handler_id = handler_id(event)
      :telemetry.detach(handler_id)
      Logger.info("Detached telemetry handler: #{handler_id}")
    end)
  end

  @doc """
  Handles telemetry events and forwards them to the stats collector.
  """
  def handle_event(event_name, measurements, metadata, _config) do
    # Validate tenant_id is present
    if is_nil(metadata[:tenant_id]) do
      Logger.error("Received telemetry event without tenant_id: #{inspect(event_name)}")
      # Don't process events without tenant_id, but don't crash either
      # The proxy code should check tenant_id before emitting events
      :ok
    else
      case event_name do
        [:reactive_proxy, :passthrough, :connection] ->
          handle_connection_event(measurements, metadata)

        [:reactive_proxy, :passthrough, :http] ->
          handle_http_event(measurements, metadata)

        [:reactive_proxy, :passthrough, :fallback] ->
          handle_fallback_event(measurements, metadata)

        _ ->
          Logger.warning("Unhandled telemetry event: #{inspect(event_name)}")
      end
    end
  rescue
    error ->
      Logger.error("Error handling telemetry event #{inspect(event_name)}: #{inspect(error)}")
  end

  defp handle_connection_event(measurements, metadata) do
    metrics = %{
      host: metadata[:host],
      port: metadata[:port],
      client_ip: metadata[:client_ip],
      timestamp: metadata[:timestamp] || System.system_time(:millisecond),
      # Must use :type field to match update_stats pattern in PassthroughStatsCollector
      type: :https_passthrough,
      stats_type: :connection,
      connection_count: measurements[:count] || 1,
      request_count: 0,
      bytes_sent: measurements[:bytes_sent] || 0,
      bytes_received: measurements[:bytes_received] || 0,
      response_time_us: measurements[:response_time_us] || 0
    }

    PassthroughStatsCollector.record_passthrough_request(metadata[:tenant_id], metrics)
  end

  defp handle_http_event(measurements, metadata) do
    metrics = %{
      host: metadata[:host],
      port: metadata[:port] || 80,
      client_ip: metadata[:client_ip],
      timestamp: metadata[:timestamp] || System.system_time(:millisecond),
      # Must use :type field to match update_stats pattern in PassthroughStatsCollector
      type: :http_passthrough,
      stats_type: :http,
      connection_count: 0,
      request_count: measurements[:count] || 1,
      bytes_sent: measurements[:bytes_sent] || 0,
      bytes_received: measurements[:bytes_received] || 0,
      response_time_us: measurements[:response_time_us] || 0,
      status_code: metadata[:status_code]
    }

    PassthroughStatsCollector.record_passthrough_request(metadata[:tenant_id], metrics)
  end

  defp handle_fallback_event(measurements, metadata) do
    metrics = %{
      host: metadata[:host],
      port: metadata[:port],
      client_ip: metadata[:client_ip],
      timestamp: metadata[:timestamp] || System.system_time(:millisecond),
      # Must use :type field to match update_stats pattern in PassthroughStatsCollector
      type: :https_fallback,
      stats_type: :fallback,
      connection_count: measurements[:count] || 1,
      request_count: 0,
      bytes_sent: measurements[:bytes_sent] || 0,
      bytes_received: measurements[:bytes_received] || 0,
      response_time_us: measurements[:response_time_us] || 0,
      reason: metadata[:reason]
    }

    PassthroughStatsCollector.record_passthrough_request(metadata[:tenant_id], metrics)
  end

  defp handler_id(event) do
    event
    |> Enum.join("-")
    |> String.replace("_", "-")
  end
end

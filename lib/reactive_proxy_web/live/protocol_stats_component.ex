defmodule ReactiveProxyWeb.Live.ProtocolStatsComponent do
  @moduledoc """
  LiveView component for displaying HTTP protocol version statistics.
  Shows HTTP/1.1 vs HTTP/2 usage, success rates, and performance metrics.
  """

  use ReactiveProxyWeb, :live_component
  alias ReactiveProxy.Proxy.ProtocolTrackingEnhancement

  def update(_assigns, socket) do
    socket = assign_protocol_stats(socket)
    schedule_refresh()
    {:ok, socket}
  end

  def render(assigns) do
    ~H"""
    <div class="protocol-stats-container">
      <div class="bg-white dark:bg-gray-800 shadow rounded-lg p-6">
        <h3 class="text-lg font-medium text-gray-900 dark:text-white mb-4">
          Protocol Version Statistics
        </h3>

        <div class="grid grid-cols-1 md:grid-cols-2 gap-4 mb-6">
          <%= for {protocol, stats} <- @protocol_stats do %>
            <div class="bg-gray-50 dark:bg-gray-700 rounded-lg p-4">
              <div class="flex justify-between items-start mb-2">
                <h4 class="text-md font-medium text-gray-700 dark:text-gray-200">
                  {protocol}
                </h4>
                <span class="text-2xl font-bold text-blue-600 dark:text-blue-400">
                  {stats.percentage}%
                </span>
              </div>

              <div class="space-y-2">
                <div class="flex justify-between text-sm">
                  <span class="text-gray-600 dark:text-gray-400">Total Requests:</span>
                  <span class="font-medium text-gray-900 dark:text-white">
                    {format_number(stats.total_requests)}
                  </span>
                </div>

                <div class="flex justify-between text-sm">
                  <span class="text-gray-600 dark:text-gray-400">Success Rate:</span>
                  <span class={[
                    "font-medium",
                    success_rate_color(stats.success_rate)
                  ]}>
                    {stats.success_rate}%
                  </span>
                </div>

                <div class="flex justify-between text-sm">
                  <span class="text-gray-600 dark:text-gray-400">Unique Hosts:</span>
                  <span class="font-medium text-gray-900 dark:text-white">
                    {stats.unique_hosts}
                  </span>
                </div>
              </div>
              
    <!-- Progress bar showing usage -->
              <div class="mt-3">
                <div class="w-full bg-gray-200 dark:bg-gray-600 rounded-full h-2">
                  <div
                    class={protocol_bar_color(protocol)}
                    style={"width: #{stats.percentage}%"}
                  >
                  </div>
                </div>
              </div>
            </div>
          <% end %>
        </div>
        
    <!-- HTTP/2 specific features if available -->
        <%= if @http2_features do %>
          <div class="border-t dark:border-gray-600 pt-4">
            <h4 class="text-md font-medium text-gray-700 dark:text-gray-200 mb-3">
              HTTP/2 Features
            </h4>

            <div class="grid grid-cols-2 md:grid-cols-4 gap-3">
              <div class="text-center">
                <div class="text-2xl font-bold text-green-600 dark:text-green-400">
                  {@http2_features.multiplexed_connections}
                </div>
                <div class="text-xs text-gray-600 dark:text-gray-400">
                  Multiplexed
                </div>
              </div>

              <div class="text-center">
                <div class="text-2xl font-bold text-blue-600 dark:text-blue-400">
                  {@http2_features.avg_streams_per_connection}
                </div>
                <div class="text-xs text-gray-600 dark:text-gray-400">
                  Avg Streams/Conn
                </div>
              </div>

              <div class="text-center">
                <div class="text-2xl font-bold text-purple-600 dark:text-purple-400">
                  {@http2_features.server_push_count}
                </div>
                <div class="text-xs text-gray-600 dark:text-gray-400">
                  Server Pushes
                </div>
              </div>

              <div class="text-center">
                <div class="text-2xl font-bold text-orange-600 dark:text-orange-400">
                  {@http2_features.alpn_negotiations}
                </div>
                <div class="text-xs text-gray-600 dark:text-gray-400">
                  ALPN Negotiations
                </div>
              </div>
            </div>
          </div>
        <% end %>
        
    <!-- Protocol fallback statistics -->
        <%= if @fallback_stats do %>
          <div class="border-t dark:border-gray-600 pt-4 mt-4">
            <h4 class="text-md font-medium text-gray-700 dark:text-gray-200 mb-3">
              Protocol Fallbacks
            </h4>

            <div class="space-y-2">
              <div class="flex justify-between text-sm">
                <span class="text-gray-600 dark:text-gray-400">
                  HTTP/2 → HTTP/1.1 Fallbacks:
                </span>
                <span class="font-medium text-yellow-600 dark:text-yellow-400">
                  {@fallback_stats.http2_to_http1}
                </span>
              </div>

              <div class="flex justify-between text-sm">
                <span class="text-gray-600 dark:text-gray-400">
                  Failed Upgrades:
                </span>
                <span class="font-medium text-red-600 dark:text-red-400">
                  {@fallback_stats.failed_upgrades}
                </span>
              </div>

              <div class="flex justify-between text-sm">
                <span class="text-gray-600 dark:text-gray-400">
                  h2c Attempts:
                </span>
                <span class="font-medium text-gray-900 dark:text-white">
                  {@fallback_stats.h2c_attempts}
                </span>
              </div>
            </div>
          </div>
        <% end %>

        <div class="text-xs text-gray-500 dark:text-gray-400 mt-4 text-right">
          Last updated: {format_timestamp(@last_updated)}
        </div>
      </div>
    </div>
    """
  end

  def handle_info(:refresh_stats, socket) do
    socket = assign_protocol_stats(socket)
    schedule_refresh()
    {:noreply, socket}
  end

  # Private functions

  defp assign_protocol_stats(socket) do
    protocol_stats = ProtocolTrackingEnhancement.get_protocol_statistics()

    http2_features = calculate_http2_features()
    fallback_stats = calculate_fallback_stats()

    socket
    |> assign(:protocol_stats, protocol_stats)
    |> assign(:http2_features, http2_features)
    |> assign(:fallback_stats, fallback_stats)
    |> assign(:last_updated, DateTime.utc_now())
  end

  defp calculate_http2_features do
    # This would query the database for HTTP/2 specific metrics
    # Placeholder implementation
    %{
      multiplexed_connections: 0,
      avg_streams_per_connection: 0,
      server_push_count: 0,
      alpn_negotiations: 0
    }
  end

  defp calculate_fallback_stats do
    # This would query the database for fallback statistics
    # Placeholder implementation
    %{
      http2_to_http1: 0,
      failed_upgrades: 0,
      h2c_attempts: 0
    }
  end

  defp schedule_refresh do
    # Refresh every 5 seconds
    Process.send_after(self(), :refresh_stats, 5_000)
  end

  defp format_number(num) when num >= 1_000_000 do
    "#{Float.round(num / 1_000_000, 1)}M"
  end

  defp format_number(num) when num >= 1_000 do
    "#{Float.round(num / 1_000, 1)}K"
  end

  defp format_number(num), do: to_string(num)

  defp format_timestamp(datetime) do
    Calendar.strftime(datetime, "%H:%M:%S")
  end

  defp success_rate_color(rate) when rate >= 95, do: "text-green-600 dark:text-green-400"
  defp success_rate_color(rate) when rate >= 80, do: "text-yellow-600 dark:text-yellow-400"
  defp success_rate_color(_rate), do: "text-red-600 dark:text-red-400"

  defp protocol_bar_color("HTTP/2"), do: "bg-blue-600 dark:bg-blue-400 h-2 rounded-full"
  defp protocol_bar_color("HTTP/1.1"), do: "bg-green-600 dark:bg-green-400 h-2 rounded-full"
  defp protocol_bar_color(_), do: "bg-gray-600 dark:bg-gray-400 h-2 rounded-full"
end

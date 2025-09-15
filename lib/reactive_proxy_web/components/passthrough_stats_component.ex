defmodule ReactiveProxyWeb.Components.PassthroughStatsComponent do
  @moduledoc """
  Component for displaying passthrough traffic statistics with tenant isolation.
  Shows intentional passthrough, fallback passthrough, and HTTP passthrough metrics.
  """

  use ReactiveProxyWeb, :html
  import ReactiveProxyWeb.Components.PassthroughHostsTable

  attr :stats, :map, required: true
  attr :tenant_id, :string, required: true
  attr :hosts_data, :map, default: nil
  attr :hosts_loading, :boolean, default: false
  attr :time_range, :integer, default: 5
  attr :streams, :map, required: true
  attr :passthrough_hosts_stream, :any, default: nil

  def passthrough_stats_component(assigns) do
    ~H"""
    <div class="space-y-6">
      <%!-- Time Range Controls --%>
      <div class="bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded-lg p-4">
        <div class="flex items-center justify-between">
          <div class="flex items-center">
            <svg
              class="w-5 h-5 text-blue-600 dark:text-blue-400 mr-2"
              fill="none"
              stroke="currentColor"
              viewBox="0 0 24 24"
            >
              <path
                stroke-linecap="round"
                stroke-linejoin="round"
                stroke-width="2"
                d="M12 8v4l3 3m6-3a9 9 0 11-18 0 9 9 0 0118 0z"
              />
            </svg>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
              Showing statistics for the last {format_time_range(@time_range)}
            </span>
          </div>

          <form phx-change="change_time_range" class="flex items-center gap-2">
            <label for="time-range" class="text-sm text-gray-600 dark:text-gray-400">
              Time range:
            </label>
            <select
              id="time-range"
              name="time_range"
              class="text-sm border border-gray-300 dark:border-gray-600 rounded-md px-3 py-1 bg-white dark:bg-gray-700 text-gray-900 dark:text-white focus:ring-blue-500 focus:border-blue-500"
            >
              <option value="5" selected={@time_range == 5}>Last 5 minutes</option>
              <option value="15" selected={@time_range == 15}>Last 15 minutes</option>
              <option value="30" selected={@time_range == 30}>Last 30 minutes</option>
              <option value="60" selected={@time_range == 60}>Last hour</option>
              <option value="360" selected={@time_range == 360}>Last 6 hours</option>
              <option value="1440" selected={@time_range == 1440}>Last 24 hours</option>
              <option value="10080" selected={@time_range == 10080}>Last 7 days</option>
              <option value="20160" selected={@time_range == 20160}>Last 14 days</option>
              <option value="43200" selected={@time_range == 43200}>Last 30 days</option>
            </select>
          </form>
        </div>
      </div>

      <%!-- Statistics Cards --%>
      <div class="grid grid-cols-1 lg:grid-cols-3 gap-6">
        <%!-- HTTPS Passthrough (Ignored Hosts) --%>
        <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg p-6">
          <div class="flex items-center justify-between mb-4">
            <h3 class="text-lg font-semibold text-gray-900 dark:text-white">
              HTTPS Passthrough
            </h3>
            <span class="inline-flex items-center px-2 py-1 rounded-full text-xs font-medium bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-100">
              Ignored Hosts
            </span>
          </div>

          <div class="space-y-3">
            <div class="flex justify-between items-center">
              <span class="text-sm text-gray-600 dark:text-gray-400">Connections</span>
              <span class="text-lg font-medium text-gray-900 dark:text-white">
                {format_number(@stats.intentional.connections)}
              </span>
            </div>
            <div class="flex justify-between items-center">
              <span class="text-sm text-gray-600 dark:text-gray-400">Bytes Sent</span>
              <span class="text-lg font-medium text-gray-900 dark:text-white">
                {format_bytes(@stats.intentional.bytes_sent)}
              </span>
            </div>
            <div class="flex justify-between items-center">
              <span class="text-sm text-gray-600 dark:text-gray-400">Bytes Received</span>
              <span class="text-lg font-medium text-gray-900 dark:text-white">
                {format_bytes(@stats.intentional.bytes_received)}
              </span>
            </div>

            <div :if={@stats.intentional.connections == 0} class="text-center py-4">
              <p class="text-gray-500 dark:text-gray-400 text-sm">
                No HTTPS passthrough traffic
              </p>
            </div>
          </div>
        </div>

        <%!-- HTTP Passthrough --%>
        <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg p-6">
          <div class="flex items-center justify-between mb-4">
            <h3 class="text-lg font-semibold text-gray-900 dark:text-white">
              HTTP Passthrough
            </h3>
            <span class="inline-flex items-center px-2 py-1 rounded-full text-xs font-medium bg-blue-100 text-blue-800 dark:bg-blue-800 dark:text-blue-100">
              Ignored Hosts
            </span>
          </div>

          <div class="space-y-3">
            <div class="flex justify-between items-center">
              <span class="text-sm text-gray-600 dark:text-gray-400">Total Requests</span>
              <span class="text-lg font-medium text-gray-900 dark:text-white">
                {format_number(@stats.http.requests)}
              </span>
            </div>
            <div class="flex justify-between items-center">
              <span class="text-sm text-gray-600 dark:text-gray-400">Avg Response Time</span>
              <span class="text-lg font-medium text-gray-900 dark:text-white">
                {format_duration(@stats.http.avg_response_time_ms)}
              </span>
            </div>
            <div class="flex justify-between items-center">
              <span class="text-sm text-gray-600 dark:text-gray-400">Requests/sec</span>
              <span class="text-lg font-medium text-gray-900 dark:text-white">
                {format_rate(@stats.http.requests_per_second)}
              </span>
            </div>

            <div
              :if={map_size(@stats.http.status_codes) > 0}
              class="mt-4 pt-4 border-t border-gray-200 dark:border-gray-700"
            >
              <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">Status Codes</h4>
              <div class="space-y-1">
                <div
                  :for={{code, count} <- @stats.http.status_codes}
                  class="flex justify-between text-sm"
                >
                  <span class={status_code_color(code)}>{code}</span>
                  <span class="text-gray-900 dark:text-white font-medium">
                    {format_number(count)}
                  </span>
                </div>
              </div>
            </div>

            <div :if={@stats.http.requests == 0} class="text-center py-4">
              <p class="text-gray-500 dark:text-gray-400 text-sm">No HTTP passthrough traffic</p>
            </div>
          </div>
        </div>

        <%!-- HTTPS Fallback (MITM Failed) --%>
        <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg p-6">
          <div class="flex items-center justify-between mb-4">
            <h3 class="text-lg font-semibold text-gray-900 dark:text-white">
              HTTPS Fallback
            </h3>
            <span class={[
              "inline-flex items-center px-2 py-1 rounded-full text-xs font-medium",
              fallback_severity_class(@stats.fallback.fallback_rate)
            ]}>
              MITM Failed
            </span>
          </div>

          <div class="space-y-3">
            <div class="flex justify-between items-center">
              <span class="text-sm text-gray-600 dark:text-gray-400">Fallback Count</span>
              <span class="text-lg font-medium text-gray-900 dark:text-white">
                {format_number(@stats.fallback.count)}
              </span>
            </div>
            <div class="flex justify-between items-center">
              <span class="text-sm text-gray-600 dark:text-gray-400">Fallback Rate</span>
              <span class={[
                "text-lg font-medium",
                fallback_rate_color(@stats.fallback.fallback_rate)
              ]}>
                {format_percentage(@stats.fallback.fallback_rate)}
              </span>
            </div>

            <div
              :if={map_size(@stats.fallback.reasons) > 0}
              class="mt-4 pt-4 border-t border-gray-200 dark:border-gray-700"
            >
              <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                Failure Reasons
              </h4>
              <div class="space-y-1">
                <div
                  :for={{reason, count} <- @stats.fallback.reasons}
                  class="flex justify-between text-sm"
                >
                  <span class="text-gray-600 dark:text-gray-400">{format_reason(reason)}</span>
                  <span class="text-gray-900 dark:text-white font-medium">
                    {format_number(count)}
                  </span>
                </div>
              </div>
            </div>

            <div :if={@stats.fallback.count == 0} class="text-center py-4">
              <p class="text-gray-500 dark:text-gray-400 text-sm">No fallback events</p>
            </div>
          </div>
        </div>
      </div>

      <%!-- Hosts Table --%>
      <.passthrough_hosts_table
        hosts_data={@hosts_data}
        loading={@hosts_loading}
        streams={@streams}
        passthrough_hosts_stream={@passthrough_hosts_stream}
      />
    </div>
    """
  end

  # Helper functions

  defp format_number(num) when is_integer(num) and num >= 1_000_000 do
    "#{Float.round(num / 1_000_000, 1)}M"
  end

  defp format_number(num) when is_integer(num) and num >= 1_000 do
    "#{Float.round(num / 1_000, 1)}K"
  end

  defp format_number(num) when is_integer(num), do: Integer.to_string(num)
  defp format_number(_num), do: "0"

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1_073_741_824 do
    "#{Float.round(bytes / 1_073_741_824, 2)} GB"
  end

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1_048_576 do
    "#{Float.round(bytes / 1_048_576, 2)} MB"
  end

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1024 do
    "#{Float.round(bytes / 1024, 2)} KB"
  end

  defp format_bytes(bytes) when is_integer(bytes), do: "#{bytes} B"
  defp format_bytes(_), do: "0 B"

  defp format_percentage(rate) when is_number(rate) do
    "#{Float.round(rate, 1)}%"
  end

  defp format_percentage(_), do: "0.0%"

  defp format_duration(ms) when is_number(ms) and ms >= 1000 do
    "#{Float.round(ms / 1000, 2)}s"
  end

  defp format_duration(ms) when is_number(ms) do
    "#{round(ms)}ms"
  end

  defp format_duration(_), do: "0ms"

  defp format_rate(rate) when is_number(rate) do
    "#{Float.round(rate, 2)} req/s"
  end

  defp format_rate(_), do: "0.00 req/s"

  defp format_reason(:certificate_generation_failed), do: "Certificate generation failed"
  defp format_reason(:ssl_handshake_failed), do: "SSL handshake failed"
  defp format_reason(:unknown), do: "Unknown"

  defp format_reason(reason) when is_atom(reason),
    do: reason |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()

  defp format_reason(reason), do: to_string(reason)

  defp format_time_range(5), do: "5 minutes"
  defp format_time_range(15), do: "15 minutes"
  defp format_time_range(30), do: "30 minutes"
  defp format_time_range(60), do: "hour"
  defp format_time_range(360), do: "6 hours"
  defp format_time_range(1440), do: "24 hours"
  defp format_time_range(10080), do: "7 days"
  defp format_time_range(20160), do: "14 days"
  defp format_time_range(43200), do: "30 days"
  defp format_time_range(minutes) when minutes < 60, do: "#{minutes} minutes"
  defp format_time_range(minutes) when minutes < 1440, do: "#{div(minutes, 60)} hours"
  defp format_time_range(minutes), do: "#{div(minutes, 1440)} days"

  defp fallback_severity_class(rate) when is_number(rate) and rate >= 10.0 do
    "bg-red-100 text-red-800 dark:bg-red-800 dark:text-red-100"
  end

  defp fallback_severity_class(rate) when is_number(rate) and rate >= 5.0 do
    "bg-amber-100 text-amber-800 dark:bg-amber-800 dark:text-amber-100"
  end

  defp fallback_severity_class(_) do
    "bg-yellow-100 text-yellow-800 dark:bg-yellow-800 dark:text-yellow-100"
  end

  defp fallback_rate_color(rate) when is_number(rate) and rate >= 10.0 do
    "text-red-600 dark:text-red-400"
  end

  defp fallback_rate_color(rate) when is_number(rate) and rate >= 5.0 do
    "text-amber-600 dark:text-amber-400"
  end

  defp fallback_rate_color(_) do
    "text-gray-900 dark:text-white"
  end

  defp status_code_color(code) when code >= 200 and code < 300 do
    "text-green-600 dark:text-green-400"
  end

  defp status_code_color(code) when code >= 400 and code < 500 do
    "text-amber-600 dark:text-amber-400"
  end

  defp status_code_color(code) when code >= 500 do
    "text-red-600 dark:text-red-400"
  end

  defp status_code_color(_) do
    "text-gray-600 dark:text-gray-400"
  end
end

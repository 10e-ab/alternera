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
  attr :paused, :boolean, default: false
  attr :pending_updates, :integer, default: 0
  attr :recording_mode, :atom, default: :record_all
  attr :timezone, :string, default: "UTC"

  def passthrough_stats_component(assigns) do
    ~H"""
    <div class="space-y-6">
      <%!-- Statistics Cards --%>
      <div class="grid grid-cols-1 lg:grid-cols-2 xl:grid-cols-4 gap-6">
        <%!-- HTTPS Passthrough (Ignored Hosts) --%>
        <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg p-6">
          <div class="flex items-center justify-between mb-4">
            <h3 class="text-lg font-semibold text-gray-900 dark:text-white">
              HTTPS Passthrough
            </h3>
            <span class="inline-flex items-center px-2 py-1 rounded-full text-xs font-medium bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-100">
              Ignored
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
              Ignored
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

        <%!-- Rate Limited Traffic --%>
        <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg p-6">
          <div class="flex items-center justify-between mb-4">
            <h3 class="text-lg font-semibold text-gray-900 dark:text-white">
              Rate Limited
            </h3>
            <span class={[
              "inline-flex items-center px-2 py-1 rounded-full text-xs font-medium",
              rate_limit_severity_class(get_rate_limited_count(@stats))
            ]}>
              Not Recorded
            </span>
          </div>

          <div class="space-y-3">
            <div class="flex justify-between items-center">
              <span class="text-sm text-gray-600 dark:text-gray-400">HTTP Requests</span>
              <span class="text-lg font-medium text-gray-900 dark:text-white">
                {format_number(get_rate_limited_count(@stats))}
              </span>
            </div>
            <div class="flex justify-between items-center">
              <span class="text-sm text-gray-600 dark:text-gray-400">% of Total</span>
              <span class={[
                "text-lg font-medium",
                rate_limit_percentage_color(get_rate_limited_percentage(@stats))
              ]}>
                {format_percentage(get_rate_limited_percentage(@stats))}
              </span>
            </div>

            <div
              :if={get_rate_limited_count(@stats) > 0}
              class="mt-4 pt-4 border-t border-gray-200 dark:border-gray-700"
            >
              <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                Rate Limit Reasons
              </h4>
              <div class="space-y-1">
                <div
                  :for={{reason, count} <- get_rate_limited_reasons(@stats)}
                  class="flex justify-between text-sm"
                >
                  <span class="text-gray-600 dark:text-gray-400">
                    {format_rate_limit_reason(reason)}
                  </span>
                  <span class="text-gray-900 dark:text-white font-medium">
                    {format_number(count)}
                  </span>
                </div>
              </div>
            </div>

            <div :if={get_rate_limited_count(@stats) == 0} class="text-center py-4">
              <p class="text-gray-500 dark:text-gray-400 text-sm">No rate-limited traffic</p>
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
        time_range={@time_range}
        paused={@paused}
        pending_updates={@pending_updates}
        recording_mode={@recording_mode}
        timezone={@timezone}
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

  # Rate Limiting Helper Functions

  defp get_rate_limited_count(stats) do
    # Get count of rate_limited_http from HTTP reasons
    reasons = get_in(stats, [:http, :reasons]) || %{}
    Map.get(reasons, "rate_limited_http", 0)
  end

  defp get_rate_limited_reasons(stats) do
    # Get all rate limiting related reasons from HTTP passthrough
    reasons = get_in(stats, [:http, :reasons]) || %{}

    reasons
    |> Enum.filter(fn {reason, _count} ->
      String.contains?(to_string(reason), "rate_limit")
    end)
    |> Enum.sort_by(fn {_reason, count} -> count end, :desc)
  end

  defp get_rate_limited_percentage(stats) do
    total_requests = get_in(stats, [:http, :requests]) || 0
    rate_limited = get_rate_limited_count(stats)

    if total_requests > 0 do
      Float.round(rate_limited / total_requests * 100, 1)
    else
      0.0
    end
  end

  defp format_rate_limit_reason("rate_limited_http"), do: "Rate limit exceeded"

  defp format_rate_limit_reason(reason) when is_binary(reason) do
    reason
    |> String.replace("_", " ")
    |> String.replace("rate limited", "Rate limited")
    |> String.capitalize()
  end

  defp format_rate_limit_reason(reason), do: to_string(reason)

  defp rate_limit_severity_class(count) when count > 100 do
    "bg-red-100 text-red-800 dark:bg-red-800 dark:text-red-100"
  end

  defp rate_limit_severity_class(count) when count > 10 do
    "bg-amber-100 text-amber-800 dark:bg-amber-800 dark:text-amber-100"
  end

  defp rate_limit_severity_class(count) when count > 0 do
    "bg-yellow-100 text-yellow-800 dark:bg-yellow-800 dark:text-yellow-100"
  end

  defp rate_limit_severity_class(_) do
    "bg-gray-100 text-gray-800 dark:bg-gray-800 dark:text-gray-100"
  end

  defp rate_limit_percentage_color(percentage) when percentage >= 50.0 do
    "text-red-600 dark:text-red-400"
  end

  defp rate_limit_percentage_color(percentage) when percentage >= 20.0 do
    "text-amber-600 dark:text-amber-400"
  end

  defp rate_limit_percentage_color(percentage) when percentage > 0 do
    "text-yellow-600 dark:text-yellow-400"
  end

  defp rate_limit_percentage_color(_) do
    "text-gray-900 dark:text-white"
  end
end

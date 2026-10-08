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
  attr :time_range, :any, default: 60
  attr :time_anchor, :any, default: nil, doc: "An earlier window the range's ‹ › stepped to"
  attr :date_from, :string, default: nil
  attr :date_to, :string, default: nil
  attr :streams, :map, required: true
  attr :passthrough_hosts_stream, :any, default: nil
  attr :paused, :boolean, default: false
  attr :pending_updates, :integer, default: 0
  attr :new_hosts_count, :integer, default: 0
  attr :recording_mode, :atom, default: :record_all
  attr :timezone, :string, default: "UTC"
  attr :stats_collapsed, :boolean, required: true
  attr :filters_collapsed, :boolean, default: false
  attr :filter_errors, :map, default: %{}
  attr :target, :any, default: nil

  def passthrough_stats_component(assigns) do
    ~H"""
    <div class="space-y-6">
      <%!-- Statistics Cards --%>
      <.statistics_panel
        id="passthrough_stats"
        title="Passthrough Traffic Statistics"
        subtitle="Monitor HTTPS passthrough, HTTP passthrough, fallback, and rate limited traffic"
        collapsed={@stats_collapsed}
        grid_cols="4"
      >
        <:stat>
          <.passthrough_stat_card
            title="HTTPS Passthrough"
            badge_text="Ignored"
            badge_color="bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-100"
            stats={@stats.intentional}
            empty_message="No HTTPS passthrough traffic"
          >
            <:metric label="Connections" value={format_number(@stats.intentional.connections)} />
            <:metric label="Bytes Sent" value={format_bytes(@stats.intentional.bytes_sent)} />
            <:metric
              label="Bytes Received"
              value={format_bytes(@stats.intentional.bytes_received)}
            />
          </.passthrough_stat_card>
        </:stat>
        <:stat>
          <.passthrough_stat_card
            title="HTTP Passthrough"
            badge_text="Ignored"
            badge_color="bg-blue-100 text-blue-800 dark:bg-blue-800 dark:text-blue-100"
            stats={@stats.http}
            empty_message="No HTTP passthrough traffic"
          >
            <:metric label="Total Requests" value={format_number(@stats.http.requests)} />
            <:metric
              label="Avg Response Time"
              value={format_duration(@stats.http.avg_response_time_us)}
            />
            <:metric label="Requests/sec" value={format_rate(@stats.http.requests_per_second)} />
            <:breakdown :if={map_size(@stats.http.status_codes) > 0} title="Status Codes">
              <div
                :for={{code, count} <- @stats.http.status_codes}
                class="flex justify-between text-sm"
              >
                <span class={status_code_color(code)}>{code}</span>
                <span class="text-gray-900 dark:text-white font-medium">
                  {format_number(count)}
                </span>
              </div>
            </:breakdown>
          </.passthrough_stat_card>
        </:stat>
        <:stat>
          <.passthrough_stat_card
            title="HTTPS Fallback"
            badge_text="MITM Failed"
            badge_color={fallback_severity_class(@stats.fallback.fallback_rate)}
            stats={@stats.fallback}
            empty_message="No fallback events"
          >
            <:metric label="Fallback Count" value={format_number(@stats.fallback.count)} />
            <:metric
              label="Fallback Rate"
              value={format_percentage(@stats.fallback.fallback_rate)}
              value_color={fallback_rate_color(@stats.fallback.fallback_rate)}
            />
            <:breakdown :if={map_size(@stats.fallback.reasons) > 0} title="Failure Reasons">
              <div
                :for={{label, count} <- fallback_reason_rows(@stats.fallback.reasons)}
                class="flex justify-between text-sm"
              >
                <span class="text-gray-600 dark:text-gray-300">{label}</span>
                <span class="text-gray-900 dark:text-white font-medium">
                  {format_number(count)}
                </span>
              </div>
            </:breakdown>
          </.passthrough_stat_card>
        </:stat>
        <:stat>
          <.passthrough_stat_card
            title="Rate Limited"
            badge_text="Not Recorded"
            badge_color={rate_limit_severity_class(get_rate_limited_count(@stats))}
            stats={%{count: get_rate_limited_count(@stats)}}
            empty_message="No rate-limited traffic"
          >
            <:metric label="HTTP Requests" value={format_number(get_rate_limited_count(@stats))} />
            <:metric
              label="% of Total"
              value={format_percentage(get_rate_limited_percentage(@stats))}
              value_color={rate_limit_percentage_color(get_rate_limited_percentage(@stats))}
            />
            <:breakdown :if={get_rate_limited_count(@stats) > 0} title="Rate Limit Reasons">
              <div
                :for={{reason, count} <- get_rate_limited_reasons(@stats)}
                class="flex justify-between text-sm"
              >
                <span class="text-gray-600 dark:text-gray-300">
                  {format_rate_limit_reason(reason)}
                </span>
                <span class="text-gray-900 dark:text-white font-medium">
                  {format_number(count)}
                </span>
              </div>
            </:breakdown>
          </.passthrough_stat_card>
        </:stat>
      </.statistics_panel>

      <%!-- Hosts Table --%>
      <.passthrough_hosts_table
        hosts_data={@hosts_data}
        loading={@hosts_loading}
        streams={@streams}
        passthrough_hosts_stream={@passthrough_hosts_stream}
        time_range={@time_range}
        time_anchor={@time_anchor}
        date_from={@date_from}
        date_to={@date_to}
        paused={@paused}
        pending_updates={@pending_updates}
        new_hosts_count={@new_hosts_count}
        recording_mode={@recording_mode}
        timezone={@timezone}
        filters_collapsed={@filters_collapsed}
        filter_errors={@filter_errors}
        target={@target}
      />
    </div>
    """
  end

  # Specialized card component for passthrough statistics
  attr :title, :string, required: true
  attr :badge_text, :string, required: true
  attr :badge_color, :string, required: true
  attr :stats, :map, required: true
  attr :empty_message, :string, required: true

  slot :metric, doc: "Individual metric rows" do
    attr :label, :string, required: true
    attr :value, :any, required: true
    attr :value_color, :string
  end

  slot :breakdown, doc: "Optional breakdown section" do
    attr :title, :string, required: true
  end

  defp passthrough_stat_card(assigns) do
    # Determine if stats are empty based on common patterns
    assigns =
      assign(
        assigns,
        :is_empty,
        Map.get(
          assigns.stats,
          :connections,
          Map.get(assigns.stats, :requests, Map.get(assigns.stats, :count, 0))
        ) == 0
      )

    ~H"""
    <div class="bg-gray-50 dark:bg-gray-700 border border-gray-200 dark:border-gray-700 rounded-lg p-4">
      <div class="flex items-center justify-between mb-3">
        <h2 class="text-sm font-medium text-gray-900 dark:text-white">
          {@title}
        </h2>
        <span class={[
          "inline-flex items-center px-2 py-1 rounded-full text-xs font-medium",
          @badge_color
        ]}>
          {@badge_text}
        </span>
      </div>

      <div class="space-y-2">
        <div :for={metric <- @metric} class="flex justify-between items-center">
          <span class="text-xs text-gray-600 dark:text-gray-300">{metric.label}</span>
          <span class={[
            "text-lg font-semibold",
            Map.get(metric, :value_color, "text-gray-900 dark:text-white")
          ]}>
            {metric.value}
          </span>
        </div>

        <div
          :for={breakdown <- @breakdown}
          class="mt-3 pt-3 border-t border-gray-300 dark:border-gray-600"
        >
          <h4 class="text-xs font-medium text-gray-700 dark:text-gray-300 mb-2">
            {breakdown.title}
          </h4>
          <div class="space-y-1">
            {render_slot(breakdown)}
          </div>
        </div>

        <div :if={@is_empty} class="text-center py-4">
          <p class="text-gray-500 dark:text-gray-300 text-xs">
            {@empty_message}
          </p>
        </div>
      </div>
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

  # The key is stored data, so the atom form is reduced to the string form and
  # never the other way round.
  defp format_reason(reason) when is_atom(reason),
    do: reason |> Atom.to_string() |> format_reason()

  defp format_reason("ssl_handshake_failed"), do: "SSL handshake failed"

  defp format_reason(reason) when is_binary(reason),
    do: reason |> String.replace("_", " ") |> String.capitalize()

  defp format_reason(reason), do: to_string(reason)

  # Live ETS counts carry atom keys and rows read back from the database carry
  # string keys, and the collector merges both into one map. Folding on the
  # label gives one row per reason, whichever form it arrived in.
  defp fallback_reason_rows(reasons) do
    reasons
    |> Enum.reduce(%{}, fn {reason, count}, acc ->
      Map.update(acc, format_reason(reason), count, &(&1 + count))
    end)
    |> Enum.sort_by(fn {label, count} -> {-count, label} end)
  end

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
    "text-gray-600 dark:text-gray-300"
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

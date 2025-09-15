defmodule ReactiveProxyWeb.Components.PassthroughHostsTable do
  @moduledoc """
  Component for displaying a paginated table of passthrough hosts.
  Shows all hosts with passthrough traffic, sortable and searchable.
  """

  use ReactiveProxyWeb, :html

  attr :hosts_data, :map, required: true
  attr :loading, :boolean, default: false
  attr :streams, :map, required: true
  attr :passthrough_hosts_stream, :any, default: nil

  def passthrough_hosts_table(assigns) do
    ~H"""
    <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg">
      <%!-- Header with title and search --%>
      <div class="p-6 border-b border-gray-200 dark:border-gray-700">
        <div class="flex items-center justify-between">
          <h3 class="text-lg font-semibold text-gray-900 dark:text-white">
            All Passthrough Hosts
            <span :if={@hosts_data} class="ml-2 text-sm font-normal text-gray-500 dark:text-gray-400">
              ({@hosts_data.total_count} total)
            </span>
          </h3>

          <%!-- Search input --%>
          <div class="relative">
            <form phx-change="search_hosts">
              <input
                type="text"
                name="search"
                value={Map.get(@hosts_data || %{}, :search, "")}
                phx-debounce="300"
                placeholder="Search hosts..."
                class="pl-10 pr-4 py-2 border border-gray-300 dark:border-gray-600 rounded-lg text-sm focus:ring-blue-500 focus:border-blue-500 dark:bg-gray-700 dark:text-white"
              />
            </form>
            <div class="absolute inset-y-0 left-0 pl-3 flex items-center pointer-events-none">
              <svg class="h-4 w-4 text-gray-400" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                <path
                  stroke-linecap="round"
                  stroke-linejoin="round"
                  stroke-width="2"
                  d="M21 21l-6-6m2-5a7 7 0 11-14 0 7 7 0 0114 0z"
                />
              </svg>
            </div>
          </div>
        </div>
      </div>

      <%!-- Table --%>
      <div class="overflow-x-auto">
        <table class="min-w-full divide-y divide-gray-200 dark:divide-gray-700">
          <thead class="bg-gray-50 dark:bg-gray-900">
            <tr>
              <th scope="col" class="px-6 py-3 text-left">
                <button
                  phx-click="sort_hosts"
                  phx-value-field="name"
                  class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider flex items-center hover:text-gray-700 dark:hover:text-gray-200"
                >
                  Host
                  <.sort_indicator
                    field="name"
                    current_sort={@hosts_data[:sort_by]}
                    sort_order={@hosts_data[:sort_order]}
                  />
                </button>
              </th>
              <th scope="col" class="px-6 py-3 text-left">
                <button
                  phx-click="sort_hosts"
                  phx-value-field="last_accessed"
                  class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider flex items-center hover:text-gray-700 dark:hover:text-gray-200"
                >
                  Last Accessed
                  <.sort_indicator
                    field="last_accessed"
                    current_sort={@hosts_data[:sort_by]}
                    sort_order={@hosts_data[:sort_order]}
                  />
                </button>
              </th>
              <th scope="col" class="px-6 py-3 text-left">
                <span class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                  Type
                </span>
              </th>
              <th scope="col" class="px-6 py-3 text-left">
                <span class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                  Connections
                </span>
              </th>
              <th scope="col" class="px-6 py-3 text-left">
                <span class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                  Requests
                </span>
              </th>
              <th scope="col" class="px-6 py-3 text-left">
                <span class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                  Traffic
                </span>
              </th>
              <th scope="col" class="px-6 py-3 text-left">
                <span class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                  Fallback Rate
                </span>
              </th>
            </tr>
          </thead>
          <tbody
            id="passthrough-hosts-table"
            phx-update="stream"
            class="bg-white dark:bg-gray-800 divide-y divide-gray-200 dark:divide-gray-700"
          >
            <tr
              :if={@loading && (@passthrough_hosts_stream == nil || @passthrough_hosts_stream == [])}
              class="bg-white dark:bg-gray-800"
            >
              <td colspan="7" class="px-6 py-8 text-center">
                <div class="flex justify-center">
                  <div class="animate-spin rounded-full h-8 w-8 border-b-2 border-blue-500"></div>
                </div>
                <p class="mt-2 text-sm text-gray-500 dark:text-gray-400">Loading hosts...</p>
              </td>
            </tr>

            <tr
              :if={
                !@loading && (!@hosts_data || @hosts_data.hosts == [] || @hosts_data.total_count == 0)
              }
              class="bg-white dark:bg-gray-800"
            >
              <td colspan="7" class="px-6 py-8 text-center text-sm text-gray-500 dark:text-gray-400">
                No passthrough hosts found
              </td>
            </tr>

            <tr
              :for={{id, host} <- @passthrough_hosts_stream || []}
              id={id}
              class="hover:bg-gray-50 dark:hover:bg-gray-700"
            >
              <td class="px-6 py-4 whitespace-nowrap">
                <div
                  class="text-sm font-medium text-gray-900 dark:text-white max-w-xs overflow-hidden text-ellipsis"
                  title={host.host}
                >
                  {host.host}
                </div>
              </td>
              <td class="px-6 py-4 whitespace-nowrap">
                <div class="text-sm text-gray-900 dark:text-white">
                  {format_datetime(host.last_seen)}
                </div>
                <div class="text-xs text-gray-500 dark:text-gray-400">
                  {time_ago(host.last_seen)}
                </div>
              </td>
              <td class="px-6 py-4 whitespace-nowrap">
                <div class="flex gap-1">
                  <span :for={type <- host.types} class={type_badge_class(type)}>
                    {format_type(type)}
                  </span>
                </div>
              </td>
              <td class="px-6 py-4 whitespace-nowrap">
                <div class="text-sm text-gray-900 dark:text-white">
                  {format_count(Map.get(host, :connection_count, 0))}
                </div>
              </td>
              <td class="px-6 py-4 whitespace-nowrap">
                <div class="text-sm text-gray-900 dark:text-white">
                  {format_count(Map.get(host, :request_count, 0))}
                </div>
              </td>
              <td class="px-6 py-4 whitespace-nowrap">
                <div class="text-sm text-gray-900 dark:text-white">
                  <div>↑ {format_bytes(host.bytes_sent)}</div>
                  <div>↓ {format_bytes(host.bytes_received)}</div>
                </div>
              </td>
              <td class="px-6 py-4 whitespace-nowrap">
                <div
                  :if={host.fallback_rate && host.fallback_rate > 0}
                  class={fallback_rate_class(host.fallback_rate)}
                >
                  {Float.round(host.fallback_rate, 1)}%
                </div>
                <div
                  :if={!host.fallback_rate || host.fallback_rate == 0}
                  class="text-sm text-gray-400 dark:text-gray-500"
                >
                  -
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <%!-- Pagination --%>
      <div
        :if={@hosts_data && @hosts_data.total_pages > 1}
        class="px-6 py-4 border-t border-gray-200 dark:border-gray-700"
      >
        <div class="flex items-center justify-between">
          <div class="text-sm text-gray-700 dark:text-gray-300">
            Showing
            <span class="font-medium">{(@hosts_data.page - 1) * @hosts_data.per_page + 1}</span>
            to
            <span class="font-medium">
              {min(@hosts_data.page * @hosts_data.per_page, @hosts_data.total_count)}
            </span>
            of <span class="font-medium">{@hosts_data.total_count}</span>
            hosts
          </div>

          <div class="flex gap-2">
            <button
              phx-click="change_hosts_page"
              phx-value-page={@hosts_data.page - 1}
              disabled={@hosts_data.page <= 1}
              class={[
                "px-3 py-1 text-sm rounded-md",
                @hosts_data.page <= 1 &&
                  "bg-gray-100 text-gray-400 cursor-not-allowed dark:bg-gray-700 dark:text-gray-500",
                @hosts_data.page > 1 &&
                  "bg-white text-gray-700 hover:bg-gray-50 border border-gray-300 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600 dark:hover:bg-gray-700"
              ]}
            >
              Previous
            </button>

            <%!-- Page numbers --%>
            <div class="flex gap-1">
              <%= for page <- pagination_range(@hosts_data.page, @hosts_data.total_pages) do %>
                <button
                  phx-click="change_hosts_page"
                  phx-value-page={page}
                  class={[
                    "px-3 py-1 text-sm rounded-md",
                    page == @hosts_data.page && "bg-blue-500 text-white",
                    page != @hosts_data.page &&
                      "bg-white text-gray-700 hover:bg-gray-50 border border-gray-300 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600 dark:hover:bg-gray-700"
                  ]}
                >
                  {page}
                </button>
              <% end %>
            </div>

            <button
              phx-click="change_hosts_page"
              phx-value-page={@hosts_data.page + 1}
              disabled={@hosts_data.page >= @hosts_data.total_pages}
              class={[
                "px-3 py-1 text-sm rounded-md",
                @hosts_data.page >= @hosts_data.total_pages &&
                  "bg-gray-100 text-gray-400 cursor-not-allowed dark:bg-gray-700 dark:text-gray-500",
                @hosts_data.page < @hosts_data.total_pages &&
                  "bg-white text-gray-700 hover:bg-gray-50 border border-gray-300 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600 dark:hover:bg-gray-700"
              ]}
            >
              Next
            </button>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp sort_indicator(assigns) do
    ~H"""
    <span :if={@current_sort == String.to_atom(@field)} class="ml-1">
      <%= if @sort_order == :asc do %>
        <svg class="w-4 h-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
          <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M5 15l7-7 7 7" />
        </svg>
      <% else %>
        <svg class="w-4 h-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
          <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M19 9l-7 7-7-7" />
        </svg>
      <% end %>
    </span>
    """
  end

  # Helper functions

  defp format_datetime(nil), do: "Never"

  defp format_datetime(datetime) do
    Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S UTC")
  end

  defp time_ago(nil), do: ""

  defp time_ago(datetime) do
    seconds = DateTime.diff(DateTime.utc_now(), datetime)

    cond do
      seconds < 60 -> "#{seconds}s ago"
      seconds < 3600 -> "#{div(seconds, 60)}m ago"
      seconds < 86400 -> "#{div(seconds, 3600)}h ago"
      true -> "#{div(seconds, 86400)}d ago"
    end
  end

  defp type_badge_class(:https_passthrough),
    do:
      "inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-100"

  defp type_badge_class(:https_fallback),
    do:
      "inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-yellow-100 text-yellow-800 dark:bg-yellow-800 dark:text-yellow-100"

  defp type_badge_class(:http_passthrough),
    do:
      "inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-blue-100 text-blue-800 dark:bg-blue-800 dark:text-blue-100"

  defp type_badge_class(_),
    do:
      "inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-gray-100 text-gray-800 dark:bg-gray-800 dark:text-gray-100"

  defp format_type(:https_passthrough), do: "HTTPS"
  defp format_type(:https_fallback), do: "Fallback"
  defp format_type(:http_passthrough), do: "HTTP"
  defp format_type(type), do: to_string(type)

  defp format_count(0), do: "-"
  defp format_count(nil), do: "-"
  defp format_count(num), do: format_number(num)

  defp format_number(num) when is_integer(num) and num >= 1_000_000 do
    "#{Float.round(num / 1_000_000, 1)}M"
  end

  defp format_number(num) when is_integer(num) and num >= 1_000 do
    "#{Float.round(num / 1_000, 1)}K"
  end

  defp format_number(num) when is_integer(num), do: Integer.to_string(num)
  defp format_number(_), do: "0"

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

  defp fallback_rate_class(rate) when rate >= 10.0,
    do: "text-sm font-medium text-red-600 dark:text-red-400"

  defp fallback_rate_class(rate) when rate >= 5.0,
    do: "text-sm font-medium text-amber-600 dark:text-amber-400"

  defp fallback_rate_class(_), do: "text-sm font-medium text-yellow-600 dark:text-yellow-400"

  defp pagination_range(_current_page, total_pages) when total_pages <= 7 do
    1..total_pages
  end

  defp pagination_range(current_page, total_pages) do
    cond do
      current_page <= 3 ->
        1..5

      current_page >= total_pages - 2 ->
        (total_pages - 4)..total_pages

      true ->
        (current_page - 2)..(current_page + 2)
    end
  end
end

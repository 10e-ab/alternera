defmodule ReactiveProxyWeb.Components.TimelineChart do
  @moduledoc """
  Timeline chart component for visualizing HTTP traffic distribution over time.
  Uses ApexCharts via a LiveView hook for client-side rendering.
  """

  use Phoenix.Component
  import ReactiveProxyWeb.CoreComponents, only: [icon: 1]

  @doc """
  Renders an interactive timeline chart.

  ## Attributes

    * `id` - The DOM ID for the chart container (required)
    * `collapsed` - Whether the timeline is collapsed (default: false)
    * `loading` - Whether data is currently loading (default: false)
    * `has_data` - Whether there is data to display (default: false)
    * `total_count` - Total number of requests in the time range
    * `resolution` - Current time resolution (e.g., :minutes, :hours)
    * `bucket_duration` - Duration of each bucket in seconds
    * `class` - Additional CSS classes for the container

  """
  attr :id, :string, required: true
  attr :collapsed, :boolean, default: false
  attr :loading, :boolean, default: false
  attr :has_data, :boolean, default: false
  attr :total_count, :integer, default: 0
  attr :resolution, :atom, default: :minutes
  attr :bucket_duration, :integer, default: 60
  attr :class, :string, default: ""

  def timeline_chart(assigns) do
    ~H"""
    <div class={["mb-4 bg-white dark:bg-gray-800 shadow-sm rounded-lg", @class]}>
      <%!-- Clickable Header --%>
      <button
        type="button"
        phx-click="toggle_timeline"
        class={[
          "w-full flex items-center gap-1.5 text-left hover:bg-gray-50 dark:hover:bg-gray-700 rounded-t-lg transition-colors",
          if(@collapsed,
            do: "px-3 py-2 rounded-b-lg",
            else: "px-4 py-2 border-b border-gray-200 dark:border-gray-700"
          )
        ]}
        aria-label={if @collapsed, do: "Expand timeline", else: "Collapse timeline"}
      >
        <div class="flex-shrink-0 p-0.5 text-gray-500 dark:text-gray-400">
          <.icon
            name={if @collapsed, do: "hero-chevron-right", else: "hero-chevron-down"}
            class="w-4 h-4"
          />
        </div>
        <.icon name="hero-chart-bar" class="w-5 h-5 text-gray-500 dark:text-gray-400" />
        <h3 class="text-sm font-semibold text-gray-900 dark:text-white">
          Timeline
        </h3>
        <span
          :if={@total_count > 0}
          class="text-xs text-gray-500 dark:text-gray-400"
        >
          ({format_count(@total_count)} requests)
        </span>
        <span
          :if={@resolution && !@collapsed}
          class="text-xs px-2 py-0.5 rounded bg-gray-100 dark:bg-gray-700 text-gray-600 dark:text-gray-400"
        >
          {format_resolution(@resolution)}
        </span>
      </button>

      <%!-- Chart Container (only when expanded) --%>
      <div :if={!@collapsed} class="relative">
        <%!-- Loading Overlay --%>
        <div
          :if={@loading}
          class="absolute inset-0 bg-white/50 dark:bg-gray-800/50 flex items-center justify-center z-10"
        >
          <div class="flex items-center gap-2 text-sm text-gray-600 dark:text-gray-400">
            <.icon name="hero-arrow-path" class="w-4 h-4 animate-spin" /> Loading timeline...
          </div>
        </div>

        <%!-- Chart Area --%>
        <div class="px-4 py-2">
          <div
            id={@id}
            phx-hook="TimelineChart"
            phx-update="ignore"
            data-timezone="UTC"
            class="h-28 w-full relative"
            style="touch-action: none;"
          >
            <%!-- Empty state when no data --%>
            <div
              :if={!@has_data && !@loading}
              class="h-full flex items-center justify-center text-sm text-gray-500 dark:text-gray-400"
            >
              <.icon name="hero-chart-bar" class="w-5 h-5 mr-2 opacity-50" />
              No data to display. Run a search to see the timeline.
            </div>
          </div>
        </div>
      </div>

      <%!-- Footer (only when expanded) --%>
      <div
        :if={!@collapsed}
        class="px-4 py-2 border-t border-gray-200 dark:border-gray-700 text-xs text-gray-500 dark:text-gray-400"
      >
        Drag on the chart to zoom into a time range
      </div>
    </div>
    """
  end

  defp format_count(count) when count >= 1_000_000 do
    "#{Float.round(count / 1_000_000, 1)}M"
  end

  defp format_count(count) when count >= 1_000 do
    "#{Float.round(count / 1_000, 1)}K"
  end

  defp format_count(count), do: to_string(count)

  defp format_resolution(:one_second), do: "1s buckets"
  defp format_resolution(:seconds), do: "10s buckets"
  defp format_resolution(:minutes), do: "1m buckets"
  defp format_resolution(:quarter_hours), do: "15m buckets"
  defp format_resolution(:hours), do: "1h buckets"
  defp format_resolution(:four_hours), do: "4h buckets"
  defp format_resolution(:days), do: "1d buckets"
  defp format_resolution(_), do: ""
end

defmodule ReactiveProxyWeb.StatisticsPanel do
  @moduledoc """
  Reusable statistics panel component for displaying grouped metrics in a consistent layout.

  Provides a wrapper around individual stat cards with:
  - Consistent section styling (background, shadow, padding)
  - Flexible title with optional subtitle
  - Responsive grid layout
  - Optional alerts/warnings section

  ## Examples

      # Basic statistics panel with stat cards
      <.statistics_panel title="System Statistics">
        <:stat>
          <.reactive_stat_card label="Total" value="1,234" unit="requests" />
        </:stat>
        <:stat>
          <.reactive_stat_card label="Active" value="45" unit="sessions" />
        </:stat>
      </.statistics_panel>

      # With subtitle and custom grid
      <.statistics_panel
        title="WebSocket Statistics"
        subtitle="Real-time session metrics"
        grid_cols="4"
      >
        <:stat>
          <.reactive_stat_card label="Active Sessions" value={@active} unit="sessions" />
        </:stat>
        <:stat>
          <.reactive_stat_card label="Total Sessions" value={@total} unit="sessions" />
        </:stat>
      </.statistics_panel>

      # With alerts section
      <.statistics_panel title="System Statistics">
        <:stat>
          <.reactive_stat_card label="Queue" value={@queue} unit="pending" />
        </:stat>
        <:alerts>
          <.reactive_alert_box variant="warning">
            High queue detected
          </.reactive_alert_box>
        </:alerts>
      </.statistics_panel>
  """
  use Phoenix.Component
  import ReactiveProxyWeb.CoreComponents, only: [icon: 1]

  attr :title, :string, required: true, doc: "Panel title"
  attr :subtitle, :string, default: nil, doc: "Optional subtitle"
  attr :id, :string, required: true, doc: "Unique identifier for the panel (used for URL state)"
  attr :collapsed, :boolean, default: false, doc: "Whether the panel is collapsed"

  attr :grid_cols, :string,
    default: "5",
    values: ~w(2 3 4 5 6),
    doc: "Number of grid columns at lg breakpoint"

  attr :class, :string, default: "", doc: "Additional CSS classes for the panel container"

  slot :stat, required: true, doc: "Individual statistic cards (use reactive_stat_card inside)"
  slot :alerts, doc: "Optional alerts/warnings section displayed below stats"

  def statistics_panel(assigns) do
    ~H"""
    <div class={[
      "bg-white dark:bg-gray-800 shadow-sm rounded-lg transition-all",
      if(@collapsed, do: "px-3 py-1.5", else: "p-4"),
      @class
    ]}>
      <%!-- Collapsed State: Show title --%>
      <button
        :if={@collapsed}
        type="button"
        phx-click="toggle_stats_panel"
        data-palette-section="Actions"
        class="flex items-center gap-1.5 w-full text-left cursor-pointer hover:bg-gray-50 dark:hover:bg-gray-700 rounded transition-colors p-1 -m-1"
        aria-label="Expand statistics"
      >
        <div class="flex-shrink-0 p-0.5 text-gray-500 dark:text-gray-400">
          <.icon name="hero-chevron-right" class="w-4 h-4" />
        </div>
        <h2 class="flex-1 text-sm font-semibold text-gray-900 dark:text-white">
          {@title}
        </h2>
      </button>

      <%!-- Expanded State: Show subtitle only --%>
      <button
        :if={!@collapsed && @subtitle}
        type="button"
        phx-click="toggle_stats_panel"
        data-palette-section="Actions"
        class="flex items-center gap-1.5 mb-3 w-full text-left cursor-pointer hover:bg-gray-50 dark:hover:bg-gray-700 rounded transition-colors p-1 -m-1"
        aria-label="Collapse statistics"
      >
        <div class="flex-shrink-0 p-0.5 text-gray-500 dark:text-gray-400">
          <.icon name="hero-chevron-down" class="w-4 h-4" />
        </div>
        <p class="flex-1 text-sm text-gray-600 dark:text-gray-400">
          {@subtitle}
        </p>
      </button>

      <%!-- Expanded State without subtitle: Show chevron only --%>
      <button
        :if={!@collapsed && !@subtitle}
        type="button"
        phx-click="toggle_stats_panel"
        data-palette-section="Actions"
        class="mb-3 p-0.5 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 transition-colors rounded cursor-pointer"
        aria-label="Collapse statistics"
      >
        <.icon name="hero-chevron-down" class="w-4 h-4" />
      </button>

      <%!-- Statistics Grid (collapsible) --%>
      <div :if={!@collapsed}>
        <div class={[
          "grid gap-4",
          grid_class(@grid_cols)
        ]}>
          <div :for={stat <- @stat}>
            {render_slot(stat)}
          </div>
        </div>

        <%!-- Alerts Section (optional) --%>
        <div :if={@alerts != []} class="mt-4 space-y-2">
          {render_slot(@alerts)}
        </div>
      </div>
    </div>
    """
  end

  # Helper function to generate responsive grid classes based on column count
  defp grid_class("2"), do: "grid-cols-1 md:grid-cols-2"
  defp grid_class("3"), do: "grid-cols-1 md:grid-cols-2 lg:grid-cols-3"
  defp grid_class("4"), do: "grid-cols-1 md:grid-cols-2 lg:grid-cols-4"
  defp grid_class("5"), do: "grid-cols-2 md:grid-cols-3 lg:grid-cols-5"
  defp grid_class("6"), do: "grid-cols-2 md:grid-cols-3 lg:grid-cols-6"
  defp grid_class(_), do: "grid-cols-2 md:grid-cols-3 lg:grid-cols-5"
end

defmodule AlterneraWeb.StatisticsPanel do
  @moduledoc """
  Reusable statistics panel component for displaying grouped metrics in a consistent layout.

  Provides a wrapper around individual stat cards with:
  - Consistent section styling (background, shadow, padding)
  - Flexible title with optional subtitle
  - Responsive grid layout
  - Collapsed, the same figures on one line
  - Optional alerts/warnings section, on show collapsed too

  ## Examples

      # Basic statistics panel with stat cards
      <.statistics_panel title="System Statistics">
        <:stat>
          <.alternera_stat_card label="Total" value="1,234" unit="requests" />
        </:stat>
        <:stat>
          <.alternera_stat_card label="Active" value="45" unit="sessions" />
        </:stat>
      </.statistics_panel>

      # With subtitle and custom grid
      <.statistics_panel
        title="WebSocket Statistics"
        subtitle="Real-time session metrics"
      >
        <:stat>
          <.alternera_stat_card label="Active Sessions" value={@active} unit="sessions" />
        </:stat>
        <:stat>
          <.alternera_stat_card label="Total Sessions" value={@total} unit="sessions" />
        </:stat>
      </.statistics_panel>

      # With alerts section
      <.statistics_panel title="System Statistics">
        <:stat>
          <.alternera_stat_card label="Queue" value={@queue} unit="pending" />
        </:stat>
        <:alerts>
          <.callout kind={:warning}>
            High queue detected
          </.callout>
        </:alerts>
      </.statistics_panel>
  """
  use Phoenix.Component
  import AlterneraWeb.Components.Disclosure, only: [collapse_toggle: 1]

  attr :title, :string, required: true, doc: "Panel title"
  attr :subtitle, :string, default: nil, doc: "Optional subtitle"
  attr :id, :string, required: true, doc: "Unique identifier for the panel (used for URL state)"
  attr :collapsed, :boolean, default: false, doc: "Whether the panel is collapsed"

  attr :class, :string, default: "", doc: "Additional CSS classes for the panel container"

  attr :loading, :boolean,
    default: false,
    doc: "Dims the cards while their figures are being read again"

  slot :stat, required: true, doc: "Individual statistic cards (use alternera_stat_card inside)"

  slot :figure,
    doc: "What the collapsed line says, for a panel whose cards are not `alternera_stat_card`s" do
    attr :label, :string, required: true
  end

  slot :details, doc: "Charts under the cards, shown only while the panel is open"
  slot :alerts, doc: "Warnings below the figures, shown collapsed too"

  def statistics_panel(assigns) do
    ~H"""
    <div class={["alternera-card alternera-stats-panel", @class]}>
      <div class={["flex flex-wrap items-center gap-x-5 gap-y-1", !@collapsed && "mb-3"]}>
        <.collapse_toggle
          collapsed={@collapsed}
          title={@title}
          label="statistics"
          subtitle={@subtitle}
          phx-click="toggle_stats_panel"
          data-palette-section="Actions"
          class={if(@collapsed, do: "shrink-0", else: "w-full")}
        />
        <%!-- Collapsed, the same cards as one line of figures
             (`.alternera-stats-line`), so a figure is written once. --%>
        <div
          :if={@collapsed}
          id={"#{@id}-line"}
          class={["alternera-stats-line", @loading && "opacity-60"]}
          data-stats-loading={@loading && "true"}
        >
          <%= if @figure == [] do %>
            <%= for stat <- @stat do %>
              {render_slot(stat)}
            <% end %>
          <% else %>
            <div :for={figure <- @figure} class="alternera-stat-card">
              <div data-part="label">{figure.label}</div>
              <div data-part="value" class="text-gray-900 dark:text-white">
                {render_slot(figure)}
              </div>
            </div>
          <% end %>
        </div>
      </div>

      <div
        :if={!@collapsed}
        class={["alternera-stats-tiles", @loading && "opacity-60"]}
        data-stats-loading={@loading && "true"}
      >
        <div :for={stat <- @stat}>
          {render_slot(stat)}
        </div>
      </div>
      <div :if={!@collapsed and @details != []} class="mt-4">{render_slot(@details)}</div>
      <div :if={@alerts != []} class="alternera-stats-alerts">{render_slot(@alerts)}</div>
    </div>
    """
  end
end

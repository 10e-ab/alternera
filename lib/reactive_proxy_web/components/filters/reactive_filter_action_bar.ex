defmodule ReactiveProxyWeb.Filters.ReactiveFilterActionBar do
  @moduledoc """
  Reusable action bar component for filter forms with badges and buttons.

  ## Examples

      # Simple action bar with filter count and clear/search buttons
      <.reactive_filter_action_bar
        active_filter_count={@active_filter_count}
        clear_event="clear_filters"
        submit_label="Search"
        submit_icon="hero-magnifying-glass"
      />

      # With result count on left side
      <.reactive_filter_action_bar
        active_filter_count={@active_filter_count}
        clear_event="clear_filters"
        submit_label="Search"
      >
        <:left_content>
          Showing {@displayed_count} of {@total_count} results
        </:left_content>
      </.reactive_filter_action_bar>

      # With pending updates badge
      <.reactive_filter_action_bar
        active_filter_count={@active_filter_count}
        pending_updates={@pending_updates}
        show_pending={@paused && @pending_updates > 0}
        clear_event="clear_filters"
        clear_label="Clear All Filters"
      >
        <:action>
          <.button phx-click="refresh">
            <.icon name="hero-arrow-path" class="w-4 h-4 mr-1" /> Refresh
          </.button>
        </:action>
      </.reactive_filter_action_bar>

      # Custom actions only (no default buttons)
      <.reactive_filter_action_bar
        active_filter_count={@active_filter_count}
        show_default_buttons={false}
      >
        <:action>
          <button type="button" phx-click="custom_action">
            Custom Action
          </button>
        </:action>
      </.reactive_filter_action_bar>
  """
  use Phoenix.Component
  import ReactiveProxyWeb.CoreComponents, only: [icon: 1]

  attr :active_filter_count, :integer, default: 0, doc: "Number of active filters"

  attr :pending_updates, :integer,
    default: 0,
    doc: "Number of pending updates (for pause/resume functionality)"

  attr :show_pending, :boolean, default: false, doc: "Whether to show pending updates badge"

  attr :clear_event, :string,
    default: nil,
    doc: "Phoenix event for clear filters button (e.g., 'clear_filters')"

  attr :clear_label, :string, default: "Clear Filters", doc: "Clear button label"

  attr :submit_label, :string,
    default: nil,
    doc: "Submit button label (e.g., 'Search', 'Apply')"

  attr :submit_icon, :string,
    default: nil,
    doc: "Submit button icon (e.g., 'hero-magnifying-glass')"

  attr :show_default_buttons, :boolean,
    default: true,
    doc: "Show default Clear/Submit buttons"

  attr :justify, :string,
    default: "between",
    values: ~w(between end start),
    doc: "Flexbox justify content (between, end, start)"

  attr :class, :string, default: "", doc: "Additional CSS classes"

  slot :left_content, doc: "Optional left-side content (e.g., result count)"
  slot :action, doc: "Custom action buttons"

  def reactive_filter_action_bar(assigns) do
    ~H"""
    <div class={["mt-4 flex items-center flex-wrap gap-2", justify_class(@justify), @class]}>
      <%= if @left_content != [] do %>
        <div class="flex items-center flex-wrap gap-2 text-sm text-gray-600 dark:text-gray-400">
          <span class="whitespace-nowrap">{render_slot(@left_content)}</span>
          <%= if @active_filter_count > 0 do %>
            <span class="px-2 py-1 text-xs bg-blue-600 text-white rounded-full whitespace-nowrap">
              {@active_filter_count}
              <span class="hidden sm:inline">
                {if @active_filter_count == 1, do: "active filter", else: "active filters"}
              </span>
              <span class="sm:hidden">active</span>
            </span>
          <% end %>
        </div>
      <% end %>

      <div class="flex items-center gap-2">
        <%!-- Active filter count badge (when no left content) --%>
        <%= if @left_content == [] && @active_filter_count > 0 do %>
          <span class="px-2 py-1 text-xs bg-blue-600 text-white rounded-full whitespace-nowrap">
            {@active_filter_count}
            <span class="hidden sm:inline">
              {if @active_filter_count == 1, do: "active filter", else: "active filters"}
            </span>
            <span class="sm:hidden">active</span>
          </span>
        <% end %>
        <%!-- Pending updates badge --%>
        <%= if @show_pending && @pending_updates > 0 do %>
          <span class="px-2 py-1 text-xs bg-amber-600 text-white rounded-full animate-pulse whitespace-nowrap">
            {@pending_updates} pending
          </span>
        <% end %>
        <%!-- Default buttons --%>
        <%= if @show_default_buttons do %>
          <%= if @clear_event do %>
            <button
              type="button"
              phx-click={@clear_event}
              disabled={@active_filter_count == 0}
              class={[
                "px-3 py-2 rounded-md focus:outline-none focus:ring-2 focus:ring-gray-500 whitespace-nowrap",
                if(@active_filter_count > 0,
                  do: "bg-gray-600 text-white hover:bg-gray-700",
                  else:
                    "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-400 cursor-not-allowed"
                )
              ]}
              title={@clear_label}
            >
              <span class="sm:hidden">Clear</span>
              <span class="hidden sm:inline">{@clear_label}</span>
            </button>
          <% end %>
          <%= if @submit_label do %>
            <button
              type="submit"
              phx-disable-with="Processing..."
              class="px-4 py-2 min-w-[120px] bg-blue-600 text-white rounded-md hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500 whitespace-nowrap"
            >
              <%= if @submit_icon do %>
                <.icon name={@submit_icon} class="w-4 h-4 mr-1 inline" />
              <% end %>
              {@submit_label}
            </button>
          <% end %>
        <% end %>
        <%!-- Custom action buttons --%>
        <%= for action <- @action do %>
          {render_slot(action)}
        <% end %>
      </div>
    </div>
    """
  end

  defp justify_class("between"), do: "justify-between"
  defp justify_class("end"), do: "justify-end"
  defp justify_class("start"), do: "justify-start"
  defp justify_class(_), do: "justify-between"
end

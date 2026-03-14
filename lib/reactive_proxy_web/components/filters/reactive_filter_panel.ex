defmodule ReactiveProxyWeb.Filters.ReactiveFilterPanel do
  @moduledoc """
  Reusable collapsible filter panel component.

  This component provides a consistent UI for filter sections with:
  - Collapsible/expandable state
  - Active filter count badge
  - Result count display
  - Clear filters button
  - Form wrapper for filter inputs

  ## Examples

      # Basic usage with filter inputs
      <.reactive_filter_panel
        id="tests-filters"
        collapsed={@filters_collapsed}
        active_filter_count={@active_filter_count}
        displayed_count={@displayed_count}
        total_count={@total_count}
        item_type="tests"
        filter_description="Filter tests by name, status, and priority"
        toggle_event="toggle_filters"
        clear_event="clear_filters"
        filter_event="update_filters"
        filter_form={@filter_form}
        target={@myself}
      >
        <.reactive_filter_text_input
          label="Search"
          name="filters[name]"
          value={@filters["name"] || ""}
          placeholder="Search..."
        />
        <.reactive_filter_select
          label="Status"
          name="filters[status]"
          value={@filters["status"]}
          options={[{"All", "all"}, {"Active", "active"}]}
        />
      </.reactive_filter_panel>

      # With custom actions
      <.reactive_filter_panel
        id="monitor-filters"
        collapsed={@filters_collapsed}
        active_filter_count={@active_filter_count}
        displayed_count={@displayed_count}
        total_count={@total_count}
        item_type="requests"
        toggle_event="toggle_filters"
        clear_event="clear_filters"
        filter_event="filter_change"
        filter_form={@filter_form}
        target={@myself}
      >
        <%!-- Filter inputs --%>
        <:action>
          <button type="button" phx-click="refresh">Refresh</button>
        </:action>
      </.reactive_filter_panel>
  """
  use Phoenix.Component
  import ReactiveProxyWeb.CoreComponents, only: [icon: 1]

  attr :id, :string, required: true, doc: "Unique ID for the filter form"
  attr :collapsed, :boolean, default: false, doc: "Whether the filter panel is collapsed"

  attr :active_filter_count, :integer,
    default: 0,
    doc: "Number of active filters for badge display"

  attr :displayed_count, :integer, default: 0, doc: "Number of items currently displayed"
  attr :total_count, :integer, default: 0, doc: "Total number of items"

  attr :item_type, :string,
    default: "items",
    doc: "Type of items being filtered (e.g., 'tests', 'requests')"

  attr :filter_description, :string,
    default: nil,
    doc: "Description shown in expanded header (e.g., 'Filter tests by name and status')"

  attr :toggle_event, :string,
    default: "toggle_filters",
    doc: "Event name for toggling collapse/expand"

  attr :clear_event, :string,
    default: "clear_filters",
    doc: "Event name for clearing all filters"

  attr :filter_event, :string,
    default: "update_filters",
    doc: "Event name for filter changes (phx-change)"

  attr :filter_form, :any, required: true, doc: "The filter form (from to_form/1)"

  attr :target, :any,
    default: nil,
    doc: "phx-target for events (e.g., @myself for LiveComponents)"

  attr :grid_class, :string,
    default: "grid-cols-1 sm:grid-cols-2 md:grid-cols-4",
    doc: "Grid classes for filter layout"

  attr :class, :string, default: "", doc: "Additional CSS classes for the container"

  attr :palette_section, :string,
    default: "Filters",
    doc: "Section name shown in the Focus/Jump palette for inputs inside this panel"

  attr :paused, :boolean, default: false, doc: "Whether updates are paused"
  attr :pause_event, :string, default: nil, doc: "Event name for toggle pause"

  attr :refresh_event, :string,
    default: nil,
    doc: "Event name for refresh (renders icon-only refresh in collapsed view)"

  attr :loading, :boolean, default: false, doc: "Whether data is currently loading"

  attr :filter_errors, :map,
    default: %{},
    doc: "Validation errors map — disables the refresh button in collapsed view when non-empty"

  slot :inner_block, required: true, doc: "Filter input components"
  slot :action, doc: "Custom action buttons (shown next to clear button in expanded view only)"

  slot :collapsed_extra,
    doc:
      "Optional controls rendered on the right side of the collapsed bar (e.g. a compact time range select)."

  slot :footer_extra,
    doc:
      "Optional controls rendered below the filter grid, right-aligned (inside the form). Use for time range + date pickers."

  def reactive_filter_panel(assigns) do
    ~H"""
    <div
      data-palette-section={@palette_section}
      class={[
        "mb-6 bg-white dark:bg-gray-800 shadow-sm rounded-lg transition-all",
        if(@collapsed, do: "px-3 py-1.5", else: "p-4"),
        @class
      ]}
    >
      <%!-- Always-present palette toggle: label reflects current state so the palette
           always discovers the correct action regardless of scan timing. The visual
           buttons below are excluded from the palette to avoid duplicates. --%>
      <button
        type="button"
        phx-click={@toggle_event}
        phx-target={@target}
        data-palette-section="Actions"
        data-palette-action
        aria-label={
          if @collapsed,
            do: "Expand #{@item_type} filters",
            else: "Collapse #{@item_type} filters"
        }
        tabindex="-1"
        aria-hidden="true"
        class="absolute opacity-0 pointer-events-none w-0 h-0 overflow-hidden"
      >
        {if @collapsed, do: "Expand #{@item_type} filters", else: "Collapse #{@item_type} filters"}
      </button>

      <%!-- Collapsed view --%>
      <div :if={@collapsed} class="flex items-center gap-2">
        <%!-- Expand button: chevron + title + active count badge only --%>
        <button
          type="button"
          phx-click={@toggle_event}
          phx-target={@target}
          data-palette-expand-filters
          data-palette-section="Actions"
          class="flex items-center gap-1.5 flex-1 min-w-0 text-left cursor-pointer hover:bg-gray-50 dark:hover:bg-gray-700 rounded transition-colors p-1 -m-1"
          aria-label="Expand Filters"
        >
          <div class="flex-shrink-0 p-0.5 text-gray-500 dark:text-gray-400">
            <.icon name="hero-chevron-right" class="w-4 h-4" />
          </div>
          <h3 class="text-sm font-semibold text-gray-900 dark:text-white">
            Filters
          </h3>
          <span
            :if={@active_filter_count > 0}
            class="px-2 py-0.5 text-xs bg-blue-600 text-white rounded-full"
          >
            {@active_filter_count}
          </span>
        </button>
        <%!-- Optional collapsed controls (e.g. time range select) --%>
        <%= for extra <- @collapsed_extra do %>
          {render_slot(extra)}
        <% end %>
        <%!-- Item count (right side) --%>
        <span class="text-sm text-gray-500 dark:text-gray-400 whitespace-nowrap">
          <%= if @loading do %>
            Loading...
          <% else %>
            Showing {@displayed_count}<span :if={is_integer(@total_count) and @total_count > 0}> of {@total_count}</span> {@item_type}
          <% end %>
        </span>
        <%!-- Collapsed action buttons --%>
        <div data-palette-section="Actions" class="flex items-center gap-2">
          <%!-- Clear button --%>
          <button
            type="button"
            phx-click={@clear_event}
            phx-target={@target}
            disabled={@active_filter_count == 0}
            class={[
              "p-1.5 rounded transition-colors",
              if(@active_filter_count > 0,
                do:
                  "text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700",
                else: "text-gray-300 dark:text-gray-600 cursor-not-allowed"
              )
            ]}
            title="Clear all filters"
            aria-label="Clear Filters"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
          <%!-- Pause button in collapsed view --%>
          <button
            :if={@pause_event}
            type="button"
            phx-click={@pause_event}
            phx-target={@target}
            class={"p-1.5 rounded transition-colors " <> if(@paused, do: "text-amber-600 hover:text-amber-700 dark:text-amber-400 dark:hover:text-amber-300 hover:bg-amber-100 dark:hover:bg-amber-900/30", else: "text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700")}
            title={if @paused, do: "Resume", else: "Pause"}
            aria-label={if @paused, do: "Resume", else: "Pause"}
          >
            <%= if @paused do %>
              <.icon name="hero-play" class="w-4 h-4" />
            <% else %>
              <.icon name="hero-pause" class="w-4 h-4" />
            <% end %>
          </button>
          <%!-- Refresh button in collapsed view --%>
          <button
            :if={@refresh_event}
            type="button"
            phx-click={if(map_size(@filter_errors) == 0, do: @refresh_event)}
            phx-target={@target}
            disabled={map_size(@filter_errors) > 0}
            class={[
              "p-1.5 rounded transition-colors",
              if(map_size(@filter_errors) > 0,
                do: "text-gray-300 dark:text-gray-600 cursor-not-allowed",
                else:
                  "text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300 hover:bg-blue-100 dark:hover:bg-blue-900/30"
              ),
              @loading && "opacity-75"
            ]}
            title={
              if(map_size(@filter_errors) > 0, do: "Fix validation errors first", else: "Refresh")
            }
            aria-label="Refresh"
          >
            <.icon
              name="hero-arrow-path"
              class={"w-4 h-4" <> if(@loading, do: " animate-spin", else: "")}
            />
          </button>
          <%!-- Action buttons in collapsed view (skip when pause/refresh attrs are used to avoid duplicates) --%>
          <%= if is_nil(@pause_event) and is_nil(@refresh_event) do %>
            <%= for action <- @action do %>
              {render_slot(action)}
            <% end %>
          <% end %>
        </div>
      </div>

      <%!-- Expanded view --%>
      <button
        :if={!@collapsed}
        type="button"
        phx-click={@toggle_event}
        phx-target={@target}
        data-palette-section="Actions"
        class="flex items-center gap-1.5 mb-4 w-full text-left cursor-pointer hover:bg-gray-50 dark:hover:bg-gray-700 rounded transition-colors p-1 -m-1"
        aria-label="Collapse Filters"
      >
        <div class="flex-shrink-0 p-0.5 text-gray-500 dark:text-gray-400">
          <.icon name="hero-chevron-down" class="w-4 h-4" />
        </div>
        <p class="flex-1 text-sm text-gray-600 dark:text-gray-400">
          {@filter_description || "Filter #{@item_type}"}
        </p>
      </button>

      <.form
        :if={!@collapsed}
        for={@filter_form}
        phx-change={@filter_event}
        phx-target={@target}
        id={@id}
      >
        <div class={["grid gap-4 items-end", @grid_class]}>
          {render_slot(@inner_block)}
        </div>

        <div :if={@footer_extra != []} class="mt-3 flex justify-end gap-4 items-end">
          {render_slot(@footer_extra)}
        </div>

        <div class="mt-4 flex flex-wrap justify-between items-center gap-2">
          <div class="text-sm text-gray-600 dark:text-gray-400">
            <%= if @loading do %>
              Loading...
            <% else %>
              Showing {@displayed_count}<span :if={is_integer(@total_count) and @total_count > 0}> of {@total_count}</span> {@item_type}
            <% end %>
          </div>
          <div data-palette-section="Actions" class="flex items-center gap-2">
            <button
              type="button"
              phx-click={@clear_event}
              phx-target={@target}
              disabled={@active_filter_count == 0}
              aria-label="Clear Filters"
              class={[
                "h-[38px] px-4 text-sm rounded-md focus:outline-none focus:ring-2 focus:ring-gray-500 flex items-center",
                if(@active_filter_count > 0,
                  do: "bg-gray-600 text-white hover:bg-gray-700",
                  else:
                    "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-400 cursor-not-allowed"
                )
              ]}
            >
              <.icon name="hero-x-mark" class="w-4 h-4" />
              <span class="hidden sm:inline ml-1">Clear</span>
            </button>
            <%= for action <- @action do %>
              {render_slot(action)}
            <% end %>
          </div>
        </div>
      </.form>
    </div>
    """
  end
end

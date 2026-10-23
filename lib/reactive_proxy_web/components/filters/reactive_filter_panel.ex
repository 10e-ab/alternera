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
        "mb-6 bg-white dark:bg-gray-800 border border-gray-300 dark:border-gray-700 shadow-sm rounded-lg transition-all",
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
        aria-expanded={to_string(!@collapsed)}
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

      <%!-- Persistent chevron+label button. Single element across both states
           so the chevron rotates smoothly via CSS instead of icon-swapping.

           Collapsed, the bar wraps instead of squeezing: below `sm` the
           toggle and the actions share the first line and the extra controls
           and the count take a line of their own; from `sm` up it is one line
           in source order, wrapping only when it has to. --%>
      <div class={[
        "flex items-center gap-2",
        @collapsed && "flex-wrap gap-y-2",
        !@collapsed && "mb-4"
      ]}>
        <button
          type="button"
          phx-click={@toggle_event}
          phx-target={@target}
          data-palette-expand-filters={@collapsed}
          data-palette-exclude
          aria-expanded={to_string(!@collapsed)}
          data-palette-section="Actions"
          class={[
            "flex flex-1 items-center gap-1.5 text-left cursor-pointer hover:bg-gray-50 dark:hover:bg-gray-700 rounded transition-colors p-1 -m-1",
            if(@collapsed, do: "shrink-0", else: "min-w-0")
          ]}
          aria-label={if @collapsed, do: "Expand Filters", else: "Collapse Filters"}
        >
          <div class="flex-shrink-0 p-0.5 text-gray-500 dark:text-gray-300">
            <.icon
              name="hero-chevron-right"
              class={
                "w-4 h-4 transition-transform duration-150 " <>
                  if(@collapsed, do: "", else: "rotate-90")
              }
            />
          </div>
          <h3
            :if={@collapsed}
            class="text-sm font-semibold text-gray-900 dark:text-white whitespace-nowrap"
          >
            Filters
          </h3>
          <span
            :if={@collapsed && @active_filter_count > 0}
            class="px-2 py-0.5 text-xs bg-blue-600 text-white rounded-full"
          >
            {@active_filter_count}
          </span>
          <p :if={!@collapsed} class="flex-1 text-sm text-gray-600 dark:text-gray-300">
            {@filter_description || "Filter #{@item_type}"}
          </p>
        </button>
        <div
          :if={@collapsed}
          class="max-sm:order-last basis-full sm:basis-auto flex flex-wrap items-center gap-2 min-w-0"
        >
          <%!-- Optional collapsed controls (e.g. time range select) --%>
          {render_slot(@collapsed_extra)}
          <%!-- Item count --%>
          <span class="text-sm text-gray-500 dark:text-gray-300 whitespace-nowrap">
            <%!-- Keep the count text in place during reloads so the row doesn't shift. --%>
            <%= if @loading && (@displayed_count || 0) == 0 do %>
              Loading...
            <% else %>
              Showing {@displayed_count}<span :if={is_integer(@total_count) and @total_count > 0}> of {@total_count}</span> {@item_type}
            <% end %>
          </span>
        </div>
        <%!-- Collapsed action buttons. Pages pass their full-size action
             buttons (min-w-[90px], text hidden below `sm`); on a phone the
             icon-only buttons drop that minimum so they fit beside the toggle. --%>
        <div
          :if={@collapsed}
          data-palette-section="Actions"
          class="flex items-center gap-2 max-sm:[&_button]:min-w-0"
        >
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
                  "text-gray-500 hover:text-gray-700 dark:text-gray-300 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700",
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
            class={"p-1.5 rounded transition-colors " <> if(@paused, do: "text-amber-600 hover:text-amber-700 dark:text-amber-400 dark:hover:text-amber-300 hover:bg-amber-100 dark:hover:bg-amber-900/30", else: "text-gray-500 hover:text-gray-700 dark:text-gray-300 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700")}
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
            {render_slot(@action)}
          <% end %>
        </div>
      </div>

      <%!-- A plain <form>, not <.form>: without an action `form/1` renders only
           its attributes, fused into one dynamic that is re-sent whenever
           anything inside the form changes (every filter change, every
           keystroke in a text filter). --%>
      <form
        :if={!@collapsed}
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
          <div class="text-sm text-gray-600 dark:text-gray-300">
            <%= if @loading && (@displayed_count || 0) == 0 do %>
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
                "inline-flex items-center justify-center min-w-[90px] px-3 py-2 text-sm rounded-md whitespace-nowrap focus:outline-none focus:ring-2 focus:ring-gray-500",
                if(@active_filter_count > 0,
                  do: "bg-gray-600 text-white hover:bg-gray-700",
                  else:
                    "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-300 cursor-not-allowed"
                )
              ]}
            >
              <.icon name="hero-x-mark" class="w-4 h-4 sm:mr-1" />
              <span class="hidden sm:inline">Clear</span>
            </button>
            {render_slot(@action)}
          </div>
        </div>
      </form>
    </div>
    """
  end
end

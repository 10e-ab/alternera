defmodule ReactiveProxyWeb.Components.ReactiveExpandableTable do
  @moduledoc """
  Renders an expandable data table with consistent styling and row expansion support.

  This component extends `reactive_simple_table` with expandable rows. Clicking a row
  toggles an expanded details section below the main row content.
  """
  use Phoenix.Component

  import ReactiveProxyWeb.CoreComponents, only: [icon: 1]

  @doc """
  Renders an expandable data table.

  ## Examples

      <.reactive_expandable_table
        id="sessions-table"
        rows={@streams.sessions}
        empty_message="No sessions found"
        row_id={fn session -> session.id end}
      >
        <:col :let={session} label="URL">{session.url}</:col>
        <:col :let={session} label="Status">{session.status}</:col>
        <:expanded :let={session}>
          <div class="grid grid-cols-2 gap-4">
            <div>
              <span class="font-medium">Session ID:</span>
              <p>{session.session_id}</p>
            </div>
          </div>
        </:expanded>
      </.reactive_expandable_table>
  """
  attr :id, :string, required: true, doc: "unique identifier for the table"
  attr :rows, :list, required: true, doc: "list of data rows to display"
  attr :row_id, :any, required: true, doc: "function that returns a unique ID for each row"
  attr :empty_message, :string, default: "No items found", doc: "message when rows is empty"
  attr :class, :string, default: nil, doc: "additional CSS classes for the table container"
  attr :timezone, :string, default: "UTC", doc: "timezone for datetime columns"

  attr :sort_field, :atom,
    default: nil,
    doc: "currently sorted field (atom, e.g. :name or :inserted_at)"

  attr :sort_direction, :atom,
    default: :asc,
    values: [:asc, :desc],
    doc: "current sort direction"

  attr :sort_event, :string,
    default: nil,
    doc: "event name for sorting (receives phx-value-field and phx-value-direction)"

  attr :sort_target, :any, default: nil, doc: "phx-target for sort event (e.g., @myself)"

  attr :resizable, :boolean,
    default: true,
    doc: "whether columns can be resized by dragging"

  slot :col, required: true do
    attr :label, :string, required: true
    attr :class, :string, doc: "additional CSS classes for the column (th and td)"
    attr :type, :string, doc: "column type: nil (default) or 'datetime'"
    attr :field, :atom, doc: "field name for sorting and datetime columns"
    attr :sortable, :boolean, doc: "whether this column is sortable"
  end

  slot :expanded, required: true, doc: "content to show when row is expanded"

  def reactive_expandable_table(assigns) do
    ~H"""
    <div class={@class}>
      <div
        id={"resizable-table-#{@id}"}
        phx-hook={@resizable && "ResizableTable"}
        data-table-id={@id}
        class="bg-white dark:bg-gray-800 shadow-sm rounded-lg overflow-hidden"
      >
        <div class="overflow-x-auto">
          <div class="w-full min-w-0">
            <%!-- Header row --%>
            <div class="bg-gray-100 dark:bg-gray-700/90 border-b-2 border-gray-300 dark:border-gray-500 relative">
              <div class="flex items-center w-full">
                <div
                  :for={col <- @col}
                  data-col-id={slugify_col_id(col.label)}
                  class={[
                    "px-4 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider relative overflow-hidden",
                    col[:sortable] && @sort_event &&
                      "group cursor-pointer hover:bg-gray-200 dark:hover:bg-gray-600 select-none",
                    col_class(col[:class])
                  ]}
                  phx-click={col[:sortable] && @sort_event && @sort_event}
                  phx-target={col[:sortable] && @sort_event && @sort_target}
                  phx-value-field={col[:sortable] && @sort_event && col[:field]}
                  phx-value-direction={
                    col[:sortable] && @sort_event &&
                      toggle_sort_direction(@sort_field, @sort_direction, col[:field])
                  }
                >
                  <span class="inline-flex items-center gap-1 whitespace-nowrap">
                    {col.label}
                    <%= if col[:type] == "datetime" do %>
                      <span class="text-[10px] text-gray-400 normal-case">
                        ({get_timezone_abbreviation(@timezone)})
                      </span>
                    <% end %>
                    <%= if col[:sortable] && @sort_event do %>
                      <.sort_indicator
                        field={col[:field]}
                        sort_field={@sort_field}
                        sort_direction={@sort_direction}
                      />
                    <% end %>
                  </span>
                  <%= if @resizable do %>
                    <div
                      data-resize-handle={slugify_col_id(col.label)}
                      class="resize-handle absolute right-0 top-3 bottom-3 w-0.5 cursor-col-resize bg-gray-300/25 hover:bg-blue-500/60 hover:w-1 transition-all z-10"
                    >
                    </div>
                  <% end %>
                </div>
              </div>
              <%= if @resizable do %>
                <button
                  type="button"
                  class="reset-column-widths absolute right-0 top-0 bottom-0 flex items-center justify-center px-3 text-gray-400/70 hover:text-blue-500 bg-gray-100 dark:bg-gray-700/90 border-none cursor-pointer transition-colors z-20"
                  title="Reset column widths"
                >
                  <svg
                    xmlns="http://www.w3.org/2000/svg"
                    fill="none"
                    viewBox="0 0 24 24"
                    stroke-width="1.5"
                    stroke="currentColor"
                    class="w-3.5 h-3.5"
                  >
                    <path
                      stroke-linecap="round"
                      stroke-linejoin="round"
                      d="M9 4.5v15m6-15v15m-10.875 0h15.75c.621 0 1.125-.504 1.125-1.125V5.625c0-.621-.504-1.125-1.125-1.125H4.125C3.504 4.5 3 5.004 3 5.625v12.75c0 .621.504 1.125 1.125 1.125Z"
                    />
                  </svg>
                </button>
              <% end %>
            </div>
            <%!-- Body rows with expansion support --%>
            <% is_stream = is_struct(@rows, Phoenix.LiveView.LiveStream) %>
            <div
              id={@id}
              phx-update={is_stream && "stream"}
              phx-hook="RowExpander"
              class="divide-y divide-gray-200 bg-white dark:divide-gray-800 dark:bg-gray-800"
            >
              <%!-- Empty state --%>
              <%= if is_stream do %>
                <div
                  id={"#{@id}-empty"}
                  class="hidden only:block px-4 py-12 text-center text-sm text-gray-500 dark:text-gray-400"
                >
                  {@empty_message}
                </div>
              <% end %>
              <%= if !is_stream && @rows == [] do %>
                <div class="px-4 py-12 text-center text-sm text-gray-500 dark:text-gray-400">
                  {@empty_message}
                </div>
              <% else %>
                <%= for row_entry <- @rows do %>
                  <% {dom_id, row} = if is_stream, do: row_entry, else: {nil, row_entry} %>
                  <% row_unique_id = @row_id.(row) %>
                  <div
                    id={dom_id || "row-#{row_unique_id}"}
                    data-row-id={row_unique_id}
                    class="group transition-all duration-150 hover:bg-gray-50 dark:hover:bg-gray-700/50 border-l-2 border-transparent hover:border-gray-300 dark:hover:border-gray-600"
                  >
                    <%!-- Main row content - clickable to expand --%>
                    <div class="main-row-content flex items-center w-full cursor-pointer">
                      <div
                        :for={col <- @col}
                        data-col-id={slugify_col_id(col.label)}
                        class={[
                          "px-4 py-4 text-sm text-gray-900 dark:text-gray-100 overflow-hidden",
                          col_class(col[:class])
                        ]}
                      >
                        <%= if col[:type] == "datetime" && col[:field] do %>
                          {format_table_datetime(Map.get(row, col[:field]), @timezone)}
                        <% else %>
                          {render_slot(col, row)}
                        <% end %>
                      </div>
                    </div>
                    <%!-- Expanded details section - initially hidden --%>
                    <div
                      class="row-details bg-gray-50 dark:bg-gray-800 px-6 py-4 border-t border-gray-200 dark:border-gray-700"
                      style="display: none;"
                    >
                      <div class="flex justify-end mb-2">
                        <button
                          type="button"
                          class="collapse-btn text-gray-400 hover:text-gray-600 dark:hover:text-gray-200"
                          title="Collapse"
                        >
                          <.icon name="hero-chevron-up" class="w-5 h-5" />
                        </button>
                      </div>
                      {render_slot(@expanded, row)}
                    </div>
                  </div>
                <% end %>
              <% end %>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # Helper to convert column class to flex-compatible classes
  # Only treat explicit width classes (w-XX) as fixed, not min-w or max-w
  defp col_class(nil), do: "flex-1 min-w-0"

  defp col_class(class) when is_binary(class) do
    # Match explicit width classes like "w-36", "w-48", "w-[200px]" but NOT "min-w-" or "max-w-"
    has_fixed_width = Regex.match?(~r/(?<![a-z-])w-/, class)

    if has_fixed_width do
      if String.contains?(class, "flex-shrink-0") do
        class
      else
        "#{class} flex-shrink-0"
      end
    else
      "#{class} flex-1 min-w-0"
    end
  end

  # Convert column label to a valid CSS/HTML ID
  defp slugify_col_id(label) when is_binary(label) do
    label
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  # Sort indicator component for table headers
  defp sort_indicator(assigns) do
    ~H"""
    <span class="inline-flex items-center">
      <%= if @field == @sort_field do %>
        <%= if @sort_direction == :asc do %>
          <.icon
            name="hero-chevron-up"
            class="size-4 text-blue-600 dark:text-blue-400 group-hover:text-blue-700 dark:group-hover:text-blue-300"
          />
        <% else %>
          <.icon
            name="hero-chevron-down"
            class="size-4 text-blue-600 dark:text-blue-400 group-hover:text-blue-700 dark:group-hover:text-blue-300"
          />
        <% end %>
      <% else %>
        <.icon
          name="hero-chevron-up-down"
          class="size-4 text-gray-400 group-hover:text-gray-600 dark:group-hover:text-gray-300"
        />
      <% end %>
    </span>
    """
  end

  # Helper to toggle sort direction
  defp toggle_sort_direction(current_field, current_direction, clicked_field) do
    if current_field == clicked_field do
      if current_direction == :asc, do: "desc", else: "asc"
    else
      "asc"
    end
  end

  defp get_timezone_abbreviation(timezone) do
    case DateTime.now(timezone) do
      {:ok, datetime} ->
        Calendar.strftime(datetime, "%Z")

      {:error, _} ->
        timezone
        |> String.split("/")
        |> List.last()
        |> String.replace("_", " ")
    end
  end

  defp format_table_datetime(nil, _timezone), do: "-"

  defp format_table_datetime(datetime, timezone) do
    case DateTime.shift_zone(datetime, timezone) do
      {:ok, local_time} ->
        Calendar.strftime(local_time, "%b %d, %Y %H:%M:%S")

      {:error, _} ->
        Calendar.strftime(datetime, "%b %d, %Y %H:%M:%S")
    end
  end
end

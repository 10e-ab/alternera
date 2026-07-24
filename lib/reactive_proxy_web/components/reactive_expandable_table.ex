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

  Supports two expansion modes:
  - **Client-side** (default): Uses JS hook, no server round-trips
  - **Server-side**: When `expanded_ids` is provided, expansion state is managed by the server

  ## Examples

  ### Client-side expansion (default)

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

  ### Server-side expansion

      # In your LiveView/LiveComponent:
      def mount(socket) do
        {:ok, assign(socket, expanded_ids: MapSet.new())}
      end

      def handle_event("toggle_expand", %{"id" => id}, socket) do
        expanded = socket.assigns.expanded_ids
        expanded = if MapSet.member?(expanded, id),
          do: MapSet.delete(expanded, id),
          else: MapSet.put(expanded, id)
        {:noreply, assign(socket, expanded_ids: expanded)}
      end

      # In your template:
      <.reactive_expandable_table
        id="rules-table"
        rows={@streams.rules}
        row_id={fn rule -> rule.id end}
        expanded_ids={@expanded_ids}
        expand_event="toggle_expand"
        expand_target={@myself}
      >
        ...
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

  attr :sort_restricted, :boolean,
    default: false,
    doc:
      "when true, only columns listed in :unrestricted_sort_fields are sortable (large result set)"

  attr :unrestricted_sort_fields, :list,
    default: [:id],
    doc: "fields that remain sortable when :sort_restricted is true (typically indexed columns)"

  attr :resizable, :boolean,
    default: true,
    doc: "whether columns can be resized by dragging"

  attr :expanded_ids, :any,
    default: nil,
    doc:
      "MapSet of expanded row IDs for server-side expansion tracking. When provided, expansion is server-controlled."

  attr :expand_event, :string,
    default: nil,
    doc:
      "event name for toggling row expansion (receives phx-value-id). Required when using expanded_ids."

  attr :expand_target, :any,
    default: nil,
    doc: "phx-target for expand event (e.g., @myself)"

  attr :expanded_title, :string,
    default: nil,
    doc: "optional title to show in the expanded section header (e.g., 'Rule Execution Details')"

  attr :row_label, :any,
    default: nil,
    doc: "function that takes a row and returns a label string used in the Focus/Jump to palette"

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
        data-palette-table
        class="bg-white dark:bg-gray-800 border border-gray-300 dark:border-gray-700 shadow-sm rounded-lg overflow-hidden"
      >
        <div class="overflow-x-auto">
          <div class="w-full min-w-0">
            <%!-- Header row --%>
            <div class="bg-gray-100 dark:bg-gray-700/90 border-b-2 border-gray-300 dark:border-gray-500 relative">
              <div class={["flex items-center w-full", @resizable && "pr-6"]}>
                <%!-- A column is effectively sortable when it's marked sortable AND not blocked by sort_restricted --%>
                <% col_states =
                  Enum.map(@col, fn col ->
                    effectively_sortable =
                      col[:sortable] && @sort_event &&
                        (!@sort_restricted || col[:field] in @unrestricted_sort_fields)

                    disabled =
                      col[:sortable] && @sort_event && @sort_restricted &&
                        col[:field] not in @unrestricted_sort_fields

                    {col, effectively_sortable, disabled}
                  end) %>
                <div
                  :for={{col, effectively_sortable, disabled} <- col_states}
                  data-col-id={slugify_col_id(col.label)}
                  class={[
                    "px-4 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider relative overflow-hidden",
                    effectively_sortable &&
                      "group cursor-pointer hover:bg-gray-200 dark:hover:bg-gray-600 select-none",
                    disabled && "cursor-not-allowed",
                    col_class(col[:class])
                  ]}
                  phx-click={effectively_sortable && @sort_event}
                  phx-target={effectively_sortable && @sort_target}
                  phx-value-field={effectively_sortable && col[:field]}
                  phx-value-direction={
                    effectively_sortable &&
                      toggle_sort_direction(@sort_field, @sort_direction, col[:field])
                  }
                  title={
                    if(disabled,
                      do: "Sort disabled for large result sets. Narrow your filters or time range.",
                      else: nil
                    )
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
                        disabled={disabled}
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
                  data-palette-section="Actions"
                  aria-label="Reset column widths"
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
            <% server_side_expansion = @expanded_ids != nil %>
            <div
              id={@id}
              phx-update={is_stream && "stream"}
              phx-hook={!server_side_expansion && "RowExpander"}
              class="divide-y divide-white bg-white dark:divide-gray-800 dark:bg-gray-800"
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
                  <% row_unique_id = to_string(@row_id.(row)) %>
                  <% is_expanded =
                    server_side_expansion && row_expanded?(@expanded_ids, row_unique_id) %>
                  <div
                    id={dom_id || "row-#{row_unique_id}"}
                    data-row-id={row_unique_id}
                    data-expanded={is_expanded && "true"}
                    class={[
                      "group transition-all duration-150 border-l-2",
                      is_expanded && "row-expanded",
                      if(is_expanded,
                        do: "bg-gray-50 dark:bg-gray-700 border-gray-300 dark:border-gray-600",
                        else:
                          "hover:bg-gray-50 dark:hover:bg-gray-700/50 border-transparent hover:border-gray-300 dark:hover:border-gray-600"
                      )
                    ]}
                  >
                    <%!-- Main row content (click to expand/collapse). Only
                         row-expanded is toggled client-side; the CSS
                         transition-transform handles the initial 0°→90°
                         rotation smoothly. row-expand-queued (spinner) is
                         added by the server via push_event if the row is
                         pending. rp:before-toggle runs first so that a
                         mid-spin collapse commits the animation state to
                         inline style and cancels the spinner cleanly
                         before row-expanded is removed. --%>
                    <div
                      phx-click={
                        server_side_expansion &&
                          Phoenix.LiveView.JS.dispatch("rp:before-toggle",
                            to: "##{dom_id || "row-#{row_unique_id}"}"
                          )
                          |> Phoenix.LiveView.JS.toggle_class("row-expanded",
                            to: "##{dom_id || "row-#{row_unique_id}"}"
                          )
                          |> Phoenix.LiveView.JS.push(@expand_event,
                            target: @expand_target,
                            value: %{id: row_unique_id}
                          )
                      }
                      data-expand-label={@row_label && @row_label.(row)}
                      class={[
                        "main-row-content flex items-center w-full relative cursor-pointer",
                        @resizable && "pr-6"
                      ]}
                    >
                      <%!-- Expand/collapse chevron. Single persistent element
                           that rotates smoothly via CSS. For server-side
                           expansion the rotation is driven by is_expanded;
                           for client-side it's driven by the .row-expanded
                           class toggled by the RowExpander hook. --%>
                      <div class="expand-chevron-slot flex-shrink-0 pl-2 -mr-2 flex items-center">
                        <.icon
                          name="hero-chevron-right"
                          class="expand-chevron w-3.5 h-3.5 text-gray-400 transition-transform duration-150"
                        />
                      </div>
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
                    <%!-- Expanded details section --%>
                    <div
                      class="row-details bg-white dark:bg-gray-800 px-6 py-4 border-t border-gray-200 dark:border-gray-700"
                      style={
                        if(server_side_expansion,
                          do: if(is_expanded, do: "display: block;", else: "display: none;"),
                          else: "display: none;"
                        )
                      }
                    >
                      <div class="flex items-center mb-4">
                        <button
                          type="button"
                          class="collapse-btn flex items-center px-3 py-1.5 text-xs text-gray-600 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-300 hover:bg-gray-100 dark:hover:bg-gray-600 rounded-md border border-gray-300 dark:border-gray-600 hover:border-gray-400 dark:hover:border-gray-500 transition-all duration-150 mr-3"
                          title="Collapse details"
                          phx-click={server_side_expansion && @expand_event}
                          phx-target={server_side_expansion && @expand_target}
                          phx-value-id={server_side_expansion && row_unique_id}
                        >
                          <.icon name="hero-chevron-up" class="w-3.5 h-3.5 mr-1" />
                          <span class="hidden sm:inline">Collapse</span>
                        </button>
                        <h3
                          :if={@expanded_title}
                          class="text-sm font-semibold text-gray-800 dark:text-gray-200"
                        >
                          {@expanded_title}
                        </h3>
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
      has_flex = Regex.match?(~r/(?<![a-z-])flex-/, class)
      if has_flex, do: class, else: "#{class} flex-1 min-w-0"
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
    assigns = assign_new(assigns, :disabled, fn -> false end)

    ~H"""
    <span class="inline-flex items-center">
      <%= if @disabled do %>
        <.icon
          name="hero-lock-closed"
          class="size-3.5 text-gray-300 dark:text-gray-600"
        />
      <% else %>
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
    dt =
      case DateTime.shift_zone(datetime, timezone) do
        {:ok, local_time} -> local_time
        {:error, _} -> datetime
      end

    base = Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S")

    case dt.microsecond do
      {_, 0} -> base
      {us, _} -> "#{base}.#{String.pad_leading(to_string(us), 6, "0")}"
    end
  end

  # Check if a row is expanded (supports MapSet, list, or any Enumerable)
  defp row_expanded?(%MapSet{} = expanded_ids, row_id), do: MapSet.member?(expanded_ids, row_id)
  defp row_expanded?(expanded_ids, row_id) when is_list(expanded_ids), do: row_id in expanded_ids
  defp row_expanded?(expanded_ids, row_id), do: Enum.member?(expanded_ids, row_id)
end

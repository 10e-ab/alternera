defmodule AlterneraWeb.Components.AlterneraExpandableTable do
  @moduledoc """
  Renders an expandable data table with consistent styling and row expansion support.

  This component extends `alternera_simple_table` with expandable rows. Clicking a row
  toggles an expanded details section below the main row content.
  """
  use Phoenix.Component

  import AlterneraWeb.CoreComponents, only: [icon: 1]
  import AlterneraWeb.Components.ZoneSuffix, only: [zone_suffix: 1]

  @doc """
  Renders an expandable data table.

  Supports two expansion modes:
  - **Client-side** (default): Uses JS hook, no server round-trips
  - **Server-side**: When `expanded_ids` is provided, expansion state is managed by the server

  ## Examples

  ### Client-side expansion (default)

      <.alternera_expandable_table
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
      </.alternera_expandable_table>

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
      <.alternera_expandable_table
        id="pipelines-table"
        rows={@streams.pipelines}
        row_id={fn pipeline -> pipeline.id end}
        expanded_ids={@expanded_ids}
        expand_event="toggle_expand"
        expand_target={@myself}
      >
        ...
      </.alternera_expandable_table>
  """
  attr :id, :string, required: true, doc: "unique identifier for the table"
  attr :rows, :list, required: true, doc: "list of data rows to display"
  attr :row_id, :any, required: true, doc: "function that returns a unique ID for each row"
  attr :empty_message, :string, default: "No items found", doc: "message when rows is empty"
  attr :class, :string, default: nil, doc: "additional CSS classes for the table container"
  attr :timezone, :string, default: "UTC", doc: "timezone for datetime columns"

  attr :min_width, :string,
    default: nil,
    doc:
      "Tailwind min-width class (e.g. \"min-w-[64rem]\") the rows may not shrink below: past it " <>
        "the table scrolls sideways. For a table whose fixed columns can fill it"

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
      "when true, only columns listed in :unrestricted_sort_fields are sortable (the result set is too large, or its size is not known)"

  attr :unrestricted_sort_fields, :list,
    default: [:id],
    doc: "fields that remain sortable when :sort_restricted is true (typically indexed columns)"

  attr :resizable, :boolean,
    default: true,
    doc: "whether columns can be resized by dragging"

  attr :layout, :string,
    default: nil,
    doc: """
    A table layout as JSON, `{"columns": [{"key", "width", "display"}],
    "hidden": [key], "fit": "window" | "scroll", "fill": key | null}`: the
    columns that show, in order, with their widths (null: natural) and the
    CSS display each one is forced to, the keys of those that do not, how
    they meet a narrow window, and the column that fills the rest. Keys are
    the columns' `data-col-id`s. The LayoutTable hook turns it into CSS
    (`order`, `display`, widths), so a change re-sends only this attribute
    and none of the streamed rows. nil keeps the columns as written, with
    the widths the browser remembers, fitted to the window. Read only with
    `widths_event`.
    """

  attr :widths_event, :string,
    default: nil,
    doc: """
    Event pushed with `%{"widths" => %{key => px}}` after a resize, an
    auto-fit or a reset, and once on mount. Setting it swaps the
    ResizableTable hook for LayoutTable, which also reads `layout` and fits
    the widths to the window (the Search page). With a `layout` the widths
    are the server's to keep; without one the browser keeps them.
    """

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

  attr :chevron, :boolean,
    default: true,
    doc:
      "false drops the expand chevron, for a table whose row click opens the row elsewhere (the Workbench) rather than expanding it; the row keeps a screen-reader-only button for the keyboard"

  attr :expanded_title, :string,
    default: nil,
    doc:
      "optional title to show in the expanded section header (e.g., 'Pipeline Execution Details')"

  attr :row_muted, :any,
    default: nil,
    doc:
      "function that takes a row and returns true when its record is switched off: the row's cells are dimmed (`data-muted`), all but an On column"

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

  slot :row_action,
    doc:
      "one icon button per row (an Edit pencil) in the row's right-hand gutter, under the " <>
        "header's Reset column widths button; give it `data-no-expand` so a click on it " <>
        "does not also expand the row" do
    attr :wide, :boolean, doc: "room for a short word (Open) instead of an icon"
  end

  def alternera_expandable_table(assigns) do
    # Derived values are computed HERE, not as `<% x = ... %>` inside the
    # template. HEEx cannot change-track a dynamic that reads a template-local
    # variable, so every one of them was re-sent on every render — including
    # constants like phx-update="stream" and the entire header row, on each of
    # the two diffs every arriving exchange produces.
    #
    # `assign/3` alone does not make them cheap, though. A function component
    # gets a fresh assigns map on every invocation, so `assign/3` never finds
    # the key and always marks it changed. The header gets away with it because
    # its `:for` diffs entry by entry and equal entries send nothing; plain
    # attributes have no such second chance.
    #
    # `is_stream` is therefore put in untracked: whether `rows` is a stream is
    # fixed by the call site's code, so after the first render (where
    # `__changed__` is nil and everything renders) there is nothing to re-send.
    # A tracked `assign` put phx-update="stream" into every row diff.
    # `server_side_expansion` stays tracked — it is read inside the stream's
    # rows, where change tracking is off anyway — and the container's phx-hook
    # reads `@expanded_ids` directly, which only moves on an expand.
    assigns =
      assigns
      |> Map.put(:is_stream, is_struct(assigns.rows, Phoenix.LiveView.LiveStream))
      |> assign(:server_side_expansion, assigns.expanded_ids != nil)
      |> assign(:col_states, header_col_states(assigns))

    ~H"""
    <div class={@class}>
      <div
        id={"resizable-table-#{@id}"}
        phx-hook={@resizable && if(@widths_event, do: "LayoutTable", else: "ResizableTable")}
        data-table-id={@id}
        data-layout={@resizable && @layout}
        data-widths-event={@resizable && @widths_event}
        data-palette-table
        class={[
          "alternera-card overflow-hidden",
          @widths_event && "alternera-layout-table"
        ]}
      >
        <div class="overflow-x-auto">
          <%!-- alternera-table-inner and alternera-table-head are the LayoutTable hook's:
               it widens the inner box past the window when the columns do
               not fit, and measures the header cells. --%>
          <div class={["alternera-table-inner w-full", @min_width || "min-w-0"]}>
            <%!-- Header row --%>
            <div class="bg-gray-100 dark:bg-gray-700/90 border-b-2 border-gray-300 dark:border-gray-500 relative">
              <div class={["alternera-table-head flex items-center w-full", gutter_class(assigns)]}>
                <%!-- The rows start with the expand chevron; the same box
                     here puts each header over its column (the LayoutTable
                     hook also measures it). --%>
                <div
                  :if={@chevron}
                  class="alternera-head-chevron-spacer flex-shrink-0 pl-2 -mr-2"
                  aria-hidden="true"
                >
                  <span class="block w-3.5"></span>
                </div>
                <div
                  :for={col <- @col_states}
                  data-col-id={col.id}
                  class={[
                    "px-4 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider relative overflow-hidden",
                    col.effectively_sortable &&
                      "group cursor-pointer hover:bg-gray-200 dark:hover:bg-gray-600 select-none",
                    col.disabled && "cursor-not-allowed",
                    col.class
                  ]}
                  phx-click={col.effectively_sortable && @sort_event}
                  role={col.effectively_sortable && "button"}
                  tabindex={col.effectively_sortable && "0"}
                  phx-keydown={col.effectively_sortable && @sort_event}
                  phx-key={col.effectively_sortable && "Enter"}
                  phx-target={col.effectively_sortable && @sort_target}
                  phx-value-field={col.effectively_sortable && col.field}
                  phx-value-direction={col.direction}
                  title={
                    if(col.disabled,
                      do:
                        "Column sorting is off: the result set is too large, or its size is not known yet. Narrow the time range or filters, or raise the tenant's Search Sort Limit (Settings → Monitor & Search).",
                      else: nil
                    )
                  }
                >
                  <%!-- A column fitted to the window can be narrower than its
                       label (the LayoutTable hook's LABEL_CAP): the label
                       ends in an ellipsis, keeping five characters before
                       the zone and sort arrow are clipped instead, and its
                       title names it (the cell's title is the reason sorting
                       is off). --%>
                  <span class="inline-flex max-w-full items-center gap-1 whitespace-nowrap">
                    <span data-col-label class="truncate min-w-[5ch]" title={col.label}>{col.label}</span>
                    <%= if col.datetime? do %>
                      <.zone_suffix timezone={@timezone} />
                    <% end %>
                    <%= if col.sortable? do %>
                      <.sort_indicator
                        field={col.field}
                        sort_field={@sort_field}
                        sort_direction={@sort_direction}
                        disabled={col.disabled}
                      />
                    <% end %>
                  </span>
                  <%= if @resizable do %>
                    <div
                      data-resize-handle={col.id}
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
            <%!-- Server-side expansion pushes the event with a plain
                 `phx-click` + `phx-value-id`; the chevron animation and the
                 row-expanded class are done client-side by ServerRowExpander,
                 delegated from this container. Rows used to carry all three
                 steps as a serialised JS command, which spelled the row's DOM
                 id out twice inside ~490 bytes of HTML-escaped JSON — on every
                 row, and the stream inserts twice per exchange. --%>
            <div
              id={@id}
              phx-update={@is_stream && "stream"}
              phx-hook={if @expanded_ids != nil, do: "ServerRowExpander", else: "RowExpander"}
              class="divide-y divide-white bg-white dark:divide-gray-800 dark:bg-gray-800"
            >
              <%= if !@is_stream && @rows == [] do %>
                <div class="px-4 py-12 text-center text-sm text-gray-500 dark:text-gray-300">
                  {@empty_message}
                </div>
              <% else %>
                <%= for row_entry <- @rows do %>
                  <% {dom_id, row} = if @is_stream, do: row_entry, else: {nil, row_entry} %>
                  <% row_unique_id = to_string(@row_id.(row)) %>
                  <% is_expanded =
                    @server_side_expansion && row_expanded?(@expanded_ids, row_unique_id) %>
                  <%!-- The transition, the border and both colour states live
                       in .alternera-row in app.css. As Tailwind utilities they were
                       112 bytes of identical text on every row of every
                       diff. --%>
                  <div
                    id={dom_id || "row-#{row_unique_id}"}
                    data-row-id={row_unique_id}
                    data-expanded={is_expanded && "true"}
                    data-muted={@row_muted && @row_muted.(row) && "true"}
                    class={["alternera-row group", is_expanded && "row-expanded"]}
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
                      phx-click={@server_side_expansion && @expand_event}
                      phx-target={@server_side_expansion && @expand_target}
                      phx-value-id={@server_side_expansion && row_unique_id}
                      data-expand-label={@row_label && @row_label.(row)}
                      class={[
                        "main-row-content flex items-center w-full relative cursor-pointer",
                        gutter_class(assigns)
                      ]}
                    >
                      <%!-- Expand/collapse chevron. Single persistent element
                           that rotates smoothly via CSS. For server-side
                           expansion the rotation is driven by is_expanded;
                           for client-side it's driven by the .row-expanded
                           class toggled by the RowExpander hook.

                           The slot is a button so the row can be expanded from
                           the keyboard: the row itself is a mouse-only div. Its
                           click bubbles to .main-row-content, so the phx-click
                           above and both hooks handle it as a click on the row.
                           aria-expanded is the only per-row dynamic it adds; the
                           hooks flip it client-side when they toggle the row,
                           and name it after the row when it takes focus. The
                           palette offers the row itself, hence
                           data-palette-exclude. --%>
                      <button
                        :if={@chevron}
                        type="button"
                        aria-expanded={to_string(is_expanded)}
                        data-palette-exclude
                        class="expand-chevron-slot alternera-icon-btn flex-shrink-0 py-0 pl-2 pr-0 -mr-2"
                      >
                        <%!-- Written out rather than <.icon>, which builds
                             class={[@name, @class]} at runtime. That makes it a
                             dynamic, and with change tracking off inside a
                             stream this identical string was re-sent for every
                             row of every table in the app. As a literal it is a
                             template static, shared across the whole diff. --%>
                        <span
                          class="hero-chevron-right expand-chevron w-3.5 h-3.5 text-gray-400 transition-transform duration-150"
                          aria-hidden="true"
                        />
                        <span class="sr-only">Details</span>
                      </button>
                      <%!-- Without the chevron the row still opens from the
                           keyboard: the same button, seen only by a screen
                           reader and when it takes focus. --%>
                      <button
                        :if={!@chevron}
                        type="button"
                        data-palette-exclude
                        class="sr-only focus:not-sr-only focus:px-2 text-xs"
                      >
                        Open
                      </button>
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
                      <%!-- The row's action, centred under the header's Reset
                           column widths button (px-3 around a 14px icon). --%>
                      <div
                        :if={@row_action != []}
                        class={[
                          "absolute right-0 inset-y-0 flex items-center justify-center",
                          action_width(@row_action)
                        ]}
                      >
                        {render_slot(@row_action, row)}
                      </div>
                    </div>
                    <%!-- Expanded details section. A collapsed row carries no
                         details at all under server-side expansion: the slot is
                         rendered by the same round trip that expands the row,
                         which already restreams it. It used to be rendered for
                         every row and merely hidden with display:none — on the
                         tests table that was 69% of each row's diff, and
                         streams turn change tracking off, so every restream
                         paid it again for every row. Client-side expansion has
                         no round trip, so there the content still has to be in
                         the DOM before the click. --%>
                    <div
                      :if={!@server_side_expansion or is_expanded}
                      class="row-details bg-white dark:bg-gray-800 px-6 py-4 border-t border-gray-200 dark:border-gray-700"
                      style={!@server_side_expansion && "display: none;"}
                    >
                      <div :if={@expanded_title} class="flex items-center mb-4">
                        <h2 class="text-sm font-semibold text-gray-800 dark:text-gray-200">
                          {@expanded_title}
                        </h2>
                      </div>
                      {render_slot(@expanded, row)}
                    </div>
                  </div>
                <% end %>
              <% end %>
            </div>
            <%!-- The stream's empty state, after the container rather than in
                 it: the client counts a positive `at:` and `limit:` over
                 every child of a stream container, so a div inside it made a
                 full page keep one row fewer and was eventually removed by
                 the limit. `.alternera-stream-empty` in app.css shows it while the
                 container has no rows. --%>
            <div
              :if={@is_stream}
              id={"#{@id}-empty"}
              class="alternera-stream-empty px-4 py-12 text-center text-sm text-gray-500 dark:text-gray-300"
            >
              {@empty_message}
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # The right-hand gutter the header and every row keep clear: the Reset
  # column widths button's width when a row action sits under it, else room
  # for the button's overlap alone.
  defp gutter_class(%{row_action: [%{wide: true} | _]}), do: "pr-[4.75rem]"
  defp gutter_class(%{row_action: [_ | _]}), do: "pr-10"
  defp gutter_class(%{resizable: true}), do: "pr-6"
  defp gutter_class(_assigns), do: nil

  defp action_width([%{wide: true} | _]), do: "w-[4.5rem]"
  defp action_width(_row_action), do: "w-[38px]"

  # Helper to convert column class to flex-compatible classes
  # Only treat explicit width classes (w-XX) as fixed, not min-w or max-w
  # Flattens each `:col` slot into a plain map of primitives for the header row.
  # The slot entry itself must not reach the comprehension's bindings: it carries
  # an `inner_block` closure, and two closures built on different renders never
  # compare equal, so the header would re-diff even with change tracking on.
  # A column is effectively sortable when it's marked sortable AND not blocked
  # by sort_restricted.
  defp header_col_states(assigns) do
    %{
      col: cols,
      sort_event: sort_event,
      sort_field: sort_field,
      sort_direction: sort_direction,
      sort_restricted: sort_restricted,
      unrestricted_sort_fields: unrestricted_sort_fields
    } = assigns

    Enum.map(cols, fn col ->
      effectively_sortable =
        col[:sortable] && sort_event &&
          (!sort_restricted || col[:field] in unrestricted_sort_fields)

      disabled =
        col[:sortable] && sort_event && sort_restricted &&
          col[:field] not in unrestricted_sort_fields

      %{
        id: slugify_col_id(col.label),
        label: col.label,
        class: col_class(col[:class]),
        datetime?: col[:type] == "datetime",
        field: col[:field],
        sortable?: !!(col[:sortable] && sort_event),
        effectively_sortable: !!effectively_sortable,
        disabled: !!disabled,
        direction:
          effectively_sortable && toggle_sort_direction(sort_field, sort_direction, col[:field])
      }
    end)
  end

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

  # Sort indicator component for table headers. A column that cannot be
  # sorted right now keeps the sortable column's chevrons, dimmed and without
  # the hover colour: the same control, switched off. (A padlock here read as
  # a feature the licence withholds.)
  defp sort_indicator(assigns) do
    assigns = assign_new(assigns, :disabled, fn -> false end)

    ~H"""
    <span class="inline-flex items-center">
      <%= if @disabled do %>
        <.icon
          name="hero-chevron-up-down"
          class="size-4 text-gray-300 dark:text-gray-600"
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

  @doc """
  A `type="datetime"` cell's text, for naming the same row elsewhere: the
  command palette calls a table row "Expand: <first cell>", and a tree showing
  that row names its toggle the same way.
  """
  def datetime_cell_text(datetime, timezone), do: format_table_datetime(datetime, timezone)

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

defmodule ReactiveProxyWeb.ReactiveCoreComponents do
  @moduledoc """
  Custom reactive UI components for ReactiveProxy.

  These components provide consistent, reusable UI patterns across the application
  including modals, forms, tables, badges, and pagination.

  All components follow the `reactive_*` naming convention and are designed to work
  together with Tailwind CSS and dark mode support.
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS

  # Import icon from CoreComponents for use in these components
  import ReactiveProxyWeb.CoreComponents, only: [icon: 1]

  @doc """
  Renders a modal dialog with backdrop.

  ## Examples

      <.reactive_modal :if={@show_modal} id="add-user" title="Add User" on_cancel="hide_modal">
        <:body>
          <.form for={@form} phx-submit="save">
            <.input field={@form[:email]} type="email" label="Email" />
          </.form>
        </:body>
        <:actions>
          <button type="submit" class="btn btn-primary">Save</button>
          <button type="button" phx-click="hide_modal" class="btn">Cancel</button>
        </:actions>
      </.reactive_modal>
  """
  attr :id, :string, required: true, doc: "unique identifier for the modal"
  attr :title, :string, required: true, doc: "modal title text"
  attr :on_cancel, :string, default: nil, doc: "phx-click event name for cancel/backdrop click"
  attr :on_cancel_target, :any, default: nil, doc: "phx-target for cancel event (e.g., @myself)"
  attr :show, :boolean, default: true, doc: "whether to show the modal"

  attr :size, :string,
    default: "md",
    doc: "modal size: sm, md, lg, xl, 2xl, full"

  slot :body, required: true, doc: "modal body content"
  slot :actions, doc: "modal action buttons (footer)"

  def reactive_modal(assigns) do
    size_class =
      case assigns.size do
        "sm" -> "sm:max-w-sm"
        "md" -> "sm:max-w-lg"
        "lg" -> "sm:max-w-xl"
        "xl" -> "sm:max-w-2xl"
        "2xl" -> "sm:max-w-4xl"
        "full" -> "sm:max-w-[98%] max-w-[2000px]"
        _ -> "sm:max-w-lg"
      end

    assigns = assign(assigns, :size_class, size_class)

    ~H"""
    <div
      :if={@show}
      id={@id}
      class="relative z-50"
      aria-labelledby={"#{@id}-title"}
      role="dialog"
      aria-modal="true"
      phx-window-keydown={@on_cancel}
      phx-key="escape"
      phx-target={@on_cancel_target}
    >
      <%!-- Background backdrop --%>
      <div
        class="fixed inset-0 bg-gray-500 bg-opacity-75 transition-opacity"
        phx-click={@on_cancel}
        phx-target={@on_cancel_target}
      >
      </div>

      <div class="fixed inset-0 z-10 overflow-y-auto">
        <div class="flex min-h-full items-end justify-center p-4 text-center sm:items-center sm:p-0">
          <%!-- Modal panel --%>
          <div class={[
            "relative transform overflow-hidden rounded-lg bg-white dark:bg-gray-800 text-left shadow-xl transition-all sm:my-8 sm:w-full",
            @size_class
          ]}>
            <div class="bg-white dark:bg-gray-800 px-4 pb-4 pt-5 sm:p-6 sm:pb-4">
              <div class="sm:flex sm:items-start">
                <div class="mt-3 w-full text-center sm:mt-0 sm:text-left">
                  <h3
                    :if={@title != ""}
                    class="text-lg font-medium leading-6 text-gray-900 dark:text-gray-100"
                    id={"#{@id}-title"}
                  >
                    {@title}
                  </h3>
                  <div class={[@title != "" && "mt-4"]}>
                    {render_slot(@body)}
                  </div>
                </div>
              </div>
            </div>
            <div
              :if={@actions != []}
              class="bg-gray-50 dark:bg-gray-700 px-4 py-3 sm:flex sm:flex-row-reverse sm:px-6 gap-3"
            >
              {render_slot(@actions)}
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  @doc """
  Renders an inline form with ESC key support for cancellation.

  This component wraps a form that appears inline (not in a modal) and adds
  keyboard support so users can press ESC to cancel editing.

  ## Examples

      <.reactive_inline_form
        id="edit-name-form"
        for={@form}
        phx-submit="save"
        phx-change="validate"
        on_cancel="cancel_edit"
        on_cancel_target={@myself}
      >
        <.input field={@form[:name]} type="text" label="Name" />
        <:actions>
          <button type="submit">Save</button>
        </:actions>
      </.reactive_inline_form>
  """
  attr :id, :string, required: true, doc: "unique identifier for the form"
  attr :for, :any, default: nil, doc: "the form data structure"
  attr :as, :atom, default: nil, doc: "the form name"
  attr :on_cancel, :string, required: true, doc: "phx-click event name for cancel/ESC key"
  attr :on_cancel_target, :any, default: nil, doc: "phx-target for cancel event (e.g., @myself)"
  attr :class, :string, default: nil, doc: "additional CSS classes for the form"
  attr :rest, :global, include: ~w(phx-submit phx-change phx-target autocomplete)

  slot :inner_block, required: true, doc: "form fields and content"
  slot :actions, doc: "form action buttons (Save/Cancel)"

  def reactive_inline_form(assigns) do
    ~H"""
    <.form
      id={@id}
      for={@for}
      as={@as}
      class={@class}
      phx-window-keydown={@on_cancel}
      phx-key="escape"
      phx-target={@on_cancel_target}
      {@rest}
    >
      {render_slot(@inner_block)}
      <div :if={@actions != []} class="flex justify-end space-x-3 mt-4">
        {render_slot(@actions)}
      </div>
    </.form>
    """
  end

  @doc """
  Renders tab navigation with active state handling.

  ## Examples

      <.reactive_tabs active={@active_tab} on_change="switch_tab">
        <:tab id="user" label="Personal Settings" />
        <:tab id="security" label="Security" />
        <:tab id="api" label="API & Integration" />
      </.reactive_tabs>

      <%!-- Tab content --%>
      <div :if={@active_tab == "user"}>
        ...
      </div>
  """
  attr :active, :string, required: true, doc: "the currently active tab id"
  attr :on_change, :string, required: true, doc: "phx-click event name for tab changes"
  attr :class, :string, default: nil, doc: "additional CSS classes for the container"
  attr :id, :string, default: "tabs", doc: "unique id for the tabs container"

  slot :tab, required: true do
    attr :id, :string, required: true
    attr :label, :string, required: true
  end

  def reactive_tabs(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook="OverflowTabs"
      class={["relative border-b border-gray-200 dark:border-gray-700 mb-6", @class]}
    >
      <nav data-tabs-nav class="-mb-px flex items-center gap-x-3 sm:gap-x-6">
        <%!-- All tabs (JS will hide overflow ones) --%>
        <button
          :for={tab <- @tab}
          data-tab-item
          phx-click={@on_change}
          phx-value-tab={tab.id}
          class={[
            "whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm",
            @active == tab.id &&
              "border-blue-500 text-blue-600 dark:text-blue-400",
            @active != tab.id &&
              "border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
          ]}
        >
          {tab.label}
        </button>

        <%!-- More dropdown (hidden by default, JS shows when needed) --%>
        <div class="sm:relative hidden flex-shrink-0" data-more-button>
          <button
            type="button"
            phx-click={JS.toggle_class("hidden", to: "##{@id}-dropdown")}
            class="whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm inline-flex items-center gap-1 border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
          >
            <span data-more-label class="hidden sm:inline">More</span>
            <.icon name="hero-chevron-down" class="w-4 h-4" />
          </button>
          <div
            id={"#{@id}-dropdown"}
            data-more-menu
            phx-click-away={JS.add_class("hidden", to: "##{@id}-dropdown")}
            class="hidden absolute left-0 right-0 sm:left-auto sm:right-0 top-full mt-1 z-50 sm:min-w-[200px] bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded-lg shadow-lg py-1"
          >
            <button
              :for={tab <- @tab}
              data-menu-tab-item
              phx-click={
                JS.add_class("hidden", to: "##{@id}-dropdown")
                |> JS.push(@on_change, value: %{tab: tab.id})
              }
              class={[
                "hidden w-full text-left px-4 py-2 text-sm hover:bg-gray-100 dark:hover:bg-gray-700",
                @active == tab.id &&
                  "text-blue-600 dark:text-blue-400 bg-blue-50 dark:bg-blue-900/20",
                @active != tab.id &&
                  "text-gray-700 dark:text-gray-300"
              ]}
            >
              {tab.label}
            </button>
          </div>
        </div>
      </nav>
    </div>
    """
  end

  @doc """
  Renders a simple data table with consistent styling and optional empty state.

  This component is designed for basic admin tables with static data.
  For complex tables with streams, expandable rows, or real-time updates,
  use specialized components like `http_exchange_table` or `mock_table`.

  ## Examples

      <.reactive_simple_table id="users-table" rows={@users} empty_message="No users found">
        <:col :let={user} label="Name">{user.name}</:col>
        <:col :let={user} label="Email">{user.email}</:col>
        <:col :let={user} label="Actions">
          <button phx-click="edit" phx-value-id={user.id}>Edit</button>
        </:col>
      </.reactive_simple_table>

  For datetime columns with timezone support:

      <.reactive_simple_table id="users-table" rows={@users} timezone={@timezone}>
        <:col :let={user} label="Name">{user.name}</:col>
        <:col :let={user} label="Created" type="datetime" field={:inserted_at} />
        <:col :let={user} label="Last Sign In" type="datetime" field={:last_signed_in_at} />
      </.reactive_simple_table>

  ## Sorting

  To enable sorting, provide `sort_field`, `sort_direction`, and `sort_event` attributes.
  Mark columns as sortable with `sortable={true}` and specify the field with `field={:field_name}`.

      <.reactive_simple_table
        id="users-table"
        rows={@users}
        sort_field={@sort_field}
        sort_direction={@sort_direction}
        sort_event="sort"
      >
        <:col :let={user} label="Name" field={:name} sortable={true}>{user.name}</:col>
        <:col :let={user} label="Email" field={:email} sortable={true}>{user.email}</:col>
        <:col :let={user} label="Actions">Actions here</:col>
      </.reactive_simple_table>
  """
  attr :id, :string, required: true, doc: "unique identifier for the table"
  attr :rows, :list, required: true, doc: "list of data rows to display"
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

  attr :row_navigate, :any,
    default: nil,
    doc: "function that takes a row and returns a navigate URL, making the entire row clickable"

  attr :row_label, :any,
    default: nil,
    doc: "function that takes a row and returns an aria-label string for the row link"

  attr :resizable, :boolean,
    default: true,
    doc: "whether columns can be resized by dragging"

  attr :bordered, :boolean,
    default: false,
    doc: "whether to show borders between columns and around the table"

  slot :col, required: true do
    attr :label, :string, required: true
    attr :class, :string, doc: "additional CSS classes for the column (th and td)"
    attr :type, :string, doc: "column type: nil (default) or 'datetime'"
    attr :field, :atom, doc: "field name for sorting and datetime columns"
    attr :sortable, :boolean, doc: "whether this column is sortable"
  end

  def reactive_simple_table(assigns) do
    ~H"""
    <div class={@class}>
      <div
        id={"resizable-table-#{@id}"}
        phx-hook={@resizable && "ResizableTable"}
        data-table-id={@id}
        data-palette-table
        class={[
          "bg-white dark:bg-gray-800 shadow-sm rounded-lg overflow-hidden",
          @bordered && "border border-gray-200 dark:border-gray-600"
        ]}
      >
        <div class="overflow-x-auto">
          <%!-- Flexbox-based table for responsive column hiding --%>
          <div class="w-full min-w-0">
            <%!-- Header row --%>
            <div class="bg-gray-100 dark:bg-gray-700/90 border-b-2 border-gray-300 dark:border-gray-500 relative">
              <div class={["flex items-center w-full", @resizable && "pr-6"]}>
                <div
                  :for={col <- @col}
                  data-col-id={slugify_col_id(col.label)}
                  class={[
                    "px-4 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider relative overflow-hidden",
                    col[:sortable] && @sort_event &&
                      "group cursor-pointer hover:bg-gray-200 dark:hover:bg-gray-600 select-none",
                    simple_table_col_class(col[:class])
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
            <%!-- Body rows - supports both lists and streams --%>
            <% is_stream = is_struct(@rows, Phoenix.LiveView.LiveStream) %>
            <div
              id={@id}
              phx-update={is_stream && "stream"}
              class="divide-y divide-gray-200 bg-white dark:divide-gray-800 dark:bg-gray-800"
            >
              <%!-- Empty state for streams uses CSS :only-child since we can't check stream emptiness --%>
              <%= if is_stream do %>
                <div
                  id={"#{@id}-empty"}
                  class="hidden only:block px-6 py-12 text-center text-sm text-gray-500 dark:text-gray-400"
                >
                  {@empty_message}
                </div>
              <% end %>
              <%= if !is_stream && @rows == [] do %>
                <div class="px-6 py-12 text-center text-sm text-gray-500 dark:text-gray-400">
                  {@empty_message}
                </div>
              <% else %>
                <%= for row_entry <- @rows do %>
                  <% {dom_id, row} = if is_stream, do: row_entry, else: {nil, row_entry} %>
                  <%= if @row_navigate do %>
                    <.link
                      id={dom_id}
                      navigate={@row_navigate.(row)}
                      aria-label={@row_label && @row_label.(row)}
                      class={[
                        "flex items-center w-full hover:bg-gray-50 dark:hover:bg-gray-700/50 cursor-pointer",
                        @resizable && "pr-6"
                      ]}
                    >
                      <div
                        :for={col <- @col}
                        data-col-id={slugify_col_id(col.label)}
                        class={[
                          "px-4 py-4 text-sm text-gray-900 dark:text-gray-100 overflow-hidden",
                          simple_table_col_class(col[:class])
                        ]}
                      >
                        <%= if col[:type] == "datetime" && col[:field] do %>
                          {format_table_datetime(Map.get(row, col[:field]), @timezone)}
                        <% else %>
                          {render_slot(col, row)}
                        <% end %>
                      </div>
                    </.link>
                  <% else %>
                    <div
                      id={dom_id}
                      data-palette-row
                      class={[
                        "flex items-center w-full hover:bg-gray-50 dark:hover:bg-gray-700/50",
                        @resizable && "pr-6"
                      ]}
                    >
                      <div
                        :for={col <- @col}
                        data-col-id={slugify_col_id(col.label)}
                        class={[
                          "px-4 py-4 text-sm text-gray-900 dark:text-gray-100 overflow-hidden",
                          simple_table_col_class(col[:class])
                        ]}
                      >
                        <%= if col[:type] == "datetime" && col[:field] do %>
                          {format_table_datetime(Map.get(row, col[:field]), @timezone)}
                        <% else %>
                          {render_slot(col, row)}
                        <% end %>
                      </div>
                    </div>
                  <% end %>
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
  # Handles width classes and adds flex-shrink-0 for fixed columns
  defp simple_table_col_class(nil), do: "flex-1 min-w-0"

  defp simple_table_col_class(class) when is_binary(class) do
    # Check if class has a width specification
    has_width = String.contains?(class, "w-")

    if has_width do
      # Fixed width column - add flex-shrink-0 if not present
      if String.contains?(class, "flex-shrink-0") do
        class
      else
        "#{class} flex-shrink-0"
      end
    else
      # No width - make it flexible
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

  defp format_table_datetime({{y, m, d}, {h, min, s}}, timezone) do
    {:ok, naive} = NaiveDateTime.new(y, m, d, h, min, s)
    format_table_datetime(DateTime.from_naive!(naive, "Etc/UTC"), timezone)
  end

  defp format_table_datetime(datetime, timezone) do
    case DateTime.shift_zone(datetime, timezone) do
      {:ok, local_time} ->
        Calendar.strftime(local_time, "%Y-%m-%d %H:%M:%S")

      {:error, _} ->
        Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S")
    end
  end

  @doc """
  Renders a detail list (key-value pairs) commonly used in detail views and expanded rows.

  ## Examples

      <.reactive_detail_list>
        <:item label="Request ID">{@exchange.id}</:item>
        <:item label="Method" class="font-mono">{@exchange.method}</:item>
        <:item label="URL" class="break-all">{@exchange.url}</:item>
      </.reactive_detail_list>
  """
  attr :class, :string, default: nil, doc: "additional CSS classes for the container"

  slot :item, required: true do
    attr :label, :string, required: true
    attr :class, :string
  end

  def reactive_detail_list(assigns) do
    ~H"""
    <dl class={["grid grid-cols-1 sm:grid-cols-2 gap-x-4 gap-y-3", @class]}>
      <div :for={item <- @item} class="sm:col-span-1">
        <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">
          {item.label}
        </dt>
        <dd class={[
          "mt-1 text-sm text-gray-900 dark:text-gray-100",
          item[:class]
        ]}>
          {render_slot(item)}
        </dd>
      </div>
    </dl>
    """
  end

  @doc """
  Renders a status badge with consistent styling and color variants.

  ## Examples

      <.reactive_badge color="green">Active</.reactive_badge>
      <.reactive_badge color="red">Disabled</.reactive_badge>
      <.reactive_badge color="blue" variant="pill">Confirmed</.reactive_badge>
      <.reactive_badge color="purple" variant="small">Admin</.reactive_badge>
  """
  attr :color, :string,
    default: "gray",
    values: ["green", "red", "blue", "purple", "yellow", "gray"],
    doc: "badge color variant"

  attr :variant, :string,
    default: "default",
    values: ["default", "pill", "small"],
    doc: "badge style variant"

  attr :class, :string, default: nil, doc: "additional CSS classes"

  slot :inner_block, required: true

  def reactive_badge(assigns) do
    ~H"""
    <span class={[
      badge_base_classes(@variant),
      badge_color_classes(@color),
      @class
    ]}>
      {render_slot(@inner_block)}
    </span>
    """
  end

  defp badge_base_classes("default"), do: "px-2 py-1 text-xs rounded"
  defp badge_base_classes("pill"), do: "inline-flex px-2 py-1 text-xs font-semibold rounded-full"

  defp badge_base_classes("small"),
    do: "inline-flex items-center px-2 py-0.5 rounded text-xs font-medium"

  defp badge_color_classes("green"),
    do: "bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-200"

  defp badge_color_classes("red"),
    do: "bg-red-100 text-red-800 dark:bg-red-800 dark:text-red-200"

  defp badge_color_classes("blue"),
    do: "bg-blue-100 text-blue-800 dark:bg-blue-800 dark:text-blue-200"

  defp badge_color_classes("purple"),
    do: "bg-purple-100 text-purple-800 dark:bg-purple-800 dark:text-purple-200"

  defp badge_color_classes("yellow"),
    do: "bg-yellow-100 text-yellow-800 dark:bg-yellow-800 dark:text-yellow-200"

  defp badge_color_classes("gray"),
    do: "bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-200"

  @doc """
  Renders a form input field with label, optional error display, and consistent styling.

  ## Examples

      <.reactive_input
        label="Email Address"
        type="email"
        name="user[email]"
        value={@user_form["email"]}
        required
      />

      <.reactive_input
        label="Description"
        type="textarea"
        name="item[description]"
        value={@form["description"]}
        rows={4}
        help="Brief description of the item"
      />

      <.reactive_input
        label="Password"
        type="password"
        name="user[password]"
        value=""
        error={@errors[:password]}
        required
      />
  """
  attr :id, :string, default: nil
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :type, :string, default: "text"
  attr :placeholder, :string, default: nil
  attr :required, :boolean, default: false
  attr :disabled, :boolean, default: false
  attr :readonly, :boolean, default: false
  attr :error, :string, default: nil
  attr :help, :string, default: nil, doc: "help text displayed below the input"
  attr :rows, :integer, default: 3, doc: "number of rows for textarea"
  attr :minlength, :integer, default: nil
  attr :maxlength, :integer, default: nil
  attr :min, :any, default: nil, doc: "minimum value for number inputs"
  attr :max, :any, default: nil, doc: "maximum value for number inputs"
  attr :class, :string, default: nil, doc: "additional CSS classes for the input"
  attr :rest, :global, include: ~w(pattern autocomplete step)

  def reactive_input(assigns) do
    assigns = assign_new(assigns, :id, fn -> assigns.name |> String.replace(~r/\W/, "_") end)

    ~H"""
    <div>
      <label for={@id} class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
        {@label}
        <%= if @required do %>
          <span class="text-red-500">*</span>
        <% end %>
      </label>

      <%= if @type == "textarea" do %>
        <textarea
          id={@id}
          name={@name}
          rows={@rows}
          placeholder={@placeholder}
          required={@required}
          disabled={@disabled}
          readonly={@readonly}
          minlength={@minlength}
          maxlength={@maxlength}
          class={[
            "w-full px-3 py-2 border rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500",
            "dark:bg-gray-700 dark:border-gray-600 dark:text-white",
            @error && "border-red-500 dark:border-red-500",
            !@error && "border-gray-300",
            @class
          ]}
          {@rest}
        ><%= @value %></textarea>
      <% else %>
        <input
          type={@type}
          id={@id}
          name={@name}
          value={@value}
          placeholder={@placeholder}
          required={@required}
          disabled={@disabled}
          readonly={@readonly}
          minlength={@minlength}
          maxlength={@maxlength}
          min={@min}
          max={@max}
          class={[
            "w-full px-3 py-2 border rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500",
            "dark:bg-gray-700 dark:border-gray-600 dark:text-white",
            @error && "border-red-500 dark:border-red-500",
            !@error && "border-gray-300",
            @class
          ]}
          {@rest}
        />
      <% end %>

      <%= if @help do %>
        <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
          {@help}
        </p>
      <% end %>

      <%= if @error do %>
        <p class="text-sm text-red-600 dark:text-red-400 mt-1">
          {@error}
        </p>
      <% end %>
    </div>
    """
  end

  @doc """
  Renders pagination controls with page numbers, prev/next buttons, and result info.

  Supports two patterns:
  1. Single event with page value (use `page_event` attribute)
  2. Separate events (use `prev_event`, `next_event`, `goto_event`)

  ## Examples

      # Single event pattern (most common)
      <.reactive_pagination
        current_page={@current_page}
        total_pages={@total_pages}
        total_count={@total_count}
        per_page={@per_page}
        page_event="page_change"
      />

      # Separate events pattern
      <.reactive_pagination
        current_page={@current_page}
        total_pages={@total_pages}
        total_count={@total_count}
        per_page={@per_page}
        prev_event="prev_page"
        next_event="next_page"
        goto_event="goto_page"
      />
  """
  attr :current_page, :integer, required: true
  attr :total_pages, :integer, required: true
  attr :total_count, :integer, required: true
  attr :per_page, :integer, required: true

  attr :page_event, :string,
    default: nil,
    doc:
      "Single Phoenix event for all pagination actions (with phx-value-page). Takes precedence over separate events."

  attr :prev_event, :string,
    default: "prev_page",
    doc: "Phoenix event name for previous page (ignored if page_event is set)"

  attr :next_event, :string,
    default: "next_page",
    doc: "Phoenix event name for next page (ignored if page_event is set)"

  attr :goto_event, :string,
    default: "goto_page",
    doc: "Phoenix event name for going to specific page (ignored if page_event is set)"

  attr :target, :any,
    default: nil,
    doc: "Target for phx-click events (e.g., @myself for LiveComponents)"

  def reactive_pagination(assigns) do
    # Calculate event names and attributes based on pattern
    assigns =
      if assigns.page_event do
        assign(assigns,
          prev_event: assigns.page_event,
          prev_page: assigns.current_page - 1,
          next_event: assigns.page_event,
          next_page: assigns.current_page + 1,
          goto_event: assigns.page_event,
          use_page_value: true
        )
      else
        assign(assigns, use_page_value: false)
      end

    ~H"""
    <div
      :if={@total_count > 0 && @total_pages > 1}
      data-palette-pagination
      class="px-4 py-3 flex items-center justify-between border-t border-gray-200 dark:border-gray-700 sm:px-6 bg-white dark:bg-gray-800 rounded-b-lg"
    >
      <%!-- Mobile: Simple Previous/Next --%>
      <div class="flex-1 flex justify-between sm:hidden">
        <button
          type="button"
          phx-click={@prev_event}
          phx-target={@target}
          phx-value-page={if @use_page_value, do: @prev_page, else: nil}
          disabled={@current_page == 1}
          class="relative inline-flex items-center px-4 py-2 border border-gray-300 dark:border-gray-600 text-sm font-medium rounded-md text-gray-700 dark:text-gray-300 bg-white dark:bg-gray-800 hover:bg-gray-50 dark:hover:bg-gray-700 disabled:opacity-50 disabled:cursor-not-allowed"
        >
          Previous
        </button>
        <button
          type="button"
          phx-click={@next_event}
          phx-target={@target}
          phx-value-page={if @use_page_value, do: @next_page, else: nil}
          disabled={@current_page == @total_pages}
          class="ml-3 relative inline-flex items-center px-4 py-2 border border-gray-300 dark:border-gray-600 text-sm font-medium rounded-md text-gray-700 dark:text-gray-300 bg-white dark:bg-gray-800 hover:bg-gray-50 dark:hover:bg-gray-700 disabled:opacity-50 disabled:cursor-not-allowed"
        >
          Next
        </button>
      </div>
      <%!-- Desktop: Full Pagination --%>
      <div class="hidden sm:flex-1 sm:flex sm:items-center sm:justify-between">
        <div>
          <p class="text-sm text-gray-700 dark:text-gray-300">
            Showing page <span class="font-medium">{@current_page}</span>
            of <span class="font-medium">{@total_pages}</span>
            <span class="ml-2">
              ({(@current_page - 1) * @per_page + 1} - {min(@current_page * @per_page, @total_count)} of {@total_count} results)
            </span>
          </p>
        </div>
        <div>
          <nav
            class="relative z-0 inline-flex rounded-md shadow-sm -space-x-px"
            aria-label="Pagination"
            data-palette-pagination
          >
            <button
              type="button"
              aria-label="Previous page"
              phx-click={@prev_event}
              phx-target={@target}
              phx-value-page={if @use_page_value, do: @prev_page, else: nil}
              disabled={@current_page == 1}
              class="relative inline-flex items-center px-2 py-2 rounded-l-md border border-gray-300 dark:border-gray-600 bg-white dark:bg-gray-800 text-sm font-medium text-gray-500 dark:text-gray-400 hover:bg-gray-50 dark:hover:bg-gray-700 disabled:opacity-50 disabled:cursor-not-allowed"
            >
              <span class="sr-only">Previous</span>
              <.icon name="hero-chevron-left" class="h-5 w-5" />
            </button>

            <%= for page <- pagination_links(@current_page, @total_pages) do %>
              <%= if page == "..." do %>
                <span class="relative inline-flex items-center px-4 py-2 border border-gray-300 dark:border-gray-600 bg-white dark:bg-gray-800 text-sm font-medium text-gray-700 dark:text-gray-300">
                  ...
                </span>
              <% else %>
                <button
                  type="button"
                  aria-label={"Page #{page}#{if page == @current_page, do: " (current)", else: ""}"}
                  phx-click={@goto_event}
                  phx-target={@target}
                  phx-value-page={page}
                  class={[
                    "relative inline-flex items-center px-4 py-2 border text-sm font-medium",
                    if(page == @current_page,
                      do:
                        "z-10 bg-blue-50 dark:bg-blue-900 border-blue-500 text-blue-600 dark:text-blue-300",
                      else:
                        "bg-white dark:bg-gray-800 border-gray-300 dark:border-gray-600 text-gray-500 dark:text-gray-400 hover:bg-gray-50 dark:hover:bg-gray-700"
                    )
                  ]}
                >
                  {page}
                </button>
              <% end %>
            <% end %>

            <button
              type="button"
              aria-label="Next page"
              phx-click={@next_event}
              phx-target={@target}
              phx-value-page={if @use_page_value, do: @next_page, else: nil}
              disabled={@current_page == @total_pages}
              class="relative inline-flex items-center px-2 py-2 rounded-r-md border border-gray-300 dark:border-gray-600 bg-white dark:bg-gray-800 text-sm font-medium text-gray-500 dark:text-gray-400 hover:bg-gray-50 dark:hover:bg-gray-700 disabled:opacity-50 disabled:cursor-not-allowed"
            >
              <span class="sr-only">Next</span>
              <.icon name="hero-chevron-right" class="h-5 w-5" />
            </button>
          </nav>
        </div>
      </div>
    </div>
    """
  end

  # Helper function for pagination links
  defp pagination_links(_current_page, total_pages) when total_pages <= 7 do
    1..total_pages |> Enum.to_list()
  end

  defp pagination_links(current_page, total_pages) do
    # Show first page, last page, current page, and 2 pages on each side
    pages = [1]

    # Add ellipsis if needed before current page range
    pages =
      if current_page > 4 do
        pages ++ ["..."]
      else
        pages
      end

    # Add pages around current page
    start_page = max(2, current_page - 2)
    end_page = min(total_pages - 1, current_page + 2)
    pages = pages ++ (start_page..end_page |> Enum.to_list())

    # Add ellipsis if needed after current page range
    pages =
      if current_page < total_pages - 3 do
        pages ++ ["..."]
      else
        pages
      end

    # Always show last page
    pages ++ [total_pages]
  end

  @doc """
  Renders a section card wrapper commonly used for form sections and content grouping.

  ## Examples

      <.reactive_section title="Personal Preferences">
        <.form for={@form} phx-submit="save">
          ...
        </.form>
      </.reactive_section>

      <.reactive_section title="Environments" description="Organize variables by environment.">
        <:action>
          <.reactive_button phx-click="add">Add</.reactive_button>
        </:action>
        ...content...
      </.reactive_section>
  """
  attr :title, :string, required: true, doc: "section title"
  attr :description, :string, default: nil, doc: "optional description below the title"
  attr :class, :string, default: nil, doc: "additional CSS classes for the container"
  attr :padding, :string, default: "normal", values: ["normal", "compact", "none"]

  slot :inner_block, required: true, doc: "section content"
  slot :action, doc: "optional action buttons in the header"

  def reactive_section(assigns) do
    padding_class =
      case assigns.padding do
        "normal" -> "px-4 py-5 sm:p-6"
        "compact" -> "px-4 py-4"
        "none" -> ""
      end

    assigns = assign(assigns, :padding_class, padding_class)

    ~H"""
    <div data-palette-section={@title} class={["bg-white dark:bg-gray-800 shadow rounded-lg", @class]}>
      <div class={@padding_class}>
        <div class={[@action != [] && "flex items-center justify-between", "mb-4"]}>
          <div>
            <h3 class="text-lg font-medium text-gray-900 dark:text-white">
              {@title}
            </h3>
            <p :if={@description} class="mt-1 text-sm text-gray-500 dark:text-gray-400">
              {@description}
            </p>
          </div>
          <div :if={@action != []}>
            {render_slot(@action)}
          </div>
        </div>
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  @doc """
  Renders a select dropdown with label and consistent styling.

  ## Examples

      <.reactive_select
        label="Timezone"
        name="timezone"
        value={@form[:timezone]}
        options={@timezone_options}
      />

      <.reactive_select
        label="Status"
        name="status"
        value="active"
        options={[{"All", ""}, {"Active", "active"}, {"Disabled", "disabled"}]}
        help="Filter by status"
      />
  """
  attr :id, :string, default: nil
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :options, :list, required: true, doc: "list of {value, label} tuples or just labels"
  attr :prompt, :string, default: nil, doc: "optional prompt as first option"
  attr :required, :boolean, default: false
  attr :disabled, :boolean, default: false
  attr :error, :string, default: nil
  attr :help, :string, default: nil, doc: "help text displayed below the select"
  attr :class, :string, default: nil, doc: "additional CSS classes for the select"
  attr :rest, :global

  def reactive_select(assigns) do
    assigns = assign_new(assigns, :id, fn -> assigns.name |> String.replace(~r/\W/, "_") end)

    ~H"""
    <div>
      <label for={@id} class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
        {@label}
        <span :if={@required} class="text-red-500">*</span>
      </label>
      <select
        id={@id}
        name={@name}
        required={@required}
        disabled={@disabled}
        class={[
          "w-full px-3 py-2 border rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500",
          "dark:bg-gray-700 dark:border-gray-600 dark:text-white",
          @error && "border-red-500 dark:border-red-500",
          !@error && "border-gray-300",
          @class
        ]}
        {@rest}
      >
        <option :if={@prompt} value="">{@prompt}</option>
        <%= for option <- @options do %>
          <% {opt_value, opt_label} = normalize_option(option) %>
          <option value={opt_value} selected={to_string(@value) == to_string(opt_value)}>
            {opt_label}
          </option>
        <% end %>
      </select>
      <p :if={@help} class="text-xs text-gray-500 dark:text-gray-400 mt-1">
        {@help}
      </p>
      <p :if={@error} class="text-sm text-red-600 dark:text-red-400 mt-1">
        {@error}
      </p>
    </div>
    """
  end

  # Normalize option to {value, label} tuple
  defp normalize_option({value, label}), do: {value, label}
  defp normalize_option(label) when is_binary(label), do: {label, label}
  defp normalize_option(label), do: {label, label}

  @doc """
  Renders a checkbox with label and optional help text.

  ## Examples

      <.reactive_checkbox
        label="Auto-pause on expand"
        name="auto_pause"
        checked={@form[:auto_pause]}
      />

      <.reactive_checkbox
        label="Enable notifications"
        name="notifications"
        checked={true}
        help="Receive email notifications for important events"
      />

      <.reactive_checkbox
        label="Secret value"
        name="is_secret"
        checked={@is_secret}
        help="Encrypt this value in storage"
      >
        <.icon name="hero-key" class="w-4 h-4 inline mr-1" />
      </.reactive_checkbox>
  """
  attr :id, :string, default: nil
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :checked, :boolean, default: false
  attr :value, :string, default: "true", doc: "value sent when checkbox is checked"
  attr :disabled, :boolean, default: false
  attr :help, :string, default: nil, doc: "help text displayed below the checkbox"
  attr :class, :string, default: nil, doc: "additional CSS classes for the container"
  attr :rest, :global

  slot :inner_block, doc: "optional content to prepend to label (e.g., icon)"

  def reactive_checkbox(assigns) do
    assigns = assign_new(assigns, :id, fn -> assigns.name |> String.replace(~r/\W/, "_") end)

    ~H"""
    <div class={@class}>
      <label class="flex items-center cursor-pointer">
        <input
          type="checkbox"
          id={@id}
          name={@name}
          value={@value}
          checked={@checked}
          disabled={@disabled}
          class="rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600"
          {@rest}
        />
        <span class="ml-2 text-sm font-medium text-gray-700 dark:text-gray-300">
          {render_slot(@inner_block)}
          {@label}
        </span>
      </label>
      <p :if={@help} class="text-xs text-gray-500 dark:text-gray-400 mt-1 ml-6">
        {@help}
      </p>
    </div>
    """
  end
end

defmodule ReactiveProxyWeb.Components.ReactiveDetailsView do
  @moduledoc """
  Reusable components for rendering expanded detail views.

  Provides composable building blocks for consistent expanded row content:
  - `details_grid` - Two-column responsive layout
  - `details_section` - Titled section with optional actions
  - `details_field` - Label-value pair with copy/filter support
  - `details_kv_list` - Key-value list (headers, query params)
  - `details_loading` - Loading state with spinner
  - `copy_button` - Standalone copy-to-clipboard button

  These components follow the patterns established in HttpExchangeComponents
  and are designed to work with the CopyContent JS hook and AdvancedSearch
  filter buttons.
  """

  use Phoenix.Component
  use ReactiveProxyWeb.Components.MishkaComponents

  import ReactiveProxyWeb.Components.AdvancedSearch, only: [filter_buttons: 1]

  @doc """
  Renders a responsive two-column grid layout for detail content.

  ## Attributes

    * `class` - Additional CSS classes
    * `cols` - Number of columns on large screens (default: 2)

  ## Slots

    * `inner_block` - The grid content (required)

  ## Examples

      <.details_grid>
        <.details_section title="Request">...</.details_section>
        <.details_section title="Response">...</.details_section>
      </.details_grid>
  """
  attr :class, :string, default: nil
  attr :cols, :integer, default: 2

  slot :inner_block, required: true

  def details_grid(assigns) do
    grid_class =
      case assigns.cols do
        1 -> "grid-cols-1"
        2 -> "grid-cols-1 lg:grid-cols-2"
        3 -> "grid-cols-1 lg:grid-cols-3"
        _ -> "grid-cols-1 lg:grid-cols-2"
      end

    assigns = assign(assigns, :grid_class, grid_class)

    ~H"""
    <div class={["grid gap-6", @grid_class, @class]}>
      {render_slot(@inner_block)}
    </div>
    """
  end

  @doc """
  Renders a titled section with optional header actions.

  ## Attributes

    * `title` - Section title (required)
    * `id` - DOM ID for the section
    * `class` - Additional CSS classes

  ## Slots

    * `actions` - Optional header actions (buttons, dropdowns)
    * `inner_block` - Section content (required)

  ## Examples

  ```heex
  <.details_section title="Request">
    <:actions>
      <.actions_dropdown exchange={@exchange} />
    </:actions>

    <.details_field label="URL" value={@url} />
  </.details_section>
  ```
  """
  attr :title, :string, required: true
  attr :id, :string, default: nil
  attr :class, :string, default: nil

  slot :actions
  slot :inner_block, required: true

  def details_section(assigns) do
    ~H"""
    <div id={@id} class={["space-y-4", @class]}>
      <div class="flex items-center justify-between">
        <h4 class="font-semibold text-gray-900 dark:text-white border-b pb-2">
          {@title}
        </h4>
        <div :if={@actions != []} class="pb-2">
          {render_slot(@actions)}
        </div>
      </div>

      <div class="space-y-3">
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  @doc """
  Renders a label-value pair with optional copy and filter buttons.

  ## Attributes

    * `label` - Field label (required)
    * `value` - Field value (optional if using inner_block)
    * `id` - DOM ID for the copy button
    * `copy` - Show copy button (default: false)
    * `copy_value` - Value to copy (defaults to `value`)
    * `monospace` - Use monospace font for value (default: false)
    * `break_all` - Allow breaking at any character (default: false)
    * `filter_field` - Field name for filter buttons
    * `filter_key` - Key for header/query param filters
    * `filter_event` - Event name for filter (default: "add_filter")
    * `show_filter_buttons` - Show filter buttons (default: true)
    * `target` - phx-target for filter events

  ## Slots

    * `inner_block` - Custom value content (badges, etc.)

  ## Examples

  ```heex
  <.details_field
    label="Exchange ID"
    value={@exchange.id}
    id={"copy-id-\#{@exchange.id}"}
    copy
    monospace
  />

  <.details_field label="Method" filter_field="method">
    <.method_badge method={@method} />
  </.details_field>
  ```
  """
  attr :label, :string, required: true
  attr :value, :string, default: nil
  attr :id, :string, default: nil
  attr :copy, :boolean, default: false
  attr :copy_value, :string, default: nil
  attr :monospace, :boolean, default: false
  attr :break_all, :boolean, default: false
  attr :filter_field, :string, default: nil
  attr :filter_key, :string, default: nil
  attr :filter_event, :string, default: "add_filter"
  attr :show_filter_buttons, :boolean, default: true
  attr :target, :any, default: nil

  slot :inner_block

  def details_field(assigns) do
    # Use copy_value if provided, otherwise use value
    effective_copy_value = assigns.copy_value || assigns.value
    assigns = assign(assigns, :effective_copy_value, effective_copy_value)

    ~H"""
    <div>
      <span class="text-sm font-medium text-gray-700 dark:text-gray-300">{@label}:</span>
      <div class="mt-1 flex items-center gap-2">
        <%= if @inner_block != [] do %>
          {render_slot(@inner_block)}
        <% else %>
          <p class={[
            "text-sm text-gray-600 dark:text-gray-400",
            @monospace && "font-mono",
            @break_all && "break-all"
          ]}>
            {@value}
          </p>
        <% end %>
        <div
          :if={@copy || (@filter_field && @show_filter_buttons)}
          class="flex items-center gap-1 flex-shrink-0"
        >
          <.filter_buttons
            :if={@filter_field && @show_filter_buttons && @value}
            field={@filter_field}
            key={@filter_key}
            value={@value}
            event={@filter_event}
          />
          <.copy_button
            :if={@copy && @id && @effective_copy_value}
            id={@id}
            text={@effective_copy_value}
            title={"Copy #{@label} to clipboard"}
          />
        </div>
      </div>
    </div>
    """
  end

  @doc """
  Renders a scrollable key-value list with copy-all button.

  Supports multi-value arrays (like duplicate headers).

  ## Attributes

    * `items` - Map of key-value pairs (required)
    * `id` - DOM ID prefix (required)
    * `label` - Section label
    * `max_height` - Max height CSS class (default: "max-h-48")
    * `filter_field` - Field name for filter buttons
    * `show_filter_buttons` - Show filter buttons (default: true)
    * `filter_event` - Event name for filter (default: "add_filter")
    * `target` - phx-target for filter events
    * `format_for_copy` - Function to format items for copy (optional)

  ## Examples

  ```heex
  <.details_kv_list
    items={@headers}
    id={"headers-\#{@exchange.id}"}
    label="Headers"
    filter_field="headers"
  />
  ```
  """
  attr :items, :map, required: true
  attr :id, :string, required: true
  attr :label, :string, default: nil
  attr :max_height, :string, default: "max-h-48"
  attr :filter_field, :string, default: nil
  attr :show_filter_buttons, :boolean, default: true
  attr :filter_event, :string, default: "add_filter"
  attr :target, :any, default: nil
  attr :format_for_copy, :any, default: nil

  attr :value_class_fn, :any,
    default: nil,
    doc:
      "Function that takes a value and returns additional CSS classes (e.g., for masked values)"

  def details_kv_list(assigns) do
    # Default format function for copy
    default_format = fn items ->
      items
      |> Enum.map(fn {k, v} ->
        if is_list(v) do
          Enum.map(v, &"#{k}: #{&1}") |> Enum.join("\n")
        else
          "#{k}: #{v}"
        end
      end)
      |> Enum.join("\n")
    end

    format_fn = assigns.format_for_copy || default_format
    copy_text = format_fn.(assigns.items)
    assigns = assign(assigns, :copy_text, copy_text)

    ~H"""
    <div :if={@items && map_size(@items) > 0}>
      <div class="flex items-center justify-between">
        <span :if={@label} class="text-sm font-medium text-gray-700 dark:text-gray-300">
          {@label}:
        </span>
        <.copy_button
          id={"copy-all-#{@id}"}
          text={@copy_text}
          title={"Copy all #{@label || "items"} to clipboard"}
        />
      </div>
      <div class={[
        "mt-1 bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded p-3 overflow-y-auto",
        @max_height
      ]}>
        <dl class="text-xs space-y-1">
          <.kv_item
            :for={{key, value} <- @items}
            key={key}
            value={value}
            filter_field={@filter_field}
            show_filter_buttons={@show_filter_buttons}
            filter_event={@filter_event}
            target={@target}
            value_class_fn={@value_class_fn}
          />
        </dl>
      </div>
    </div>
    """
  end

  # Private component for rendering individual key-value items
  attr :key, :string, required: true
  attr :value, :any, required: true
  attr :filter_field, :string, default: nil
  attr :show_filter_buttons, :boolean, default: true
  attr :filter_event, :string, default: "add_filter"
  attr :target, :any, default: nil
  attr :value_class_fn, :any, default: nil

  defp kv_item(assigns) do
    ~H"""
    <%= if is_list(@value) do %>
      <%!-- Handle multi-value (like duplicate headers) --%>
      <div :for={single_value <- @value} class="flex items-start gap-2">
        <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
          {@key}:
        </dt>
        <dd class={[
          "break-all flex-1",
          if(@value_class_fn,
            do: @value_class_fn.(single_value),
            else: "text-gray-600 dark:text-gray-400"
          )
        ]}>
          {single_value}
        </dd>
        <div :if={@filter_field && @show_filter_buttons} class="flex items-center gap-1 flex-shrink-0">
          <.filter_buttons
            field={@filter_field}
            key={@key}
            value={single_value}
            event={@filter_event}
          />
        </div>
      </div>
    <% else %>
      <%!-- Handle single value --%>
      <div class="flex items-start gap-2">
        <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
          {@key}:
        </dt>
        <dd class={[
          "break-all flex-1",
          if(@value_class_fn, do: @value_class_fn.(@value), else: "text-gray-600 dark:text-gray-400")
        ]}>
          {@value}
        </dd>
        <div :if={@filter_field && @show_filter_buttons} class="flex items-center gap-1 flex-shrink-0">
          <.filter_buttons field={@filter_field} key={@key} value={@value} event={@filter_event} />
        </div>
      </div>
    <% end %>
    """
  end

  @doc """
  Renders a loading state with centered spinner and message.

  ## Attributes

    * `message` - Loading message (default: "Loading details...")
    * `class` - Additional CSS classes

  ## Examples

      <.details_loading :if={!@has_full_details} />

      <.details_loading message="Fetching response body..." />
  """
  attr :message, :string, default: "Loading details..."
  attr :class, :string, default: nil

  def details_loading(assigns) do
    ~H"""
    <div class={["flex items-center justify-center py-8", @class]}>
      <div class="text-center">
        <div class="animate-spin rounded-full h-8 w-8 border-b-2 border-blue-600 dark:border-blue-400 mx-auto mb-2">
        </div>
        <p class="text-sm text-gray-500 dark:text-gray-400">
          {@message}
        </p>
      </div>
    </div>
    """
  end

  @doc """
  Renders a labeled code/preformatted block with copy button.

  ## Attributes

    * `label` - Block label (required)
    * `value` - Text content (required)
    * `id` - DOM ID for copy button (required)
    * `class` - Additional CSS classes

  ## Examples

  ```heex
  <.details_code_block
    label="Error Message"
    value={@error.message}
    id={"error-msg-\#{@error.id}"}
  />
  ```
  """
  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :id, :string, required: true
  attr :class, :string, default: nil

  def details_code_block(assigns) do
    ~H"""
    <div class={@class}>
      <span class="text-sm font-medium text-gray-700 dark:text-gray-300">{@label}:</span>
      <div class="mt-1 flex items-start gap-2">
        <div class="flex-1 text-sm text-gray-900 dark:text-gray-100 font-mono bg-gray-100 dark:bg-gray-800 p-2 rounded break-all">
          {@value}
        </div>
        <.copy_button id={@id} text={@value} title={"Copy #{@label}"} />
      </div>
    </div>
    """
  end

  @doc """
  Renders a labeled content block with optional header info and copy button.

  Use this for content that needs a container with a header row.

  ## Attributes

    * `label` - Block label (required)
    * `id` - DOM ID for the container (required for copy functionality)
    * `info` - Optional info text shown after label (e.g., size)
    * `copy` - Show copy button (default: false)
    * `copy_text` - Text to copy (if not using container_id)
    * `warning` - Optional warning message shown inside container
    * `class` - Additional CSS classes

  ## Slots

    * `inner_block` - Block content (required)
    * `controls` - Optional controls shown before content

  ## Examples

  ```heex
  <.details_block label="Payload" id="payload-123" info="1.2 KB" copy>
    <:controls>
      <button>Prettify</button>
    </:controls>
    <pre>{@payload}</pre>
  </.details_block>
  ```
  """
  attr :label, :string, required: true
  attr :id, :string, required: true
  attr :info, :string, default: nil
  attr :copy, :boolean, default: false
  attr :copy_text, :string, default: nil
  attr :warning, :string, default: nil
  attr :class, :string, default: nil

  slot :inner_block, required: true
  slot :controls

  def details_block(assigns) do
    ~H"""
    <div class={@class}>
      <div class="flex items-start justify-between mb-2">
        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
          {@label}<span :if={@info}>: {@info}</span>
        </span>
        <.copy_button
          :if={@copy}
          id={"#{@id}-copy"}
          text={@copy_text}
          container_id={if(@copy_text, do: nil, else: @id)}
          title={"Copy #{@label}"}
        />
      </div>
      <div
        id={@id}
        class="bg-white dark:bg-gray-800 rounded border border-gray-200 dark:border-gray-600 p-3"
      >
        <div :if={@warning} class="mb-2 text-xs text-amber-600 dark:text-amber-400">
          {@warning}
        </div>
        <div :if={@controls != []}>
          {render_slot(@controls)}
        </div>
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  @doc """
  Renders a body display with BodyDisplay hook for JSON/XML/HTML formatting.

  ## Attributes

    * `id` - DOM ID for the pre element (required)
    * `content` - Formatted content to display (required)
    * `raw_content` - Original raw content for the hook
    * `record_id` - ID of the record (for hook events)
    * `record_type` - Type of record: "http_exchange", "websocket_message", etc.
    * `is_json` - Whether content is JSON
    * `is_xml` - Whether content is XML
    * `is_html` - Whether content is HTML
    * `is_prettified` - Whether content is already prettified
    * `has_nested` - Whether JSON has nested JSON strings
    * `target` - phx-target for events
    * `max_height` - Max height CSS (default: "max-h-[70vh]")
    * `class` - Additional CSS classes

  ## Examples

  ```heex
  <.details_body_display
    id={"payload-\#{@id}"}
    content={@formatted_payload}
    raw_content={@raw_payload}
    record_id={@id}
    record_type="websocket_message"
    is_json={true}
    target={@target}
  />
  ```
  """
  attr :id, :string, required: true
  attr :content, :string, required: true
  attr :raw_content, :string, default: ""
  attr :record_id, :string, default: nil
  attr :record_type, :string, default: nil
  attr :is_json, :boolean, default: false
  attr :is_xml, :boolean, default: false
  attr :is_html, :boolean, default: false
  attr :is_prettified, :boolean, default: false
  attr :has_nested, :boolean, default: false
  attr :target, :any, default: nil
  attr :max_height, :string, default: "max-h-[70vh]"
  attr :class, :string, default: nil

  def details_body_display(assigns) do
    ~H"""
    <pre
      id={@id}
      phx-hook="BodyDisplay"
      data-original-content={@raw_content}
      data-is-prettified={to_string(@is_prettified)}
      data-has-nested={to_string(@has_nested)}
      data-is-json={to_string(@is_json)}
      data-is-xml={to_string(@is_xml)}
      data-is-html={to_string(@is_html)}
      data-record-id={@record_id}
      data-record-type={@record_type}
      data-target={@target}
      class={[
        "text-xs text-gray-800 dark:text-gray-200 whitespace-pre-wrap break-words font-mono overflow-y-auto",
        @max_height,
        @class
      ]}
    ><%= @content %></pre>
    """
  end

  @doc """
  Renders Prettify/Raw/Expand controls for body content.

  Use this with `details_body_display` for JSON/XML/HTML content.

  ## Attributes

    * `body_id` - DOM ID of the body element (required)
    * `record_id` - ID of the record (required)
    * `record_type` - Type: "http_exchange", "websocket_message", etc. (required)
    * `is_json` - Whether content is JSON
    * `is_xml` - Whether content is XML
    * `is_html` - Whether content is HTML
    * `is_prettified` - Whether content is already prettified
    * `has_nested` - Whether JSON has nested JSON strings
    * `target` - phx-target for events
    * `class` - Additional CSS classes

  ## Examples

  ```heex
  <.details_body_controls
    body_id={"payload-\#{@id}"}
    record_id={@id}
    record_type="websocket_message"
    is_json={true}
    is_prettified={true}
    has_nested={true}
    target={@target}
  />
  ```
  """
  attr :body_id, :string, required: true
  attr :record_id, :string, required: true
  attr :record_type, :string, required: true
  attr :is_json, :boolean, default: false
  attr :is_xml, :boolean, default: false
  attr :is_html, :boolean, default: false
  attr :is_prettified, :boolean, default: false
  attr :has_nested, :boolean, default: false
  attr :target, :any, default: nil
  attr :class, :string, default: nil

  def details_body_controls(assigns) do
    show_controls = assigns.is_json || assigns.is_xml || assigns.is_html
    assigns = assign(assigns, :show_controls, show_controls)

    ~H"""
    <div :if={@show_controls} class={["mb-2 flex gap-2", @class]}>
      <button
        :if={!@is_prettified}
        type="button"
        phx-click="prettify_body"
        phx-target={@target}
        phx-value-body-id={@body_id}
        phx-value-record-id={@record_id}
        phx-value-record-type={@record_type}
        data-no-expand="true"
        class="inline-flex items-center px-2 py-1 text-xs font-medium text-gray-700 bg-white hover:bg-gray-50 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600 border border-gray-300 dark:border-gray-600 rounded shadow-sm transition-colors duration-150"
        title="Prettify content"
      >
        <.icon name="hero-code-bracket" class="w-3 h-3 mr-1" /> Prettify
      </button>

      <button
        :if={@is_prettified}
        type="button"
        phx-click="show_raw_body"
        phx-target={@target}
        phx-value-body-id={@body_id}
        data-no-expand="true"
        class="inline-flex items-center px-2 py-1 text-xs font-medium text-gray-700 bg-white hover:bg-gray-50 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600 border border-gray-300 dark:border-gray-600 rounded shadow-sm transition-colors duration-150"
        title="Show raw content"
      >
        <.icon name="hero-code-bracket" class="w-3 h-3 mr-1" /> Raw
      </button>

      <button
        :if={@is_json && @has_nested && @is_prettified}
        id={"expand-button-#{@body_id}"}
        type="button"
        phx-click="expand_nested_json"
        phx-target={@target}
        phx-value-body-id={@body_id}
        phx-value-record-id={@record_id}
        phx-value-record-type={@record_type}
        data-no-expand="true"
        class="inline-flex items-center px-2 py-1 text-xs font-medium text-gray-700 bg-white hover:bg-gray-50 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600 border border-gray-300 dark:border-gray-600 rounded shadow-sm transition-colors duration-150"
        title="Expand nested JSON strings"
      >
        <.icon name="hero-arrows-pointing-out" class="w-3 h-3 mr-1" /> Expand nested
      </button>
    </div>
    """
  end

  @doc """
  Renders a copy-to-clipboard button.

  Uses the CopyContent JS hook. Supports copying either:
  - Direct text via `text` attribute
  - Container content via `container_id` attribute

  ## Attributes

    * `id` - DOM ID for the button (required)
    * `text` - Text to copy to clipboard
    * `container_id` - ID of container whose text content to copy
    * `title` - Tooltip text (default: "Copy to clipboard")
    * `class` - Additional CSS classes

  ## Examples

  ```heex
  <.copy_button
    id={"copy-id-\#{@exchange.id}"}
    text={@exchange.id}
    title="Copy Exchange ID"
  />

  <.copy_button
    id={"copy-body-\#{@id}"}
    container_id={"body-container-\#{@id}"}
    title="Copy body content"
  />
  ```
  """
  attr :id, :string, required: true
  attr :text, :string, default: nil
  attr :container_id, :string, default: nil
  attr :title, :string, default: "Copy to clipboard"
  attr :class, :string, default: nil

  def copy_button(assigns) do
    ~H"""
    <button
      type="button"
      phx-hook="CopyContent"
      id={@id}
      data-copy-text={@text}
      data-container-id={@container_id}
      data-no-expand="true"
      class={[
        "inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150",
        @class
      ]}
      title={@title}
    >
      <.icon name="hero-clipboard-document" class="w-4 h-4" />
    </button>
    """
  end

  @doc """
  Renders an empty state message for when no content is available.

  ## Attributes

    * `message` - Message to display (required)
    * `icon` - Hero icon name (default: "hero-document")
    * `class` - Additional CSS classes

  ## Examples

      <.details_empty message="No headers available" />

      <.details_empty message="Response not received" icon="hero-clock" />
  """
  attr :message, :string, required: true
  attr :icon, :string, default: "hero-document"
  attr :class, :string, default: nil

  def details_empty(assigns) do
    ~H"""
    <div class={[
      "flex flex-col items-center justify-center py-4 text-gray-400 dark:text-gray-500",
      @class
    ]}>
      <.icon name={@icon} class="w-8 h-8 mb-2" />
      <p class="text-sm">{@message}</p>
    </div>
    """
  end

  @doc """
  Renders a badge-style value display for status codes, methods, etc.

  ## Attributes

    * `value` - Value to display (required)
    * `color` - Badge color: "green", "yellow", "red", "blue", "gray" (default: "gray")
    * `class` - Additional CSS classes

  ## Examples

      <.details_badge value="200" color="green" />
      <.details_badge value="GET" color="blue" />
  """
  attr :value, :string, required: true
  attr :color, :string, default: "gray"
  attr :class, :string, default: nil

  def details_badge(assigns) do
    color_classes =
      case assigns.color do
        "green" -> "bg-green-100 text-green-800 dark:bg-green-900/30 dark:text-green-400"
        "yellow" -> "bg-yellow-100 text-yellow-800 dark:bg-yellow-900/30 dark:text-yellow-400"
        "red" -> "bg-red-100 text-red-800 dark:bg-red-900/30 dark:text-red-400"
        "blue" -> "bg-blue-100 text-blue-800 dark:bg-blue-900/30 dark:text-blue-400"
        "purple" -> "bg-purple-100 text-purple-800 dark:bg-purple-900/30 dark:text-purple-400"
        "orange" -> "bg-orange-100 text-orange-800 dark:bg-orange-900/30 dark:text-orange-400"
        _ -> "bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-300"
      end

    assigns = assign(assigns, :color_classes, color_classes)

    ~H"""
    <span class={[
      "inline-flex items-center px-2 py-0.5 rounded text-xs font-medium",
      @color_classes,
      @class
    ]}>
      {@value}
    </span>
    """
  end

  @doc """
  Renders a timestamp in a consistent format.

  ## Attributes

    * `value` - DateTime or NaiveDateTime value (required)
    * `timezone` - Timezone for display (default: "UTC")
    * `format` - Format: "full", "date", "time" (default: "full")
    * `class` - Additional CSS classes

  ## Examples

      <.details_timestamp value={@requested_at} timezone={@timezone} />
  """
  attr :value, :any, required: true
  attr :timezone, :string, default: "UTC"
  attr :format, :string, default: "full"
  attr :class, :string, default: nil

  def details_timestamp(assigns) do
    formatted = format_timestamp(assigns.value, assigns.timezone, assigns.format)
    assigns = assign(assigns, :formatted, formatted)

    ~H"""
    <p class={["text-sm text-gray-600 dark:text-gray-400 font-mono", @class]}>
      {@formatted}
    </p>
    """
  end

  # Format timestamp helper
  defp format_timestamp(nil, _timezone, _format), do: "-"
  defp format_timestamp(%Ash.NotLoaded{}, _timezone, _format), do: "-"

  defp format_timestamp(datetime, timezone, format) do
    try do
      dt =
        case datetime do
          %DateTime{} = dt -> DateTime.shift_zone!(dt, timezone)
          %NaiveDateTime{} = ndt -> DateTime.from_naive!(ndt, "Etc/UTC")
          _ -> datetime
        end

      case format do
        "date" -> Calendar.strftime(dt, "%Y-%m-%d")
        "time" -> Calendar.strftime(dt, "%H:%M:%S.%f")
        _ -> Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S.%f")
      end
    rescue
      _ -> inspect(datetime)
    end
  end

  @doc """
  Renders a collapsible section that can be expanded/collapsed.

  ## Attributes

    * `title` - Section title (required)
    * `id` - DOM ID (required for toggle functionality)
    * `expanded` - Whether initially expanded (default: false)
    * `copy_text` - Text to copy (adds a copy button to header)
    * `class` - Additional CSS classes

  ## Slots

    * `inner_block` - Collapsible content (required)

  ## Examples

  ```heex
  <.details_collapsible title="Raw Headers" id="raw-headers-123">
    <pre>{@raw_headers}</pre>
  </.details_collapsible>

  <.details_collapsible
    title="Certificate PEM"
    id="cert-pem-123"
    copy_text={@certificate_pem}
  >
    <pre>{@certificate_pem}</pre>
  </.details_collapsible>
  ```
  """
  attr :title, :string, required: true
  attr :id, :string, required: true
  attr :expanded, :boolean, default: false
  attr :copy_text, :string, default: nil
  attr :class, :string, default: nil

  slot :inner_block, required: true

  def details_collapsible(assigns) do
    ~H"""
    <div id={@id} class={["border border-gray-200 dark:border-gray-700 rounded", @class]}>
      <div class="flex items-center justify-between p-3 hover:bg-gray-50 dark:hover:bg-gray-800">
        <button
          type="button"
          phx-click={
            Phoenix.LiveView.JS.toggle(to: "##{@id}-content")
            |> Phoenix.LiveView.JS.toggle(to: "##{@id}-icon-open")
            |> Phoenix.LiveView.JS.toggle(to: "##{@id}-icon-closed")
          }
          class="flex-1 flex items-center justify-between text-left text-sm font-medium text-gray-700 dark:text-gray-300"
          data-no-expand="true"
        >
          <span>{@title}</span>
          <span>
            <.icon
              id={"#{@id}-icon-open"}
              name="hero-chevron-up"
              class={["w-4 h-4", if(!@expanded, do: "hidden")]}
            />
            <.icon
              id={"#{@id}-icon-closed"}
              name="hero-chevron-down"
              class={["w-4 h-4", if(@expanded, do: "hidden")]}
            />
          </span>
        </button>
        <.copy_button
          :if={@copy_text}
          id={"#{@id}-copy"}
          text={@copy_text}
          title="Copy to clipboard"
          class="ml-2"
        />
      </div>
      <div
        id={"#{@id}-content"}
        class={["p-3 border-t border-gray-200 dark:border-gray-700", if(!@expanded, do: "hidden")]}
      >
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end
end

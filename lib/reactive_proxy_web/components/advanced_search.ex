defmodule ReactiveProxyWeb.Components.AdvancedSearch do
  @moduledoc """
  Advanced search query builder component.

  Provides a visual interface for building complex search queries with:
  - Multiple conditions with field/operator/value selectors
  - AND/OR combinators
  - NOT operators on conditions and groups
  - Nested groups for complex logic
  - Dynamic add/remove conditions and groups
  """

  use Phoenix.Component
  import ReactiveProxyWeb.Components.Icon, only: [icon: 1]

  alias ReactiveProxy.Search.Fields
  alias ReactiveProxy.Search.QueryBuilder

  @doc """
  Renders the advanced search query builder.

  ## Attributes

    * `query` - The query structure map (required)
    * `path` - The path to this group in the query structure (default: "")
    * `depth` - Current nesting depth (default: 0)
    * `fields` - The field catalogue's `supported_fields/0` map that fills the
      field picker and picks each row's operators and value widget (default:
      the HTTP exchange catalogue)

  ## Slots

    * `action_buttons` - Optional buttons to display on the right side of the header
    * `time_range_filter` - Optional time range filter controls to display below the query builder

  ## Examples

      <.advanced_search query={@query_structure} />

      <.advanced_search query={@query_structure}>
        <:action_buttons>
          <button>New</button>
          <button>Load</button>
          <button>Save</button>
        </:action_buttons>
        <:time_range_filter>
          <.form ...>
            <!-- time range controls -->
          </.form>
        </:time_range_filter>
      </.advanced_search>

  """
  attr :query, :map, required: true
  attr :path, :string, default: ""
  attr :depth, :integer, default: 0

  attr :fields, :map,
    default: Fields.HttpExchange.supported_fields(),
    doc: "A field catalogue's supported_fields/0 map"

  attr :collapsed, :boolean, default: false, doc: "Whether the search builder is collapsed"

  attr :target, :any,
    default: nil,
    doc: "phx-target for events (e.g., @myself for LiveComponents)"

  slot :time_range_filter, required: false
  slot :action_buttons, required: false

  def advanced_search(assigns) do
    ~H"""
    <div class={[
      "advanced-search-builder transition-all",
      if(@collapsed, do: "px-3 py-1.5", else: "")
    ]}>
      <%!-- Persistent chevron+label button (chevron rotates smoothly) --%>
      <div class={[
        "flex items-center gap-1.5",
        !@collapsed && "mb-4"
      ]}>
        <button
          type="button"
          phx-click="toggle_advanced_search"
          phx-target={@target}
          data-palette-section="Actions"
          class="flex flex-1 items-center gap-1.5 text-left hover:bg-gray-50 dark:hover:bg-gray-700 rounded transition-colors p-1 -m-1"
          aria-label={if @collapsed, do: "Expand advanced search", else: "Collapse advanced search"}
          aria-expanded={to_string(!@collapsed)}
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
            class="flex-1 text-sm font-semibold text-gray-900 dark:text-gray-100"
          >
            Advanced Search
          </h3>
          <p :if={!@collapsed} class="flex-1 text-sm text-gray-600 dark:text-gray-300">
            Build complex queries with AND/OR logic and nested groups
          </p>
        </button>
        <%= if !@collapsed and @action_buttons != [] do %>
          <div class="flex items-center gap-2 ml-2">
            {render_slot(@action_buttons)}
          </div>
        <% end %>
      </div>

      <div :if={!@collapsed}>
        <.query_group
          query={@query}
          path={@path}
          depth={@depth}
          target={@target}
          fields={@fields}
        />

        <%= if @time_range_filter != [] do %>
          <div class="mt-3">
            {render_slot(@time_range_filter)}
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  @doc """
  Renders a query group with combinator toggle, conditions, and nested groups.
  """
  attr :query, :map, required: true
  attr :path, :string, required: true
  attr :depth, :integer, default: 0
  attr :target, :any, default: nil

  attr :fields, :map,
    default: Fields.HttpExchange.supported_fields(),
    doc: "A field catalogue's supported_fields/0 map"

  def query_group(assigns) do
    # No derived assigns: the template reads `@query["..."]` directly. A
    # function component gets a fresh assigns map on every call, so values
    # assigned here were always marked changed, and every keystroke in a
    # condition re-sent the whole group header. Written as nested accesses,
    # LiveView can tell that a keystroke changed a condition's value and
    # nothing the header reads.
    ~H"""
    <div
      class={[
        "query-group rounded-lg p-4 transition-opacity",
        @depth > 0 && "mt-3 border-l-4 max-w-fit",
        @query["enabled"] != false && (@query["combinator"] || "and") == "and" && @depth > 0 &&
          "border-blue-400 bg-blue-50 dark:bg-blue-900/20",
        @query["enabled"] != false && @query["combinator"] == "or" && @depth > 0 &&
          "border-green-400 bg-green-50 dark:bg-green-900/20",
        @query["enabled"] == false && @depth > 0 &&
          "border-gray-400 bg-gray-100 dark:bg-gray-900/40 opacity-60",
        @depth == 0 && "border border-gray-200 dark:border-gray-700"
      ]}
      id={"group-#{@path}"}
    >
      <%!-- Group header with enable/disable, combinator toggle and NOT toggle --%>
      <div class="flex items-center gap-3 mb-3">
        <%!-- Enable/disable checkbox (not for root) --%>
        <label
          :if={@depth > 0}
          class="flex items-center cursor-pointer"
          title={if @query["enabled"] != false, do: "Disable this group", else: "Enable this group"}
        >
          <input
            type="checkbox"
            checked={@query["enabled"] != false}
            phx-click="toggle_group_enabled"
            phx-value-path={@path}
            phx-target={@target}
            aria-label={
              if @query["enabled"] != false, do: "Disable this group", else: "Enable this group"
            }
            class="rounded border-gray-300 text-blue-600 focus:ring-blue-500"
          />
        </label>

        <%!-- Combinator toggle (AND/OR) --%>
        <div class="flex items-center gap-2">
          <button
            type="button"
            phx-click="toggle_combinator"
            phx-value-path={@path}
            phx-target={@target}
            class={[
              "px-2 py-1 text-xs font-semibold rounded transition-all duration-150",
              (@query["combinator"] || "and") == "and" &&
                "bg-blue-600 text-white hover:bg-blue-700",
              @query["combinator"] == "or" && "bg-green-700 text-white hover:bg-green-800"
            ]}
          >
            {String.upcase(@query["combinator"] || "and")}
          </button>

          <%!-- NOT toggle button --%>
          <button
            type="button"
            phx-click="toggle_group_not"
            phx-value-path={@path}
            phx-target={@target}
            class={[
              "px-2 py-1 text-xs font-semibold rounded transition-all duration-150",
              @query["not"] && "bg-red-600 text-white shadow-sm",
              !@query["not"] &&
                "bg-gray-200 text-gray-600 hover:bg-gray-300 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600"
            ]}
            title={
              if @query["not"],
                do: "Click to remove NOT (negate group)",
                else: "Click to add NOT (negate entire group)"
            }
          >
            NOT
          </button>
        </div>

        <%!-- Remove group button (not for root) --%>
        <button
          :if={@depth > 0}
          type="button"
          phx-click="remove_group"
          phx-value-path={@path}
          phx-target={@target}
          class="ml-auto text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300 text-sm font-medium"
        >
          Remove Group
        </button>
      </div>

      <%!-- Conditions list - wrapped with Sortable hook --%>
      <div
        class="space-y-2"
        id={"conditions-#{@path}"}
        phx-hook="SortableConditions"
        data-group-path={@path}
      >
        <.condition_row
          :for={{condition, idx} <- Enum.with_index(@query["conditions"] || [])}
          condition={condition}
          path={@path}
          index={idx}
          target={@target}
          fields={@fields}
        />
      </div>

      <%!-- Nested groups --%>
      <div :if={(@query["groups"] || []) != []} class="mt-3">
        <.query_group
          :for={{group, idx} <- Enum.with_index(@query["groups"] || [])}
          query={group}
          path={build_group_path(@path, idx)}
          depth={@depth + 1}
          target={@target}
          fields={@fields}
        />
      </div>

      <%!-- Add condition/group buttons --%>
      <div class="flex gap-2 mt-3">
        <button
          type="button"
          phx-click="add_condition"
          phx-value-path={@path}
          phx-target={@target}
          class="px-3 py-1.5 text-sm bg-gray-100 hover:bg-gray-200 dark:bg-gray-700 dark:hover:bg-gray-600 text-gray-900 dark:text-gray-100 rounded-md font-medium transition-colors"
        >
          + Add Condition
        </button>
        <button
          type="button"
          phx-click="add_group"
          phx-value-path={@path}
          phx-target={@target}
          class="px-3 py-1.5 text-sm bg-gray-100 hover:bg-gray-200 dark:bg-gray-700 dark:hover:bg-gray-600 text-gray-900 dark:text-gray-100 rounded-md font-medium transition-colors"
        >
          + Add Group
        </button>
      </div>
    </div>
    """
  end

  @doc """
  Renders a single condition row with field/operator/value selectors.
  """
  attr :condition, :map, required: true
  attr :path, :string, required: true
  attr :index, :integer, required: true
  attr :target, :any, default: nil

  attr :fields, :map,
    default: Fields.HttpExchange.supported_fields(),
    doc: "A field catalogue's supported_fields/0 map"

  def condition_row(assigns) do
    # No derived assigns, for the reason given in `query_group/1`: the
    # template reads `@condition["..."]` and looks the field's configuration
    # up inline, so a keystroke in the value re-renders the value input and
    # not the field and operator selects. Their options carry their own
    # `selected` for the same reason.
    ~H"""
    <div
      class={[
        "condition-row flex flex-wrap items-center gap-2 p-3 rounded-md border transition-colors cursor-grab active:cursor-grabbing",
        @condition["enabled"] != false &&
          "bg-gray-50 dark:bg-gray-800 border-gray-300 dark:border-gray-700 hover:border-gray-400 dark:hover:border-gray-600",
        @condition["enabled"] == false &&
          "bg-gray-100 dark:bg-gray-900 border-gray-300 dark:border-gray-800 opacity-60"
      ]}
      data-condition-index={@index}
      data-condition-path={@path}
      id={"condition-#{@path}-#{Map.get(@condition, "id", to_string(@index))}"}
    >
      <%!-- Drag handle (visual hint only — whole row is draggable) --%>
      <div
        class="drag-handle flex-shrink-0 text-gray-400 hover:text-gray-600 dark:text-gray-500 dark:hover:text-gray-300"
        title="Drag to reorder or move to another group"
      >
        <svg
          xmlns="http://www.w3.org/2000/svg"
          class="h-5 w-5"
          fill="none"
          viewBox="0 0 24 24"
          stroke="currentColor"
        >
          <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M4 8h16M4 16h16" />
        </svg>
      </div>

      <%!-- Enable/disable checkbox --%>
      <label
        class="flex-shrink-0 flex items-center cursor-pointer no-drag"
        title={
          if @condition["enabled"] != false,
            do: "Disable this condition",
            else: "Enable this condition"
        }
      >
        <input
          type="checkbox"
          checked={@condition["enabled"] != false}
          phx-click="toggle_condition_enabled"
          phx-value-path={@path}
          phx-value-index={@index}
          phx-target={@target}
          aria-label={
            if @condition["enabled"] != false,
              do: "Disable this condition",
              else: "Enable this condition"
          }
          class="rounded border-gray-300 text-blue-600 focus:ring-blue-500"
        />
      </label>

      <%!-- Field selector --%>
      <form
        id={"condition-field-form-#{@path}-#{@index}"}
        phx-change="update_condition_field"
        phx-submit="prevent_submit"
        phx-target={@target}
        class="flex-1 min-w-[120px] max-w-[180px]"
      >
        <input type="hidden" name="path" value={@path} />
        <input type="hidden" name="index" value={@index} />
        <select
          name="field"
          size="1"
          aria-label="Condition field"
          class="w-full h-9 px-1 rounded-md border-gray-400 dark:border-gray-600 bg-white dark:bg-gray-700 text-gray-900 dark:text-gray-100 focus:border-blue-500 focus:ring-blue-500 text-sm"
        >
          <option
            :for={{field_key, label, selected?} <- field_options(@fields, @condition["field"])}
            value={field_key}
            selected={selected?}
          >
            {label}
          </option>
        </select>
      </form>

      <%!-- Operator selector (hidden if only one operator) --%>
      <%= if length(operators(@fields, @condition["field"])) > 1 do %>
        <form
          id={"condition-operator-form-#{@path}-#{@index}"}
          phx-change="update_condition_operator"
          phx-submit="prevent_submit"
          phx-target={@target}
          class="flex-1 min-w-[100px] max-w-[150px]"
        >
          <input type="hidden" name="path" value={@path} />
          <input type="hidden" name="index" value={@index} />
          <select
            name="operator"
            size="1"
            aria-label="Condition operator"
            class="w-full h-9 px-1 rounded-md border-gray-400 dark:border-gray-600 bg-white dark:bg-gray-700 text-gray-900 dark:text-gray-100 focus:border-blue-500 focus:ring-blue-500 text-sm"
          >
            <option
              :for={
                {op, selected?} <-
                  operator_options(@fields, @condition["field"], @condition["operator"])
              }
              value={op}
              selected={selected?}
            >
              {QueryBuilder.operator_label(op)}
            </option>
          </select>
        </form>
      <% end %>

      <%!-- Value input --%>
      <%= if field_type(@fields, @condition["field"]) == :json and operator(@condition["operator"]) in ["eq", "not_eq"] do %>
        <%!-- Two-field input for headers/query_params with eq/not_eq --%>
        <form
          id={"condition-value-kv-form-#{@path}-#{@index}"}
          phx-change="update_condition_value"
          phx-submit="advanced_search"
          phx-target={@target}
          class="flex-1 min-w-[200px]"
        >
          <input type="hidden" name="path" value={@path} />
          <input type="hidden" name="index" value={@index} />
          <div class="flex flex-wrap gap-2 items-center">
            <input
              type="text"
              name="key"
              aria-label="Condition key"
              value={condition_value(@condition["value"], "key", "")}
              placeholder="Key (optional)"
              class="flex-1 min-w-[100px] max-w-[150px] h-9 px-2 rounded-md border-gray-400 dark:border-gray-600 bg-white dark:bg-gray-700 text-gray-900 dark:text-gray-100 focus:border-blue-500 focus:ring-blue-500 text-sm"
            />
            <span class="flex-shrink-0 text-gray-500 dark:text-gray-300">=</span>
            <input
              type="text"
              name="value_field"
              aria-label="Condition value"
              value={condition_value(@condition["value"], "value", @condition["value"] || "")}
              placeholder="Value (optional)"
              class="flex-1 min-w-[100px] max-w-[150px] h-9 px-2 rounded-md border-gray-400 dark:border-gray-600 bg-white dark:bg-gray-700 text-gray-900 dark:text-gray-100 focus:border-blue-500 focus:ring-blue-500 text-sm"
            />
          </div>
        </form>
      <% else %>
        <%= if field_type(@fields, @condition["field"]) == :enum do %>
          <%= if operator(@condition["operator"]) in ["in", "not_in"] do %>
            <%!-- Multi-select for 'in' and 'not_in' operators --%>
            <form
              id={"condition-value-multi-form-#{@path}-#{@index}"}
              phx-change="update_condition_value"
              phx-submit="prevent_submit"
              phx-target={@target}
              class="flex-1 min-w-[120px] max-w-[200px]"
            >
              <input type="hidden" name="path" value={@path} />
              <input type="hidden" name="index" value={@index} />
              <select
                name="value[]"
                multiple
                aria-label="Condition values"
                class="w-full rounded-md border-gray-400 dark:border-gray-600 bg-white dark:bg-gray-700 text-gray-900 dark:text-gray-100 focus:border-blue-500 focus:ring-blue-500 text-sm"
                size="3"
              >
                <option
                  :for={val <- field_config(@fields, @condition["field"])[:values] || []}
                  value={val}
                  selected={val in parse_multi_value(@condition["value"] || "")}
                >
                  {Map.get(field_config(@fields, @condition["field"])[:value_labels] || %{}, val, val)}
                </option>
              </select>
            </form>
          <% else %>
            <%!-- Single-select for 'eq' and 'not_eq' operators --%>
            <form
              id={"condition-value-select-form-#{@path}-#{@index}"}
              phx-change="update_condition_value"
              phx-submit="prevent_submit"
              phx-target={@target}
              class="flex-1 min-w-[120px] max-w-[200px]"
            >
              <input type="hidden" name="path" value={@path} />
              <input type="hidden" name="index" value={@index} />
              <select
                name="value"
                size="1"
                aria-label="Condition value"
                class="w-full h-9 px-1 rounded-md border-gray-400 dark:border-gray-600 bg-white dark:bg-gray-700 text-gray-900 dark:text-gray-100 focus:border-blue-500 focus:ring-blue-500 text-sm"
              >
                <option value="">Select...</option>
                <option
                  :for={val <- field_config(@fields, @condition["field"])[:values] || []}
                  value={val}
                  selected={val == (@condition["value"] || "")}
                >
                  {Map.get(field_config(@fields, @condition["field"])[:value_labels] || %{}, val, val)}
                </option>
              </select>
            </form>
          <% end %>
        <% else %>
          <%!-- Text/Number input --%>
          <form
            id={"condition-value-text-form-#{@path}-#{@index}"}
            phx-change="update_condition_value"
            phx-submit="advanced_search"
            phx-target={@target}
            class="flex-1 min-w-[120px]"
          >
            <input type="hidden" name="path" value={@path} />
            <input type="hidden" name="index" value={@index} />
            <input
              type={
                if field_type(@fields, @condition["field"]) == :integer, do: "number", else: "text"
              }
              name="value"
              aria-label="Condition value"
              value={condition_value(@condition["value"], "value", @condition["value"] || "")}
              placeholder={
                get_placeholder(
                  field_type(@fields, @condition["field"]),
                  operator(@condition["operator"])
                )
              }
              class="w-full h-9 px-2 rounded-md border-gray-400 dark:border-gray-600 bg-white dark:bg-gray-700 text-gray-900 dark:text-gray-100 focus:border-blue-500 focus:ring-blue-500 text-sm"
            />
          </form>
        <% end %>
      <% end %>

      <%!-- Remove button --%>
      <button
        type="button"
        phx-click="remove_condition"
        phx-value-path={@path}
        phx-value-index={@index}
        phx-target={@target}
        class="flex-shrink-0 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300 p-1"
        title="Remove condition"
        aria-label="Remove condition"
      >
        <svg class="w-5 h-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
          <path
            stroke-linecap="round"
            stroke-linejoin="round"
            stroke-width="2"
            d="M6 18L18 6M6 6l12 12"
          />
        </svg>
      </button>
    </div>
    """
  end

  @doc """
  Renders include/exclude filter buttons for a field value.

  ## Attributes

    * `field` - The field name (e.g., "url", "method")
    * `value` - The value to filter on
    * `key` - Optional key for headers/query_params (e.g., header name)
    * `event` - Optional event name (default: "add_filter")
  """
  attr :field, :string, required: true
  attr :value, :string, required: true
  attr :key, :string, default: nil
  attr :event, :string, default: "add_filter"

  def filter_buttons(assigns) do
    # Determine the appropriate operators based on field type
    # URL joins the bodies on the contains pair: the button carries the
    # display URL (query string stripped) and `contains` on a URL is the
    # path-only match, so the condition finds exactly the row it came from.
    # `equals` compared the stripped value against the full stored URL and
    # could never match an exchange that had a query string.
    {include_op, exclude_op} =
      case assigns.field do
        field when field in ["request_body", "response_body", "url"] ->
          {"contains", "not_contains"}

        _ ->
          {"eq", "not_eq"}
      end

    assigns = assign(assigns, include_op: include_op, exclude_op: exclude_op)

    ~H"""
    <div class="flex items-center gap-1">
      <button
        type="button"
        phx-click={@event}
        phx-value-field={@field}
        phx-value-filter-key={if @key, do: @key, else: ""}
        phx-value-filter-value={@value}
        phx-value-operator={@include_op}
        class="inline-flex items-center p-1 text-gray-700 hover:text-gray-900 dark:text-gray-300 dark:hover:text-gray-100 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
        title={"Include: add filter for this #{@field}"}
      >
        <.icon name="hero-magnifying-glass-plus" class="w-4 h-4" />
      </button>
      <button
        type="button"
        phx-click={@event}
        phx-value-field={@field}
        phx-value-filter-key={if @key, do: @key, else: ""}
        phx-value-filter-value={@value}
        phx-value-operator={@exclude_op}
        class="inline-flex items-center p-1 text-gray-700 hover:text-gray-900 dark:text-gray-300 dark:hover:text-gray-100 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
        title={"Exclude: add NOT filter for this #{@field}"}
      >
        <.icon name="hero-magnifying-glass-minus" class="w-4 h-4" />
      </button>
    </div>
    """
  end

  # Field-configuration lookups for `condition_row/1`, called inline so they
  # re-run only when `@fields` or the condition's field changes.
  defp field_config(fields, field),
    do: Map.get(fields, field || "url", %{operators: [], type: :string})

  defp field_type(fields, field), do: field_config(fields, field)[:type] || :string
  defp operators(fields, field), do: field_config(fields, field)[:operators] || []
  defp operator(op), do: op || "contains"

  # By label: the catalogue is a map, and a map of more than 32 keys
  # iterates in hash order, which put the picker in no order a reader could
  # follow.
  defp field_options(fields, field) do
    fields
    |> Enum.sort_by(fn {_key, info} -> String.downcase(info.label) end)
    |> Enum.map(fn {key, info} -> {key, info.label, key == (field || "url")} end)
  end

  defp operator_options(fields, field, op) do
    for o <- operators(fields, field), o = to_string(o), do: {o, o == operator(op)}
  end

  # A key/value condition holds a map; any other holds the value itself.
  defp condition_value(value, key, _fallback) when is_map(value), do: Map.get(value, key, "")
  defp condition_value(_value, _key, fallback), do: fallback

  # Helper function to build group path
  defp build_group_path("", idx), do: "groups.#{idx}"
  defp build_group_path(path, idx), do: "#{path}.groups.#{idx}"

  # Helper function to parse multi-value (comma-separated or list)
  defp parse_multi_value(value) when is_list(value), do: value

  defp parse_multi_value(value) when is_binary(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_multi_value(_), do: []

  # Helper function to get placeholder text based on field type and operator
  defp get_placeholder(:string, "contains"), do: "Enter text to search for..."
  defp get_placeholder(:string, "not_contains"), do: "Enter text to exclude..."
  defp get_placeholder(:string, "eq"), do: "Enter exact value..."
  defp get_placeholder(:string, "starts_with"), do: "Starts with..."
  defp get_placeholder(:string, "ends_with"), do: "Ends with..."
  defp get_placeholder(:integer, "in"), do: "Enter values separated by commas"
  defp get_placeholder(:integer, "not_in"), do: "Enter values separated by commas"
  defp get_placeholder(:integer, _), do: "Enter number..."
  defp get_placeholder(:json, _), do: "Enter search text..."
  defp get_placeholder(:text, _), do: "Enter text to search..."
  defp get_placeholder(_, _), do: "Enter value..."
end

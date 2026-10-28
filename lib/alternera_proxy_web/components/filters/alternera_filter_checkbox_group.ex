defmodule AlterneraProxyWeb.Filters.AlterneraFilterCheckboxGroup do
  @moduledoc """
  Reusable checkbox group component for filters.

  ## Examples

      # HTTP methods checkbox group
      <.alternera_filter_checkbox_group
        label="Methods"
        name="filters[methods][]"
        options={["GET", "POST", "PUT", "DELETE", "PATCH", "OPTIONS", "HEAD", "CONNECT"]}
        selected={@filters["methods"] || []}
      />

      # Custom options with labels
      <.alternera_filter_checkbox_group
        label="Categories"
        name="filters[categories][]"
        options={[
          {"API Calls", "api"},
          {"Static Assets", "static"},
          {"Webhooks", "webhooks"}
        ]}
        selected={@filters["categories"] || []}
      />

      # With custom height
      <.alternera_filter_checkbox_group
        label="Tags"
        name="filters[tags][]"
        options={@tag_list}
        selected={@filters["tags"] || []}
        max_height="12rem"
      />
  """
  use Phoenix.Component

  import AlterneraProxyWeb.Filters.FilterField, only: [id_from_name: 1]

  attr :label, :string, required: true, doc: "Checkbox group label"
  attr :name, :string, required: true, doc: "Checkbox name attribute (e.g., 'filters[methods][]')"

  attr :options, :list,
    required: true,
    doc: "List of options (strings) or {label, value} tuples"

  attr :selected, :list, default: [], doc: "List of currently selected values"
  attr :max_height, :string, default: "7.5rem", doc: "Maximum height for scrollable area"
  attr :class, :string, default: "", doc: "Additional CSS classes for container"

  attr :id, :string,
    default: nil,
    doc:
      "DOM id stem for the group — derived from the name when omitted, so the group label names it"

  attr :rest, :global, doc: "Additional HTML attributes"

  def alternera_filter_checkbox_group(assigns) do
    # No derived assigns, and each box carries its own `checked?`: see
    # `AlterneraFilterSelect.alternera_filter_select/1`.
    ~H"""
    <div class={["row-span-2", @class]}>
      <label
        id={group_id(@id, @name) <> "-label"}
        class={[
          "block text-sm font-medium mb-2",
          if(is_list(@selected) and @selected != [],
            do: "text-amber-700 dark:text-amber-400",
            else: "text-gray-700 dark:text-gray-300"
          )
        ]}
      >
        {@label}
      </label>
      <%!-- Hidden input to ensure empty array is sent when no checkboxes are checked --%>
      <input type="hidden" name={String.replace(@name, "[]", "")} value="" />
      <div
        id={group_id(@id, @name)}
        role="group"
        aria-labelledby={group_id(@id, @name) <> "-label"}
        class={[
          "space-y-2 overflow-y-auto border border-gray-300 rounded-md p-2 bg-white dark:bg-gray-700 dark:border-gray-600"
        ]}
        style={"max-height: #{@max_height}"}
        {@rest}
      >
        <label
          :for={{label, value, checked?} <- checkbox_states(@options, @selected)}
          class="flex items-center space-x-2 text-sm"
        >
          <input
            type="checkbox"
            name={@name}
            value={value}
            checked={checked?}
            class="rounded text-blue-600 focus:ring-blue-500"
          />
          <span class="text-gray-700 dark:text-gray-300">{label}</span>
        </label>
      </div>
    </div>
    """
  end

  defp group_id(id, name), do: id || id_from_name(name)

  # A bare option is its own label.
  defp checkbox_states(options, selected) do
    selected = if is_list(selected), do: selected, else: []

    Enum.map(options, fn
      {label, value} -> {label, value, value in selected}
      value when is_binary(value) -> {value, value, value in selected}
    end)
  end
end

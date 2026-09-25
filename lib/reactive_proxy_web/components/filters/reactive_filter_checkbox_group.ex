defmodule ReactiveProxyWeb.Filters.ReactiveFilterCheckboxGroup do
  @moduledoc """
  Reusable checkbox group component for filters.

  ## Examples

      # HTTP methods checkbox group
      <.reactive_filter_checkbox_group
        label="Methods"
        name="filters[methods][]"
        options={["GET", "POST", "PUT", "DELETE", "PATCH", "OPTIONS", "HEAD", "CONNECT"]}
        selected={@filters["methods"] || []}
      />

      # Custom options with labels
      <.reactive_filter_checkbox_group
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
      <.reactive_filter_checkbox_group
        label="Tags"
        name="filters[tags][]"
        options={@tag_list}
        selected={@filters["tags"] || []}
        max_height="12rem"
      />
  """
  use Phoenix.Component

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

  def reactive_filter_checkbox_group(assigns) do
    assigns =
      assigns
      |> assign(:active?, is_list(assigns.selected) and assigns.selected != [])
      |> assign(:group_id, assigns.id || id_from_name(assigns.name))

    ~H"""
    <div class={["row-span-2", @class]}>
      <label
        id={@group_id <> "-label"}
        class={[
          "block text-sm font-medium mb-2",
          if(@active?,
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
        id={@group_id}
        role="group"
        aria-labelledby={@group_id <> "-label"}
        class={[
          "space-y-2 overflow-y-auto border border-gray-300 rounded-md p-2 bg-white dark:bg-gray-700 dark:border-gray-600"
        ]}
        style={"max-height: #{@max_height}"}
        {@rest}
      >
        <%= for option <- @options do %>
          <%= case option do %>
            <% {label, value} -> %>
              <label class="flex items-center space-x-2 text-sm">
                <input
                  type="checkbox"
                  name={@name}
                  value={value}
                  checked={value in @selected}
                  class="rounded text-blue-600 focus:ring-blue-500"
                />
                <span class="text-gray-700 dark:text-gray-300">{label}</span>
              </label>
            <% value when is_binary(value) -> %>
              <label class="flex items-center space-x-2 text-sm">
                <input
                  type="checkbox"
                  name={@name}
                  value={value}
                  checked={is_list(@selected) && value in @selected}
                  class="rounded text-blue-600 focus:ring-blue-500"
                />
                <span class="text-gray-700 dark:text-gray-300">{value}</span>
              </label>
          <% end %>
        <% end %>
      </div>
    </div>
    """
  end

  # Each checkbox is wrapped by its own <label>, so the individual boxes already
  # have accessible names. The group heading is a bare <label> pointing at
  # nothing — it names the set, not one control, so it is tied to the
  # container with role="group" + aria-labelledby rather than a `for`.
  defp id_from_name(name) do
    suffix = name |> String.replace(~r/[^A-Za-z0-9_-]+/, "-") |> String.trim("-")
    "filter-" <> suffix
  end
end

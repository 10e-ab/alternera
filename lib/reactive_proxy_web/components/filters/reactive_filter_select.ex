defmodule ReactiveProxyWeb.Filters.ReactiveFilterSelect do
  @moduledoc """
  Reusable select/dropdown component for filters.

  ## Examples

      # Basic select with options list
      <.reactive_filter_select
        label="Protocol"
        name="filters[protocol]"
        value={@filters["protocol"]}
        options={[
          {"All", ""},
          {"HTTP/1.x", "http1"},
          {"HTTP/2", "http2"}
        ]}
      />

      # With prompt option (All)
      <.reactive_filter_select
        label="Status"
        name="filters[status]"
        value={@filters["status"]}
        prompt="All Statuses"
        options={[
          {"Success (2xx)", "2xx"},
          {"Client Error (4xx)", "4xx"},
          {"Server Error (5xx)", "5xx"}
        ]}
      />

      # Custom class
      <.reactive_filter_select
        label="Category"
        name="filters[category]"
        value={@filters["category"]}
        options={@category_options}
        class="col-span-2"
      />
  """
  use Phoenix.Component

  import ReactiveProxyWeb.Filters.FilterField, only: [active?: 2, id_from_name: 1]

  attr :label, :string, required: true, doc: "Select label text"
  attr :name, :string, required: true, doc: "Select name attribute (e.g., 'filters[protocol]')"

  attr :id, :string,
    default: nil,
    doc:
      "DOM id for the select — derived from the name when omitted, so the label can point at it"

  attr :value, :string, default: "", doc: "Currently selected value"

  attr :options, :list,
    required: true,
    doc: "List of {label, value} tuples or keyword list"

  attr :prompt, :string, default: nil, doc: "Prompt option text (e.g., 'All', 'Select...')"
  attr :class, :string, default: "", doc: "Additional CSS classes for container"

  attr :default, :string,
    default: "",
    doc:
      "Default value — when @value differs, the label is highlighted to indicate an active filter"

  attr :rest, :global, doc: "Additional HTML attributes"

  def reactive_filter_select(assigns) do
    # No derived assigns here. A function component gets a fresh assigns map
    # on every call, so `assign/3` never finds the key and marks it changed:
    # the label's `for`, the select's `id` and the label colour were re-sent
    # on every render of the form around it, a keystroke in another field
    # included. As expressions over `@id`, `@name`, `@value` and `@default`
    # they move only when those do. The options carry their own `selected?`
    # for the same reason: reading `@value` in the loop re-sent every
    # option's label whenever the value changed.
    ~H"""
    <div class={@class}>
      <label
        for={@id || id_from_name(@name)}
        class={[
          "block text-sm font-medium mb-2",
          if(active?(@value, @default),
            do: "text-amber-700 dark:text-amber-400",
            else: "text-gray-700 dark:text-gray-300"
          )
        ]}
      >
        {@label}
      </label>
      <select
        id={@id || id_from_name(@name)}
        name={@name}
        class="w-full h-[38px] px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
        {@rest}
      >
        <%= if @prompt do %>
          <option value="" selected={@value == ""}>{@prompt}</option>
        <% end %>
        <option
          :for={{label, opt_value, selected?} <- option_states(@options, @value)}
          value={opt_value}
          selected={selected?}
        >
          {label}
        </option>
      </select>
    </div>
    """
  end

  # A bare option is its own label.
  defp option_states(options, value) do
    Enum.map(options, fn
      {label, opt_value} -> {label, opt_value, value == opt_value}
      option -> {option, option, value == option}
    end)
  end
end

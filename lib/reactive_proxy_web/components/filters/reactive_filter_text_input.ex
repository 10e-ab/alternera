defmodule ReactiveProxyWeb.Filters.ReactiveFilterTextInput do
  @moduledoc """
  Reusable text input component for filters.

  ## Examples

      # Basic filter input
      <.reactive_filter_text_input
        label="URL"
        name="filters[url]"
        value={@filters["url"]}
        placeholder="Search URL..."
      />

      # With default empty string
      <.reactive_filter_text_input
        label="Body"
        name="filters[body]"
        value={@filters["body"] || ""}
        placeholder="Search body... (use | for OR)"
      />

      # Custom styling
      <.reactive_filter_text_input
        label="Query"
        name="filters[query]"
        value={@filters["query"]}
        placeholder="Enter query..."
        class="col-span-2"
      />
  """
  use Phoenix.Component

  import ReactiveProxyWeb.Filters.FilterField, only: [active?: 2, id_from_name: 1]

  attr :label, :string, required: true, doc: "Input label text"
  attr :name, :string, required: true, doc: "Input name attribute (e.g., 'filters[url]')"
  attr :value, :string, default: "", doc: "Input value"
  attr :placeholder, :string, default: "", doc: "Placeholder text"
  attr :type, :string, default: "text", doc: "Input type (text, number, datetime-local, etc.)"
  attr :min, :string, default: nil, doc: "Minimum value for number/date inputs"
  attr :max, :string, default: nil, doc: "Maximum value for number/date inputs"
  attr :step, :string, default: nil, doc: "Step value for number inputs"
  attr :class, :string, default: "", doc: "Additional CSS classes for container"
  attr :error, :string, default: nil, doc: "Validation error message displayed below the input"

  attr :default, :string,
    default: "",
    doc:
      "Default value — when @value differs, the label is highlighted to indicate an active filter"

  attr :id, :string,
    default: nil,
    doc: "DOM id for the input — derived from the name when omitted, so the label can point at it"

  attr :rest, :global, doc: "Additional HTML attributes"

  def reactive_filter_text_input(assigns) do
    # No derived assigns: see `ReactiveProxyWeb.Filters.FilterField`.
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
      <div class="relative">
        <input
          id={@id || id_from_name(@name)}
          type={@type}
          name={@name}
          value={@value}
          placeholder={@placeholder}
          min={@min}
          max={@max}
          step={@step}
          class={[
            "w-full h-[38px] px-3 py-2 text-sm border rounded-md focus:outline-none focus:ring-2 dark:bg-gray-700 dark:text-white",
            if(@error,
              do: "border-red-500 focus:ring-red-500 dark:border-red-500",
              else: "border-gray-300 focus:ring-blue-500 dark:border-gray-600"
            )
          ]}
          {@rest}
        />
        <p
          :if={@error}
          class="absolute top-full left-0 mt-0.5 text-xs text-red-600 dark:text-red-400 whitespace-nowrap z-10"
        >
          {@error}
        </p>
      </div>
    </div>
    """
  end
end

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
    assigns =
      assigns
      |> assign(:active?, assigns.value not in [nil, "", assigns.default])
      |> assign(:input_id, assigns.id || id_from_name(assigns.name))

    ~H"""
    <div class={@class}>
      <label
        for={@input_id}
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
      <div class="relative">
        <input
          id={@input_id}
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

  # The label sits above the input rather than wrapping it, so without an id to
  # tie the two together the input has no accessible name — a screen reader
  # announces "edit text" and nothing else, and a test cannot address the field
  # by its label. Callers that render the same filter twice on one page pass
  # their own id. Mirrors `ReactiveFilterSelect.id_from_name/1`.
  defp id_from_name(name) do
    suffix = name |> String.replace(~r/[^A-Za-z0-9_-]+/, "-") |> String.trim("-")
    "filter-" <> suffix
  end
end

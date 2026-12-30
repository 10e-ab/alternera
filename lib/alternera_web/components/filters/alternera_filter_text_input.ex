defmodule AlterneraWeb.Filters.AlterneraFilterTextInput do
  @moduledoc """
  Reusable text input component for filters.

  ## Examples

      # Basic filter input
      <.alternera_filter_text_input
        label="URL"
        name="filters[url]"
        value={@filters["url"]}
        placeholder="Search URL..."
      />

      # With default empty string
      <.alternera_filter_text_input
        label="Body"
        name="filters[body]"
        value={@filters["body"] || ""}
        placeholder="Search body... (use | for OR)"
      />

      # Free text with values offered as the user types
      <.alternera_filter_text_input
        label="Pipeline"
        name="filters[pipeline]"
        value={@filters["pipeline"]}
        suggestions={["Any pipeline" | @pipeline_names]}
      />

      # Custom styling
      <.alternera_filter_text_input
        label="Query"
        name="filters[query]"
        value={@filters["query"]}
        placeholder="Enter query..."
        class="col-span-2"
      />
  """
  use Phoenix.Component

  import AlterneraWeb.Filters.FilterField, only: [active?: 2, id_from_name: 1]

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

  attr :suggestions, :list,
    default: [],
    doc: """
    Values offered as the user types (a `<datalist>`): the field stays free
    text, so a part of a value is a filter too
    """

  attr :compact, :boolean,
    default: false,
    doc:
      "one line in a toolbar (`ListToolbar`): the label is for a screen reader only, so the " <>
        "placeholder or the first option says what the field is, and an active filter shows " <>
        "on the field's border"

  attr :rest, :global, doc: "Additional HTML attributes"

  def alternera_filter_text_input(assigns) do
    # No derived assigns: see `AlterneraWeb.Filters.FilterField`.
    ~H"""
    <div class={@class}>
      <label
        for={@id || id_from_name(@name)}
        class={[
          if(@compact, do: "sr-only", else: "block text-sm font-medium mb-2"),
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
          list={@suggestions != [] && (@id || id_from_name(@name)) <> "-suggestions"}
          autocomplete={@suggestions != [] && "off"}
          class={[
            if(@compact,
              do: "alternera-input-sm w-full",
              else: "alternera-input w-full h-[38px] text-sm"
            ),
            @compact && active?(@value, @default) && "border-amber-500 dark:border-amber-500",
            @error && "alternera-input-error"
          ]}
          {@rest}
        />
        <datalist :if={@suggestions != []} id={(@id || id_from_name(@name)) <> "-suggestions"}>
          <option :for={value <- @suggestions} value={value} />
        </datalist>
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

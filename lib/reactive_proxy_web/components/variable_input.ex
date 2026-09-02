defmodule ReactiveProxyWeb.Components.VariableInput do
  @moduledoc """
  Input component for values that may contain variable references.

  Features:
  - Password-style hidden input for sensitive fields
  - Visibility toggle
  - Autocomplete dropdown for {{VARIABLE}} references
  - Visual indicator when value contains variables
  """

  use Phoenix.Component
  alias Phoenix.HTML.Form
  alias Phoenix.LiveView.JS
  import ReactiveProxyWeb.CoreComponents, only: [icon: 1]

  # Accepts either a Phoenix.HTML.FormField or a simple map with :id, :name, :value keys
  attr :field, :any, default: nil, doc: "Phoenix.HTML.FormField struct"
  attr :name, :string, default: nil, doc: "Input name (alternative to field)"
  attr :id, :string, default: nil, doc: "Input ID (alternative to field)"
  attr :value, :any, default: nil, doc: "Input value (alternative to field)"
  attr :label, :string, default: nil
  attr :placeholder, :string, default: "Enter value or {{VARIABLE}}"
  attr :variables, :list, default: [], doc: "Available variables for autocomplete"
  attr :is_sensitive, :boolean, default: false, doc: "Hide value by default"
  attr :required, :boolean, default: false, doc: "Whether the field is required"
  attr :class, :string, default: ""
  attr :rest, :global

  def variable_input(assigns) do
    # Normalize field access - support both FormField and direct attributes
    assigns =
      if assigns.field do
        assigns
        |> assign(:field_id, assigns.field.id)
        |> assign(:field_name, assigns.field.name)
        |> assign(:field_value, assigns.field.value)
      else
        assigns
        |> assign(:field_id, assigns.id)
        |> assign(:field_name, assigns.name)
        |> assign(:field_value, assigns.value)
      end

    ~H"""
    <div
      class="relative"
      id={"variable-input-#{@field_id}"}
      phx-hook="VariableInput"
      data-variables={Jason.encode!(Enum.map(@variables, &variable_to_json/1))}
    >
      <label :if={@label} class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
        {@label}
      </label>

      <div class="relative">
        <input
          type={if @is_sensitive, do: "password", else: "text"}
          name={@field_name}
          id={@field_id}
          value={normalize_value(@field_value)}
          placeholder={@placeholder}
          required={@required}
          class={[
            "block w-full rounded-lg pr-20",
            "border-gray-300 dark:border-gray-600",
            "focus:border-blue-500 focus:ring-blue-500",
            "dark:bg-gray-800 dark:text-white",
            has_variable?(@field_value) &&
              "border-purple-400 dark:border-purple-500 bg-purple-50 dark:bg-purple-900/20",
            @class
          ]}
          autocomplete="off"
          {@rest}
        />

        <%!-- Variable indicator badge --%>
        <div
          :if={has_variable?(@field_value)}
          class="absolute inset-y-0 right-12 flex items-center pr-2"
        >
          <span class="inline-flex items-center gap-1 px-2 py-0.5 rounded text-xs font-medium bg-purple-100 text-purple-800 dark:bg-purple-900 dark:text-purple-200">
            <.icon name="hero-variable" class="w-3 h-3" /> VAR
          </span>
        </div>

        <%!-- Visibility toggle for sensitive fields --%>
        <button
          :if={@is_sensitive}
          type="button"
          class="absolute inset-y-0 right-0 flex items-center pr-3 text-gray-400 hover:text-gray-600"
          phx-click={toggle_visibility(@field_id)}
        >
          <span id={"#{@field_id}-eye"} class="hidden">
            <.icon name="hero-eye" class="w-5 h-5" />
          </span>
          <span id={"#{@field_id}-eye-slash"}>
            <.icon name="hero-eye-slash" class="w-5 h-5" />
          </span>
        </button>

        <%!-- Autocomplete dropdown --%>
        <div
          id={"#{@field_id}-autocomplete"}
          class="hidden absolute z-50 mt-1 w-full bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded-lg shadow-lg max-h-48 overflow-y-auto"
        >
          <div
            :for={var <- @variables}
            class="variable-option px-4 py-2 hover:bg-gray-100 dark:hover:bg-gray-700 cursor-pointer border-b border-gray-100 dark:border-gray-700 last:border-b-0"
          >
            <button type="button" class="w-full text-left" data-key={var.key}>
              <div class="flex items-center justify-between">
                <span class="font-mono text-sm text-purple-600 dark:text-purple-400">
                  {"{{#{var.key}}}"}
                </span>
                <span :if={var.is_secret} class="text-xs text-gray-400">
                  <.icon name="hero-key" class="w-3 h-3" />
                </span>
              </div>
              <div :if={var.description} class="text-xs text-gray-500 mt-0.5 truncate">
                {var.description}
              </div>
              <div
                :if={not var.is_secret and var.preview}
                class="text-xs text-gray-400 mt-0.5 truncate"
              >
                = {var.preview}
              </div>
            </button>
          </div>

          <div
            :if={@variables == []}
            class="px-4 py-2 text-sm text-gray-500 dark:text-gray-300"
          >
            No variables available
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp normalize_value(nil), do: ""
  defp normalize_value(value) when is_binary(value), do: value
  defp normalize_value(value), do: Form.normalize_value("text", value)

  defp has_variable?(nil), do: false
  defp has_variable?(value) when is_binary(value), do: String.contains?(value, "{{")
  defp has_variable?(_), do: false

  defp variable_to_json(var) when is_map(var) do
    %{
      key: Map.get(var, :key) || Map.get(var, "key"),
      description: Map.get(var, :description) || Map.get(var, "description"),
      is_secret: Map.get(var, :is_secret) || Map.get(var, "is_secret") || false,
      preview: if(Map.get(var, :is_secret), do: nil, else: truncate_value(Map.get(var, :value)))
    }
  end

  defp truncate_value(nil), do: nil

  defp truncate_value(value) when is_binary(value) and byte_size(value) > 30 do
    String.slice(value, 0, 30) <> "..."
  end

  defp truncate_value(value), do: value

  defp toggle_visibility(field_id) do
    JS.toggle_class("hidden", to: "##{field_id}-eye")
    |> JS.toggle_class("hidden", to: "##{field_id}-eye-slash")
    |> JS.dispatch("toggle-visibility", to: "##{field_id}")
  end
end

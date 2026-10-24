defmodule ReactiveProxyWeb.Components.VariableInput do
  @moduledoc """
  Input component for values that may contain variable references.

  Features:
  - Password-style hidden input for sensitive fields
  - Visibility toggle
  - Suggestions for {{VARIABLE}} references (`<.suggest_input>` in
    `"variable"` mode: typing `{{` offers the variables)
  - Visual indicator when value contains variables
  """

  use Phoenix.Component
  alias Phoenix.HTML.Form
  alias Phoenix.LiveView.JS
  import ReactiveProxyWeb.CoreComponents, only: [icon: 1]
  import ReactiveProxyWeb.Components.SuggestInput, only: [suggest_input: 1]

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
    <div id={"variable-input-#{@field_id}"}>
      <label :if={@label} class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
        {@label}
      </label>

      <.suggest_input
        type={if @is_sensitive, do: "password", else: "text"}
        id={@field_id}
        name={@field_name}
        value={normalize_value(@field_value)}
        suggestions={Enum.map(@variables, &variable_option/1)}
        mode="variable"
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
        {@rest}
      >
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
      </.suggest_input>
    </div>
    """
  end

  defp normalize_value(nil), do: ""
  defp normalize_value(value) when is_binary(value), do: value
  defp normalize_value(value), do: Form.normalize_value("text", value)

  defp has_variable?(nil), do: false
  defp has_variable?(value) when is_binary(value), do: String.contains?(value, "{{")
  defp has_variable?(_), do: false

  # A variable as a suggestion: `{{KEY}}` over one line of what it is, its
  # description and, unless it is a secret, the start of its value.
  defp variable_option(var) when is_map(var) do
    key = Map.get(var, :key) || Map.get(var, "key")
    secret? = Map.get(var, :is_secret) || Map.get(var, "is_secret") || false
    preview = truncate_value(Map.get(var, :value) || Map.get(var, "value"))

    shown =
      cond do
        secret? -> "secret"
        preview -> "= #{preview}"
        true -> nil
      end

    description =
      [Map.get(var, :description) || Map.get(var, "description"), shown]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" · ")

    %{value: key, label: "{{#{key}}}", description: description}
  end

  defp truncate_value(nil), do: nil

  defp truncate_value(value) when is_binary(value) and byte_size(value) > 30 do
    String.slice(value, 0, 30) <> "..."
  end

  defp truncate_value(value), do: value

  defp toggle_visibility(field_id) do
    JS.toggle_class("hidden", to: "##{field_id}-eye")
    |> JS.toggle_class("hidden", to: "##{field_id}-eye-slash")
    |> JS.toggle_attribute({"type", "text", "password"}, to: "##{field_id}")
  end
end

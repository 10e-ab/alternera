defmodule AlterneraProxyWeb.AlterneraInfoCard do
  @moduledoc """
  Reusable info card component displaying an icon, label, and value.

  Common pattern for displaying stats, settings, or metadata in a card format.

  ## Examples

      # Simple info card
      <.alternera_info_card
        icon="hero-users"
        label="Total Users"
        value="1,234"
      />

      # With color variant
      <.alternera_info_card
        icon="hero-check-circle"
        label="Active Sessions"
        value="42"
        color="green"
      />

      # With custom content using slot
      <.alternera_info_card icon="hero-clock" label="Last Updated">
        <%= @last_updated %>
      </.alternera_info_card>

      # Clickable card
      <.alternera_info_card
        icon="hero-cog"
        label="Settings"
        value="Configure"
        phx-click="show_settings"
        clickable
      />
  """
  use Phoenix.Component
  import AlterneraProxyWeb.CoreComponents, only: [icon: 1]

  attr :icon, :string, required: true, doc: "Hero icon name (e.g., 'hero-users')"
  attr :label, :string, required: true, doc: "Card label/title"
  attr :value, :string, default: nil, doc: "Card value (if not using slot)"

  attr :color, :string,
    default: "gray",
    doc: "Color variant: gray, blue, green, red, purple, indigo"

  attr :clickable, :boolean, default: false, doc: "Make the card clickable/hoverable"
  attr :class, :string, default: "", doc: "Additional CSS classes"
  attr :rest, :global, doc: "Additional HTML attributes (phx-click, etc.)"
  slot :inner_block, doc: "Custom value content"

  def alternera_info_card(assigns) do
    ~H"""
    <div
      class={[
        "rounded-lg p-4 transition-colors",
        background_classes(@color),
        @clickable && "cursor-pointer hover:bg-opacity-80",
        @class
      ]}
      {@rest}
    >
      <div class="flex items-center gap-3">
        <div class={[
          "flex-shrink-0 p-2 rounded-lg",
          icon_background_classes(@color)
        ]}>
          <.icon name={@icon} class={"w-6 h-6 #{icon_color_classes(@color)}"} />
        </div>
        <div class="flex-1 min-w-0">
          <p class={[
            "text-sm font-medium",
            label_color_classes(@color)
          ]}>
            {@label}
          </p>
          <p class={[
            "text-lg font-semibold truncate",
            value_color_classes(@color)
          ]}>
            <%= if @value do %>
              {@value}
            <% else %>
              {render_slot(@inner_block)}
            <% end %>
          </p>
        </div>
      </div>
    </div>
    """
  end

  defp background_classes(color) do
    case color do
      "blue" ->
        "bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-blue-500"

      "green" ->
        "bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-green-500"

      "red" ->
        "bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-red-500"

      "purple" ->
        "bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-purple-500"

      "indigo" ->
        "bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-indigo-500"

      "yellow" ->
        "bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-yellow-500"

      _ ->
        "bg-gray-50 dark:bg-gray-800"
    end
  end

  defp icon_background_classes(color) do
    case color do
      "blue" -> "bg-blue-100 dark:bg-blue-800/30"
      "green" -> "bg-green-100 dark:bg-green-800/30"
      "red" -> "bg-red-100 dark:bg-red-800/30"
      "purple" -> "bg-purple-100 dark:bg-purple-800/30"
      "indigo" -> "bg-indigo-100 dark:bg-indigo-800/30"
      "yellow" -> "bg-yellow-100 dark:bg-yellow-800/30"
      _ -> "bg-gray-200 dark:bg-gray-700"
    end
  end

  defp icon_color_classes(color) do
    case color do
      "blue" -> "text-blue-600 dark:text-blue-400"
      "green" -> "text-green-600 dark:text-green-400"
      "red" -> "text-red-600 dark:text-red-400"
      "purple" -> "text-purple-600 dark:text-purple-400"
      "indigo" -> "text-indigo-600 dark:text-indigo-400"
      "yellow" -> "text-yellow-600 dark:text-yellow-400"
      _ -> "text-gray-600 dark:text-gray-300"
    end
  end

  defp label_color_classes(color) do
    case color do
      "blue" -> "text-blue-700 dark:text-blue-300"
      "green" -> "text-green-700 dark:text-green-300"
      "red" -> "text-red-700 dark:text-red-300"
      "purple" -> "text-purple-700 dark:text-purple-300"
      "indigo" -> "text-indigo-700 dark:text-indigo-300"
      "yellow" -> "text-yellow-700 dark:text-yellow-300"
      _ -> "text-gray-700 dark:text-gray-300"
    end
  end

  defp value_color_classes(color) do
    case color do
      "blue" -> "text-blue-900 dark:text-blue-100"
      "green" -> "text-green-900 dark:text-green-100"
      "red" -> "text-red-900 dark:text-red-100"
      "purple" -> "text-purple-900 dark:text-purple-100"
      "indigo" -> "text-indigo-900 dark:text-indigo-100"
      "yellow" -> "text-yellow-900 dark:text-yellow-100"
      _ -> "text-gray-900 dark:text-gray-100"
    end
  end
end

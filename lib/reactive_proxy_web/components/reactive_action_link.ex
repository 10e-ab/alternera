defmodule ReactiveProxyWeb.ReactiveActionLink do
  @moduledoc """
  Reusable action link/button component for inline actions in tables and lists.

  Provides consistent styling for common actions like View, Edit, Delete, etc.

  ## Examples

      # View action (navigate)
      <.reactive_action_link
        variant="view"
        navigate="/users/123"
      >
        View
      </.reactive_action_link>

      # Edit action (click event)
      <.reactive_action_link
        variant="edit"
        phx-click="edit_user"
        phx-value-id="123"
      >
        Edit
      </.reactive_action_link>

      # Delete action with confirmation
      <.reactive_action_link
        variant="delete"
        phx-click="delete_user"
        phx-value-id="123"
        onclick="return confirm('Are you sure?')"
      >
        Delete
      </.reactive_action_link>

      # Custom variant
      <.reactive_action_link
        variant="custom"
        color="purple"
        phx-click="approve"
      >
        Approve
      </.reactive_action_link>
  """
  use Phoenix.Component

  attr :variant, :string,
    default: "default",
    doc:
      "Action variant: view, edit, delete, add, cancel, or custom. Determines default colors."

  attr :color, :string,
    default: nil,
    doc: "Override color: indigo, blue, red, green, yellow, purple, gray"

  attr :navigate, :string, default: nil, doc: "Path to navigate to (LiveView navigation)"
  attr :patch, :string, default: nil, doc: "Path to patch to (LiveView patch)"
  attr :href, :string, default: nil, doc: "Regular link href"
  attr :class, :string, default: "", doc: "Additional CSS classes"
  attr :rest, :global, doc: "Additional HTML attributes (phx-click, etc.)"
  slot :inner_block, required: true, doc: "Link text content"

  def reactive_action_link(assigns) do
    # Determine color based on variant if not explicitly set
    color =
      assigns.color ||
        case assigns.variant do
          "view" -> "indigo"
          "edit" -> "blue"
          "delete" -> "red"
          "add" -> "green"
          "cancel" -> "gray"
          "custom" -> assigns.color || "indigo"
          _ -> "indigo"
        end

    assigns = assign(assigns, :computed_color, color)

    ~H"""
    <%= if @navigate do %>
      <.link
        navigate={@navigate}
        class={[
          "font-medium",
          color_classes(@computed_color),
          @class
        ]}
        {@rest}
      >
        <%= render_slot(@inner_block) %>
      </.link>
    <% else %>
      <%= if @patch do %>
        <.link
          patch={@patch}
          class={[
            "font-medium",
            color_classes(@computed_color),
            @class
          ]}
          {@rest}
        >
          <%= render_slot(@inner_block) %>
        </.link>
      <% else %>
        <%= if @href do %>
          <.link
            href={@href}
            class={[
              "font-medium",
              color_classes(@computed_color),
              @class
            ]}
            {@rest}
          >
            <%= render_slot(@inner_block) %>
          </.link>
        <% else %>
          <button
            type="button"
            class={[
              "font-medium",
              color_classes(@computed_color),
              @class
            ]}
            {@rest}
          >
            <%= render_slot(@inner_block) %>
          </button>
        <% end %>
      <% end %>
    <% end %>
    """
  end

  defp color_classes(color) do
    case color do
      "indigo" ->
        "text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-300"

      "blue" ->
        "text-blue-600 hover:text-blue-900 dark:text-blue-400 dark:hover:text-blue-300"

      "red" ->
        "text-red-600 hover:text-red-900 dark:text-red-400 dark:hover:text-red-300"

      "green" ->
        "text-green-600 hover:text-green-900 dark:text-green-400 dark:hover:text-green-300"

      "yellow" ->
        "text-yellow-600 hover:text-yellow-900 dark:text-yellow-400 dark:hover:text-yellow-300"

      "purple" ->
        "text-purple-600 hover:text-purple-900 dark:text-purple-400 dark:hover:text-purple-300"

      "gray" ->
        "text-gray-600 hover:text-gray-900 dark:text-gray-400 dark:hover:text-gray-300"

      _ ->
        "text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-300"
    end
  end
end

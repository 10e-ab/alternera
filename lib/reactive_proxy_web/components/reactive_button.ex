defmodule ReactiveProxyWeb.ReactiveButton do
  @moduledoc """
  Reusable button component for forms and actions.

  Provides consistent styling for primary, secondary, and action buttons with
  support for icons, different variants, and disabled states.

  ## Examples

      # Primary submit button
      <.reactive_button type="submit">
        Save Changes
      </.reactive_button>

      # Success button with icon
      <.reactive_button variant="success" phx-click="approve">
        <.icon name="hero-check" class="w-4 h-4 mr-2" /> Approve
      </.reactive_button>

      # Danger button
      <.reactive_button variant="danger" phx-click="delete" data-confirm="Are you sure?">
        Delete
      </.reactive_button>

      # Secondary/cancel button
      <.reactive_button variant="secondary" phx-click="cancel">
        Cancel
      </.reactive_button>

      # Disabled button
      <.reactive_button disabled>
        Loading...
      </.reactive_button>

      # Custom variant with size
      <.reactive_button variant="primary" size="large">
        Get Started
      </.reactive_button>

      # Outline button
      <.reactive_button variant="outline" size="sm" phx-click="go_back">
        Go Back
      </.reactive_button>
  """
  use Phoenix.Component

  attr :type, :string, default: "button", doc: "Button type (button, submit, reset)"

  attr :variant, :string,
    default: "primary",
    doc: "Button variant: primary, secondary, success, danger, warning, outline"

  attr :size, :string, default: "medium", doc: "Button size: sm, small, medium, large"
  attr :disabled, :boolean, default: false, doc: "Whether button is disabled"
  attr :form, :string, default: nil, doc: "Form ID for submit buttons (optional)"
  attr :class, :string, default: "", doc: "Additional CSS classes"
  attr :rest, :global, doc: "Additional HTML attributes (phx-click, etc.)"
  slot :inner_block, required: true, doc: "Button text/content"

  def reactive_button(assigns) do
    ~H"""
    <button
      type={@type}
      form={@form}
      disabled={@disabled}
      class={[
        "inline-flex items-center justify-center font-medium rounded-md transition-colors",
        "focus:outline-none focus:ring-2 focus:ring-offset-2",
        "disabled:opacity-50 disabled:cursor-not-allowed",
        size_classes(@size),
        variant_classes(@variant),
        @class
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  defp size_classes("sm"), do: "px-3 py-1.5 text-sm"
  defp size_classes("small"), do: "px-3 py-1.5 text-sm"
  defp size_classes("medium"), do: "px-4 py-2 text-sm"
  defp size_classes("large"), do: "px-6 py-3 text-base"
  defp size_classes(_), do: "px-4 py-2 text-sm"

  defp variant_classes("primary") do
    "bg-blue-600 text-white hover:bg-blue-700 focus:ring-blue-500"
  end

  defp variant_classes("secondary") do
    "bg-white text-gray-700 border border-gray-300 hover:bg-gray-50 focus:ring-indigo-500 dark:bg-gray-700 dark:text-gray-300 dark:border-gray-600 dark:hover:bg-gray-600"
  end

  defp variant_classes("success") do
    "bg-green-600 text-white hover:bg-green-700 focus:ring-green-500"
  end

  defp variant_classes("danger") do
    "bg-red-600 text-white hover:bg-red-700 focus:ring-red-500"
  end

  defp variant_classes("warning") do
    "bg-orange-600 text-white hover:bg-orange-700 focus:ring-orange-500"
  end

  defp variant_classes("outline") do
    "bg-white text-blue-700 border border-blue-300 hover:bg-blue-50 focus:ring-blue-500 dark:bg-gray-800 dark:text-blue-300 dark:border-blue-700 dark:hover:bg-blue-900/30"
  end

  defp variant_classes(_) do
    "bg-blue-600 text-white hover:bg-blue-700 focus:ring-blue-500"
  end
end

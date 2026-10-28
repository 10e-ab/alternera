defmodule AlterneraProxyWeb.ReactiveButton do
  @moduledoc """
  Reusable button component for forms and actions.

  Provides consistent styling for primary, secondary, and action buttons with
  support for icons, different variants, and disabled states. The look is
  the `ap-btn` class family in `assets/css/app.css`, which a hand-written
  `<button>` or a link styled as one uses too.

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

  attr :size, :string,
    default: "medium",
    doc: "Button size: xs, sm (or small), medium; large is medium"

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
      class={["ap-btn", variant_class(@variant), size_class(@size), @class]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  # The `ap-btn` classes in assets/css/app.css. They sit in Tailwind's
  # components layer, so a utility in `class` always wins over them.
  defp size_class("xs"), do: "ap-btn-xs"
  defp size_class(size) when size in ["sm", "small"], do: "ap-btn-sm"
  defp size_class(_medium), do: nil

  defp variant_class(variant)
       when variant in ~w(secondary danger success warning outline),
       do: "ap-btn-#{variant}"

  defp variant_class(_primary), do: "ap-btn-primary"
end

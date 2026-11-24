defmodule AlterneraProxyWeb.AlterneraButton do
  @moduledoc """
  Reusable button component for forms and actions.

  Provides consistent styling for primary, secondary, and action buttons with
  support for icons, different variants, and disabled states. The look is
  the `alternera-btn` class family in `assets/css/app.css`, which a hand-written
  `<button>` or a link styled as one uses too.

  ## Examples

      # Primary submit button
      <.alternera_button type="submit">
        Save Changes
      </.alternera_button>

      # Success button with icon
      <.alternera_button variant="success" phx-click="approve">
        <.icon name="hero-check" class="w-4 h-4 mr-2" /> Approve
      </.alternera_button>

      # Danger button
      <.alternera_button variant="danger" phx-click="delete" data-confirm="Are you sure?">
        Delete
      </.alternera_button>

      # Secondary/cancel button
      <.alternera_button variant="secondary" phx-click="cancel">
        Cancel
      </.alternera_button>

      # Disabled button
      <.alternera_button disabled>
        Loading...
      </.alternera_button>

      # Custom variant with size
      <.alternera_button variant="primary" size="large">
        Get Started
      </.alternera_button>

      # Outline button
      <.alternera_button variant="outline" size="sm" phx-click="go_back">
        Go Back
      </.alternera_button>
  """
  use Phoenix.Component

  attr :type, :string, default: "button", doc: "Button type (button, submit, reset)"

  attr :variant, :string,
    default: "primary",
    doc:
      "Button variant: primary, secondary, success, danger, warning, outline, danger-outline (a destructive action that is not the row's main one)"

  attr :size, :string,
    default: "medium",
    doc: "Button size: xs, sm (or small), medium; large is medium"

  attr :disabled, :boolean, default: false, doc: "Whether button is disabled"
  attr :form, :string, default: nil, doc: "Form ID for submit buttons (optional)"
  attr :class, :string, default: "", doc: "Additional CSS classes"

  attr :busy, :boolean,
    default: false,
    doc:
      "an action that can take a while: while LiveView waits for its click's reply " <>
        "(`phx-click-loading`) a spinner replaces the button's icon and further clicks are " <>
        "ignored (`.alternera-busy` in assets/css/app.css)"

  attr :spinning, :boolean,
    default: false,
    doc:
      "the spinner shown whatever the click: for work that goes on after the reply " <>
        "(a job the server started)"

  attr :rest, :global,
    include: ~w(name value),
    doc:
      "Additional HTML attributes (phx-click, etc.); `name` and `value` say which submit " <>
        "button sent a form"

  slot :inner_block, required: true, doc: "Button text/content"

  def alternera_button(assigns) do
    ~H"""
    <button
      type={@type}
      form={@form}
      disabled={@disabled}
      class={[
        "alternera-btn",
        variant_class(@variant),
        size_class(@size),
        (@busy or @spinning) && "alternera-busy",
        @spinning && "alternera-busy-on",
        @class
      ]}
      {@rest}
    >
      <span
        :if={@busy or @spinning}
        class="alternera-busy-spinner hero-arrow-path w-3.5 h-3.5 mr-1 animate-spin"
        aria-hidden="true"
      />
      {render_slot(@inner_block)}
    </button>
    """
  end

  # The `alternera-btn` classes in assets/css/app.css. They sit in Tailwind's
  # components layer, so a utility in `class` always wins over them.
  defp size_class("xs"), do: "alternera-btn-xs"
  defp size_class(size) when size in ["sm", "small"], do: "alternera-btn-sm"
  defp size_class(_medium), do: nil

  defp variant_class(variant)
       when variant in ~w(secondary danger success warning outline danger-outline),
       do: "alternera-btn-#{variant}"

  defp variant_class(_primary), do: "alternera-btn-primary"
end

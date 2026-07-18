defmodule ReactiveProxyWeb.ReactiveAlertBox do
  @moduledoc """
  Reusable alert/message box component with support for various severity levels.

  ## Examples

      # Error message
      <.reactive_alert_box variant="error" message="Failed to save user" />

      # Warning with icon
      <.reactive_alert_box variant="warning" icon="hero-exclamation-triangle">
        Circuit breaker activated - system is under heavy load
      </.reactive_alert_box>

      # Info message with border
      <.reactive_alert_box variant="info" icon="hero-information-circle" border>
        {@dropped_messages} messages were dropped {if @paused, do: "while paused", else: "(high load)"}
      </.reactive_alert_box>

      # Success message
      <.reactive_alert_box variant="success" message="Changes saved successfully" />

      # Conditional rendering
      <.reactive_alert_box :if={@error} variant="error" message={@error} />
  """
  use Phoenix.Component
  import ReactiveProxyWeb.CoreComponents, only: [icon: 1]

  attr :variant, :string,
    default: "info",
    values: ~w(info warning error success),
    doc: "Alert severity level"

  attr :message, :string, default: nil, doc: "Alert message text"
  attr :icon, :string, default: nil, doc: "Heroicon name (e.g. 'hero-information-circle')"
  attr :border, :boolean, default: false, doc: "Show border around alert"
  attr :class, :string, default: "", doc: "Additional CSS classes"

  attr :rest, :global, doc: "Additional HTML attributes (e.g. id) applied to the outer div"

  slot :inner_block, doc: "Alert content (alternative to message attr)"

  def reactive_alert_box(assigns) do
    ~H"""
    <div
      class={[
        "rounded-lg p-3",
        background_classes(@variant),
        border_classes(@variant, @border),
        @class
      ]}
      {@rest}
    >
      <div class={["flex", @icon && "items-center"]}>
        <%= if @icon do %>
          <.icon name={@icon} class={"w-5 h-5 mr-2 #{icon_color_class(@variant)}"} />
        <% end %>
        <div class={text_color_class(@variant)}>
          <%= if @message do %>
            <p class="text-sm">{@message}</p>
          <% else %>
            <div class="text-sm">
              {render_slot(@inner_block)}
            </div>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  defp background_classes("error"),
    do: "bg-red-50 dark:bg-red-900/20"

  defp background_classes("warning"),
    do: "bg-amber-50 dark:bg-amber-900/20"

  defp background_classes("success"),
    do: "bg-green-50 dark:bg-green-900/20"

  defp background_classes("info"),
    do: "bg-blue-50 dark:bg-blue-900/20"

  defp border_classes(_variant, false), do: ""

  defp border_classes("error", true),
    do: "border border-red-200 dark:border-red-800"

  defp border_classes("warning", true),
    do: "border border-amber-200 dark:border-amber-800"

  defp border_classes("success", true),
    do: "border border-green-200 dark:border-green-800"

  defp border_classes("info", true),
    do: "border border-blue-200 dark:border-blue-800"

  defp text_color_class("error"),
    do: "text-red-800 dark:text-red-200"

  defp text_color_class("warning"),
    do: "text-amber-800 dark:text-amber-200"

  defp text_color_class("success"),
    do: "text-green-800 dark:text-green-200"

  defp text_color_class("info"),
    do: "text-blue-800 dark:text-blue-200"

  defp icon_color_class("error"),
    do: "text-red-600 dark:text-red-400"

  defp icon_color_class("warning"),
    do: "text-amber-600 dark:text-amber-400"

  defp icon_color_class("success"),
    do: "text-green-600 dark:text-green-400"

  defp icon_color_class("info"),
    do: "text-blue-600 dark:text-blue-400"
end

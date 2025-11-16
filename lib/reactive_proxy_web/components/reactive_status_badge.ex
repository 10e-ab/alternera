defmodule ReactiveProxyWeb.ReactiveStatusBadge do
  @moduledoc """
  Reusable status badge component with support for various variants.

  ## Examples

      # Role badge
      <.reactive_status_badge variant="role" role={:tenant_admin} label="Tenant Admin" />

      # Filter count badge
      <.reactive_status_badge variant="info" count={5} label="active filters" />

      # Pending updates badge
      <.reactive_status_badge variant="warning" count={10} label="pending" pulse />

      # Custom badge
      <.reactive_status_badge variant="success" label="Active" />

      # Custom colors
      <.reactive_status_badge color="red" label="Error" />
  """
  use Phoenix.Component

  attr :variant, :string,
    default: "info",
    values: ~w(info warning success error role),
    doc: "Predefined color scheme"

  attr :role, :atom,
    default: nil,
    values: [:tenant_admin, :test_admin, :log_viewer, :proxy_user, nil],
    doc: "User role (only used with variant='role')"

  attr :color, :string, default: nil, doc: "Custom color (overrides variant)"
  attr :count, :integer, default: nil, doc: "Optional count to display before label"
  attr :label, :string, required: true, doc: "Badge text label"
  attr :pulse, :boolean, default: false, doc: "Enable pulse animation"
  attr :class, :string, default: "", doc: "Additional CSS classes"

  def reactive_status_badge(assigns) do
    ~H"""
    <span class={[
      "inline-flex rounded-full px-2 text-xs font-semibold leading-5",
      pulse_class(@pulse),
      color_classes(@variant, @role, @color),
      @class
    ]}>
      <%= if @count do %>
        {@count}
      <% end %>
      {@label}
    </span>
    """
  end

  defp pulse_class(true), do: "animate-pulse"
  defp pulse_class(false), do: ""

  defp color_classes(_variant, _role, color) when is_binary(color) and color != "" do
    # Custom color provided
    custom_color_classes(color)
  end

  defp color_classes("role", role, _) when role != nil do
    role_badge_class(role)
  end

  defp color_classes(variant, _, _) do
    variant_color_classes(variant)
  end

  defp role_badge_class(:tenant_admin),
    do: "bg-purple-100 text-purple-800 dark:bg-purple-900/30 dark:text-purple-300"

  defp role_badge_class(:test_admin),
    do: "bg-blue-100 text-blue-800 dark:bg-blue-900/30 dark:text-blue-300"

  defp role_badge_class(:log_viewer),
    do: "bg-green-100 text-green-800 dark:bg-green-900/30 dark:text-green-300"

  defp role_badge_class(:proxy_user),
    do: "bg-gray-100 text-gray-800 dark:bg-gray-900/30 dark:text-gray-300"

  defp role_badge_class(_),
    do: "bg-gray-100 text-gray-800 dark:bg-gray-900/30 dark:text-gray-300"

  defp variant_color_classes("info"), do: "bg-blue-600 text-white"
  defp variant_color_classes("warning"), do: "bg-amber-600 text-white"
  defp variant_color_classes("success"), do: "bg-green-600 text-white"
  defp variant_color_classes("error"), do: "bg-red-600 text-white"
  defp variant_color_classes(_), do: "bg-gray-600 text-white"

  defp custom_color_classes("blue"), do: "bg-blue-600 text-white"
  defp custom_color_classes("amber"), do: "bg-amber-600 text-white"
  defp custom_color_classes("green"), do: "bg-green-600 text-white"
  defp custom_color_classes("red"), do: "bg-red-600 text-white"
  defp custom_color_classes("purple"), do: "bg-purple-600 text-white"
  defp custom_color_classes("gray"), do: "bg-gray-600 text-white"
  defp custom_color_classes(_), do: "bg-gray-600 text-white"
end

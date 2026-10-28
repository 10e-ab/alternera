defmodule AlterneraProxyWeb.AlterneraStatCard do
  @moduledoc """
  Reusable statistics card component for displaying metrics.

  ## Examples

      # Basic stat card
      <.alternera_stat_card label="Total" value="1,234" unit="requests" />

      # With color variant
      <.alternera_stat_card
        label="Dropped"
        value={@dropped_messages}
        unit="messages"
        color="red"
      />

      # With conditional color
      <.alternera_stat_card
        label="Queue"
        value={@queue_length}
        unit="pending"
        color={if @queue_length > 100, do: "red", else: "default"}
      />

      # Using slot for custom value formatting
      <.alternera_stat_card label="Rate" unit="msg/sec">
        {Float.round(@message_rate, 1)}
      </.alternera_stat_card>

      # With a DOM id (for tests) and a hover tooltip
      <.alternera_stat_card
        id="queue-stat"
        label="Queue"
        value={@queue_length}
        unit="pending"
        tooltip="Rows waiting to be shown"
      />
  """
  use Phoenix.Component

  attr :label, :string, required: true, doc: "Metric label (uppercase)"
  attr :value, :any, default: nil, doc: "Metric value to display"
  attr :unit, :string, required: true, doc: "Unit or description"

  attr :color, :string,
    default: "default",
    values: ~w(default red amber green blue),
    doc: "Value color variant"

  attr :class, :string, default: "", doc: "Additional CSS classes"
  attr :id, :string, default: nil, doc: "DOM id of the card"
  attr :tooltip, :string, default: nil, doc: "Hover text, rendered as the card's title attribute"

  slot :inner_block, doc: "Custom value content (alternative to value attr)"

  def alternera_stat_card(assigns) do
    ~H"""
    <div
      id={@id}
      title={@tooltip}
      class={[
        "bg-gray-50 dark:bg-gray-700 border border-gray-200 dark:border-gray-700 rounded-lg p-4",
        @class
      ]}
    >
      <div class="text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider mb-1">
        {@label}
      </div>
      <div class={["text-2xl font-bold", value_color_class(@color)]}>
        <%= if @value do %>
          {@value}
        <% else %>
          {render_slot(@inner_block)}
        <% end %>
      </div>
      <div class="text-xs text-gray-600 dark:text-gray-300">
        {@unit}
      </div>
    </div>
    """
  end

  defp value_color_class("default"),
    do: "text-gray-900 dark:text-white"

  defp value_color_class("red"),
    do: "text-red-600 dark:text-red-400"

  defp value_color_class("amber"),
    do: "text-amber-600 dark:text-amber-400"

  defp value_color_class("green"),
    do: "text-green-600 dark:text-green-400"

  defp value_color_class("blue"),
    do: "text-blue-600 dark:text-blue-400"

  defp value_color_class(_),
    do: "text-gray-900 dark:text-white"
end

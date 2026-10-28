defmodule AlterneraProxyWeb.Components.Callout do
  @moduledoc """
  The status box every page uses for a warning, an error, a notice or a
  success message shown as a block.

  A tinted background (`bg-amber-50 dark:bg-amber-900/30` and its red,
  yellow and orange siblings) turns muddy brown on the dark theme, so the
  colour lives in the left stripe, the icon and the title only; the card and
  the body text stay neutral in both themes. Badges and pills are not blocks
  and keep their tints.
  """
  use Phoenix.Component
  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]

  @doc """
  A neutral card with a coloured left stripe and icon.

  `size` is `:md` (page-level banners) or `:sm` (inline, inside a panel).
  `icon` overrides the kind's icon; `nil` drops it. The title slot is
  optional; without it the inner block is the whole message. Any other
  attribute (`id`, `role`, `data-*`) lands on the outer element.

  ## Examples

      <.callout kind={:warning}>
        <:title>No active CA</:title>
        HTTPS traffic is tunneled through untouched.
      </.callout>

      <.callout :if={@error} kind={:error} size={:sm} id="save-error">{@error}</.callout>
  """
  attr :kind, :atom, values: [:info, :warning, :error, :success], default: :info
  attr :size, :atom, values: [:sm, :md], default: :md
  attr :icon, :any, default: :default
  attr :class, :any, default: nil
  attr :rest, :global
  slot :title
  slot :inner_block, required: true

  def callout(assigns) do
    assigns = update(assigns, :icon, &if(&1 == :default, do: icon_for(assigns.kind), else: &1))

    ~H"""
    <div
      class={[
        "flex items-start rounded-lg border border-l-4 bg-white dark:bg-gray-900/60",
        "border-gray-200 dark:border-gray-700",
        stripe(@kind),
        if(@size == :sm, do: "gap-2 p-2 text-xs", else: "gap-3 p-4 text-sm"),
        @class
      ]}
      {@rest}
    >
      <.icon
        :if={@icon}
        name={@icon}
        class={[
          "flex-shrink-0",
          if(@size == :sm, do: "w-4 h-4 mt-px", else: "w-5 h-5 mt-0.5"),
          accent(@kind)
        ]}
      />
      <div class="min-w-0 flex-1 text-gray-700 dark:text-gray-300">
        <p :for={title <- @title} class={["font-semibold", accent(@kind)]}>
          {render_slot(title)}
        </p>
        <div class={@title != [] && "mt-0.5"}>{render_slot(@inner_block)}</div>
      </div>
    </div>
    """
  end

  @doc """
  The text colour of a kind's title and icon, for a line inside the inner
  block that should read as part of the title (it carries its own id).
  """
  @spec accent(:info | :warning | :error | :success) :: String.t()
  def accent(:info), do: "text-blue-700 dark:text-blue-400"
  def accent(:warning), do: "text-amber-700 dark:text-amber-400"
  def accent(:error), do: "text-red-700 dark:text-red-400"
  def accent(:success), do: "text-emerald-700 dark:text-emerald-400"

  defp icon_for(:info), do: "hero-information-circle"
  defp icon_for(:warning), do: "hero-exclamation-triangle"
  defp icon_for(:error), do: "hero-x-circle"
  defp icon_for(:success), do: "hero-check-circle"

  defp stripe(:info), do: "border-l-blue-500 dark:border-l-blue-500"
  defp stripe(:warning), do: "border-l-amber-500 dark:border-l-amber-500"
  defp stripe(:error), do: "border-l-red-500 dark:border-l-red-500"
  defp stripe(:success), do: "border-l-emerald-500 dark:border-l-emerald-500"
end

defmodule AlterneraProxyWeb.Components.Callout do
  @moduledoc """
  The status box every page uses for a warning, an error, a notice or a
  success message shown as a block.

  A tinted background (`bg-amber-50 dark:bg-amber-900/30` and its red,
  yellow and orange siblings) turns muddy brown on the dark theme, so the
  colour lives in the left stripe, the icon and the title only; the card and
  the body text stay neutral in both themes. Badges and pills are not blocks
  and keep their tints. The markup is the editor package's
  (`AlterneraProxy.Plugin.Editor.callout/1`), so a plugin's editor draws the
  same box.
  """
  use Phoenix.Component

  alias AlterneraProxy.Plugin.Editor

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

  # The look is the editor package's (`AlterneraProxy.Plugin.Editor.callout/1`),
  # so a plugin's editor draws the same box; the attributes above are the same.
  def callout(assigns), do: Editor.callout(assigns)

  @doc """
  The text colour of a kind's title and icon, for a line inside the inner
  block that should read as part of the title (it carries its own id).
  """
  @spec accent(:info | :warning | :error | :success) :: String.t()
  defdelegate accent(kind), to: Editor, as: :callout_accent
end

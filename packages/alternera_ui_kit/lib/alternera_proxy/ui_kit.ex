defmodule AlterneraProxy.UIKit do
  @moduledoc """
  The proxy's look as function components, for a package to draw with no
  proxy around: `icon/1`, `callout/1`, `badge/1`, `copy_button/1`,
  `disclosure/1` and `chart/1`. The proxy's own `<.callout>`,
  `<.alternera_badge>` and `<.chart>` call these, so what a package draws is
  the proxy's markup.

  Both UI contracts build on it: a step plugin's editor through
  `AlterneraProxy.Plugin.Editor`, which delegates to it, and a resource
  package's UI through `AlterneraProxy.Resource.UI`. It depends on LiveView
  alone and calls nothing of the proxy; the classes it names are in the
  proxy's `assets/css/app.css` (`alternera-pill-*`, `alternera-icon-btn`,
  `alternera-chevron`), and `mix alternera.plugin_assets` lists its `lib`
  among the Tailwind sources, so a utility class named only here is
  generated.

      import AlterneraProxy.UIKit

      <.callout kind={:warning}>Nothing is configured.</.callout>
  """

  use Phoenix.Component

  alias Phoenix.LiveView.JS

  @doc """
  Renders a [Heroicon](https://heroicons.com), the `hero-*` class on a span.

      <.icon name="hero-x-mark-solid" />
      <.icon name="hero-arrow-path" class="ml-1 w-3 h-3 animate-spin" />
  """
  @doc type: :component
  attr :name, :string, required: true
  attr :class, :any, default: nil
  attr :rest, :global, doc: "further attributes for the span"

  def icon(%{name: "hero-" <> _} = assigns) do
    ~H"""
    <span class={[@name, @class]} {@rest} />
    """
  end

  @doc """
  The status box for a warning, an error, a notice or a success message shown
  as a block: a neutral card with a coloured left stripe, icon and title. A
  tinted background turns muddy on the dark theme, so the colour stays in the
  stripe, the icon and the title. The proxy's own `<.callout>` is this one.

  `size` is `:md` (a banner) or `:sm` (inline, inside a step editor). `icon`
  overrides the kind's icon; `nil` drops it. The `title` slot is optional.

      <.callout kind={:warning} size={:sm} id={@prefix <> "-no-hosts"}>
        <:title>No hosts</:title>
        Nothing is configured to call.
      </.callout>
  """
  @doc type: :component
  attr :kind, :atom, values: [:info, :warning, :error, :success], default: :info
  attr :size, :atom, values: [:sm, :md], default: :md
  attr :icon, :any, default: :default
  attr :class, :any, default: nil
  attr :rest, :global
  slot :title
  slot :inner_block, required: true

  def callout(assigns) do
    assigns =
      update(assigns, :icon, &if(&1 == :default, do: callout_icon(assigns.kind), else: &1))

    ~H"""
    <div
      class={[
        "flex items-start rounded-lg border border-l-4 bg-white dark:bg-gray-900/60",
        "border-gray-200 dark:border-gray-700",
        callout_stripe(@kind),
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
          callout_accent(@kind)
        ]}
      />
      <div class="min-w-0 flex-1 text-gray-700 dark:text-gray-300">
        <p :for={title <- @title} class={["font-semibold", callout_accent(@kind)]}>
          {render_slot(title)}
        </p>
        <div class={@title != [] && "mt-0.5"}>{render_slot(@inner_block)}</div>
      </div>
    </div>
    """
  end

  @doc """
  The text colour of a callout kind's title and icon, for a line inside the
  callout that should read as part of the title.
  """
  @spec callout_accent(:info | :warning | :error | :success) :: String.t()
  def callout_accent(:info), do: "text-blue-700 dark:text-blue-400"
  def callout_accent(:warning), do: "text-amber-700 dark:text-amber-400"
  def callout_accent(:error), do: "text-red-700 dark:text-red-400"
  def callout_accent(:success), do: "text-emerald-700 dark:text-emerald-400"

  defp callout_icon(:info), do: "hero-information-circle"
  defp callout_icon(:warning), do: "hero-exclamation-triangle"
  defp callout_icon(:error), do: "hero-x-circle"
  defp callout_icon(:success), do: "hero-check-circle"

  defp callout_stripe(:info), do: "border-l-blue-500 dark:border-l-blue-500"
  defp callout_stripe(:warning), do: "border-l-amber-500 dark:border-l-amber-500"
  defp callout_stripe(:error), do: "border-l-red-500 dark:border-l-red-500"
  defp callout_stripe(:success), do: "border-l-emerald-500 dark:border-l-emerald-500"

  @badge_colors ~w(green red blue purple yellow gray indigo amber orange cyan sky emerald teal pink fuchsia)

  @doc """
  A badge or pill: the proxy's `alternera-pill` look in `assets/css/app.css`,
  one `alternera-pill-<color>` per colour. The proxy's `<.alternera_badge>` is
  this one. Say an outcome in words, never by colour alone: a pass/fail pair
  is sky and orange, which red-green colour blindness tells apart.

      <.badge color="sky">Recorded</.badge>
      <.badge color="orange" variant="pill">Not recorded</.badge>
  """
  @doc type: :component
  attr :color, :string, default: "gray", values: @badge_colors
  attr :variant, :string, default: "default", values: ["default", "pill", "small"]
  attr :class, :string, default: nil
  attr :rest, :global, include: ~w(title)
  slot :inner_block, required: true

  def badge(assigns) do
    ~H"""
    <span
      class={[
        "alternera-pill",
        @variant == "pill" && "alternera-pill-round",
        "alternera-pill-#{@color}",
        @class
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </span>
    """
  end

  @doc "The colours `badge/1` takes."
  @spec badge_colors() :: [String.t()]
  def badge_colors, do: @badge_colors

  @doc """
  An icon button that copies to the clipboard: `text`, or, with `selector`, that
  element's text or a form field's current value. It runs on the proxy's
  `CopyContent` hook, which swaps the icon for a check mark once it is done.

      <.copy_button id={@prefix <> "-copy"} selector={"#" <> @prefix <> "-source"} />
  """
  @doc type: :component
  attr :id, :string, required: true
  attr :text, :string, default: nil
  attr :selector, :string, default: nil
  attr :title, :string, default: "Copy to clipboard"
  attr :class, :string, default: nil
  attr :rest, :global

  def copy_button(assigns) do
    ~H"""
    <button
      type="button"
      phx-hook="CopyContent"
      id={@id}
      data-copy-text={@text}
      data-copy-selector={@selector}
      data-no-expand="true"
      class={["alternera-icon-btn", @class]}
      title={@title}
      aria-label={@title}
      {@rest}
    >
      <.icon name="hero-clipboard-document" class="w-4 h-4" />
    </button>
    """
  end

  @doc """
  A collapsible group of fields under a small heading, closed until the
  heading is clicked: the proxy's step editors draw their Advanced and
  Id & description groups with it. The toggle flips `data-open` on the
  group (`<id>`) and `aria-expanded` on itself (`<id>-toggle`) on the
  client, so the state survives the re-render every edit brings; the
  content (`<id>-fields`) shows while open, while `error?` (the server's)
  is set, and while a field inside has focus.

  `remember` keeps the open or closed state per browser under that
  `localStorage` key (the proxy's `RememberCollapse` hook). `fold` names
  the group's kind for a section's ⋮ menu (`"meta"`, `"advanced"`), as the
  toggle's `data-fold-kind`. The `heading` slot renders after the label on
  the heading's line, for what a host puts there (the proxy: who else is
  editing the group's fields).

      <.disclosure id={@prefix <> "-advanced"} label="Advanced" fold="advanced">
        ...fields...
      </.disclosure>
  """
  @doc type: :component
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :error?, :boolean, default: false
  attr :remember, :string, default: nil
  attr :fold, :string, default: nil
  attr :class, :string, default: nil
  slot :heading
  slot :inner_block, required: true

  def disclosure(assigns) do
    ~H"""
    <div id={@id} data-error={@error? && "true"} class={["group/meta", @class]}>
      <div class="flex items-center gap-2">
        <%!-- The button spans the row, so the whole line toggles. --%>
        <button
          type="button"
          id={"#{@id}-toggle"}
          aria-controls={"#{@id}-fields"}
          aria-expanded={to_string(@error?)}
          phx-hook={@remember && "RememberCollapse"}
          data-remember={@remember}
          data-fold-kind={@fold}
          phx-click={
            JS.toggle_attribute({"data-open", "true"}, to: "##{@id}")
            |> JS.toggle_attribute({"aria-expanded", "true", "false"})
          }
          class="flex flex-1 items-center gap-1 -mx-1 px-1 py-0.5 rounded text-left text-xs font-medium text-gray-600 hover:bg-gray-100 hover:text-gray-900 dark:text-gray-300 dark:hover:bg-gray-700 dark:hover:text-white"
        >
          <%!-- The proxy's `<.disclosure_chevron size={:sm} spin={false}>`,
               written out: the component is the web application's. --%>
          <span
            class="hero-chevron-right alternera-chevron w-3.5 h-3.5 group-data-[open]/meta:rotate-90 group-data-[error]/meta:rotate-90"
            aria-hidden="true"
          /> {@label}
        </button>
        {render_slot(@heading)}
      </div>
      <div
        id={"#{@id}-fields"}
        class="hidden mt-1 group-data-[open]/meta:block group-data-[error]/meta:block focus-within:block"
      >
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end
end

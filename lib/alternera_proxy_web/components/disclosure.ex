defmodule AlterneraProxyWeb.Components.Disclosure do
  @moduledoc """
  The rotating chevron of every collapsible header, tree row and section
  toggle, and the chevron-and-title button the collapsible panels (the
  Filters panels, Advanced search, Statistics, Timeline) put in their header.

  The chevron points right and turns down when its `data-open` attribute is
  present (`.alternera-chevron[data-open]` in `assets/css/app.css`). A data
  attribute rather than a class keeps the class list static: only the short
  attribute changes on a toggle, and a JS toggle flips it with
  `JS.toggle_attribute({"data-open", "true"}, to: …)`. Inside a LiveView
  stream row, where change tracking is off, write the span out as a literal
  (`<span class="hero-chevron-right alternera-chevron …" data-open={…} />`) so the
  class is a template static; see the icon carve-out in CLAUDE.md.
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS

  @doc """
  One line that opens to what it sums up, for a long list in a narrow panel.

  A native `<details>`, so it folds with no event and inside a disabled
  fieldset, where a button would not. `open` is where it starts: the browser
  keeps what the person chose from then on (`JS.ignore_attributes/1`). The
  `:trailing` slot sits at the line's end; a button there does not fold it.
  """
  attr :id, :string, required: true
  attr :open, :boolean, default: false
  attr :label, :string, required: true
  attr :detail, :string, default: nil
  attr :rest, :global
  slot :trailing
  slot :inner_block, required: true

  def fold_row(assigns) do
    ~H"""
    <details
      id={@id}
      open={@open}
      phx-mounted={JS.ignore_attributes(["open"])}
      class="alternera-fold-row"
      {@rest}
    >
      <summary class="alternera-fold-row-line">
        <.disclosure_chevron size={:sm} spin={false} />
        <span class="min-w-0 flex-1 truncate" title={@detail}>
          <span class="font-medium">{@label}</span>
          <span :if={@detail} class="ml-1 font-mono text-gray-600 dark:text-gray-300">{@detail}</span>
        </span>
        {render_slot(@trailing)}
      </summary>
      <div class="pb-2 pl-5">{render_slot(@inner_block)}</div>
    </details>
    """
  end

  @doc """
  A group of settings folded under one line, such as a backend's
  **Advanced** fields. A native `<details>`, as `fold_row/1`: `open` is where
  it starts (open it when a field inside is set or has an error), and the
  browser keeps what the person chose from then on
  (`JS.ignore_attributes/1`). Its fields stay in the form while folded, so a
  save posts them. `summary` names what is inside, beside the label.
  """
  attr :id, :string, required: true
  attr :open, :boolean, default: false
  attr :label, :string, default: "Advanced"
  attr :summary, :string, default: nil
  attr :class, :any, default: nil
  slot :inner_block, required: true

  def settings_fold(assigns) do
    ~H"""
    <details
      id={@id}
      open={@open}
      phx-mounted={JS.ignore_attributes(["open"])}
      class={["alternera-settings-fold", @class]}
    >
      <summary class="alternera-settings-fold-line">
        <.disclosure_chevron size={:sm} spin={false} />
        <span class="font-medium">{@label}</span>
        <span :if={@summary} class="text-xs font-normal text-gray-500 dark:text-gray-300">
          {@summary}
        </span>
      </summary>
      <div class="mt-4 space-y-5 pl-5">{render_slot(@inner_block)}</div>
    </details>
    """
  end

  @doc """
  A chevron that points right when closed and down when `open`.

  `size` is `:md` (w-4, panel and group headers) or `:sm` (w-3.5, rows and
  editor toggles). `spin` (the default) makes it spin while the enclosing
  `phx-click` waits on the server for more than 200ms; pass `spin={false}`
  where the toggle is client-side only. `class` adds colour or layout.

  ## Examples

      <.disclosure_chevron open={!@collapsed} class="text-gray-400" />
      <.disclosure_chevron open={@expanded?} size={:sm} />
  """
  attr :open, :boolean, default: false
  attr :size, :atom, values: [:sm, :md], default: :md
  attr :spin, :boolean, default: true
  attr :class, :any, default: nil
  attr :rest, :global

  def disclosure_chevron(assigns) do
    ~H"""
    <span
      class={[
        "hero-chevron-right alternera-chevron",
        if(@size == :sm, do: "w-3.5 h-3.5", else: "w-4 h-4"),
        @spin && "delayed-spin",
        @class
      ]}
      data-open={@open}
      aria-hidden="true"
      {@rest}
    />
    """
  end

  @doc """
  A section's chevron and title, for a section the browser folds: no event, so
  the chevron does not spin, and whatever folds the section (the `ReplayLayout`
  hook) finds the button by `data-section-toggle` and keeps `aria-expanded` and
  the chevron's `data-open` in step. `open` is how the server draws it, the
  hook's default for that section. `class` is the title's look. With `click`
  (`AlterneraDetailsView`'s `fold`) the button folds the section itself and
  carries no `data-section-toggle`, so a hook around it leaves it alone.
  """
  attr :title, :string, required: true
  attr :open, :boolean, default: true
  attr :class, :any, default: "text-sm font-medium text-gray-700 dark:text-gray-300"
  attr :id, :string, default: nil
  attr :click, :any, default: nil, doc: "a `JS` that folds the section itself, with no hook"

  def section_toggle(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      phx-click={@click}
      data-section-toggle={is_nil(@click)}
      aria-expanded={to_string(@open)}
      class={["inline-flex items-center gap-1 rounded", @class]}
    >
      <.disclosure_chevron open={@open} size={:sm} spin={false} class="text-gray-400" />
      {@title}
    </button>
    """
  end

  @doc """
  The toggle button of a collapsible panel header: a chevron, then the title
  (plus `count` as a blue pill when it is above zero) while collapsed, or the
  `subtitle` while open. The rest of the header row (help link, compact
  controls, actions) stays with the caller, since it differs per panel.

  `label` is the noun in the button's "Expand …"/"Collapse …" name and
  defaults to `title`. `always_title` keeps the title visible while open.
  `rail` makes the open toggle a bare chevron at the top of a side rail (the
  Search and Connections filter sidebars). `class` sizes the button in its row
  (`flex-1`, `w-full`, `mb-3`); being a utility, it wins over the
  `alternera-collapse-toggle` padding and margin. Put `phx-click`, `phx-target`
  and `data-*` on it as on a button. The `leading` slot renders between the
  chevron and the title (an icon), the inner block after the title and count
  (a status note).

  Everything inside is a `span`: a button holds phrasing content only, and
  its children are presentational to a screen reader, which reads the
  button's `aria-label` instead. As flex items the spans lay out like the
  blocks they replace.

  ## Examples

      <.collapse_toggle
        collapsed={@filters_collapsed}
        title="Filters"
        count={@active_filter_count}
        subtitle="Filter HTTP exchanges with multiple criteria"
        phx-click="toggle_filters"
        phx-target={@myself}
        class="flex-1"
      />
  """
  attr :collapsed, :boolean, required: true
  attr :title, :string, required: true
  attr :label, :string, default: nil
  attr :subtitle, :string, default: nil
  attr :count, :integer, default: nil
  attr :always_title, :boolean, default: false
  attr :rail, :boolean, default: false
  attr :class, :any, default: nil
  attr :rest, :global
  slot :leading
  slot :inner_block

  def collapse_toggle(assigns) do
    assigns = assign(assigns, :label, assigns.label || assigns.title)

    ~H"""
    <button
      type="button"
      aria-label={if @collapsed, do: "Expand #{@label}", else: "Collapse #{@label}"}
      aria-expanded={to_string(!@collapsed)}
      class={[
        "alternera-collapse-toggle",
        @rail && !@collapsed && "alternera-collapse-toggle-rail",
        @class
      ]}
      {@rest}
    >
      <span class="flex-shrink-0 p-0.5 text-gray-500 dark:text-gray-300">
        <.disclosure_chevron open={!@collapsed} />
      </span>
      {render_slot(@leading)}
      <span
        :if={@collapsed || @always_title}
        class={[
          "text-sm font-semibold text-gray-900 dark:text-white",
          @count && "whitespace-nowrap"
        ]}
      >
        {@title}
      </span>
      <span
        :if={@collapsed && @count && @count > 0}
        class="px-2 py-0.5 text-xs bg-blue-600 text-white rounded-full"
      >
        {@count}
      </span>
      {render_slot(@inner_block)}
      <span
        :if={!@collapsed && @subtitle}
        class="flex-1 text-sm text-gray-600 dark:text-gray-300"
      >
        {@subtitle}
      </span>
    </button>
    """
  end
end

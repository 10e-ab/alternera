defmodule AlterneraWeb.Components.ListToolbar do
  @moduledoc """
  What stands above a list shown as a tree or a table: `list_toolbar/1`, one
  card with the filters on its first line and the grouping, the count and the
  view on its second (a list with nothing to group by has it all on one);
  `organize_by/1`, the levels a tree groups by (Search and Resources, whose
  filters are a search of their own, use it alone); and `attention_strip/1`,
  what needs looking at in the list.

  Every event goes to `target` when one is given and to the LiveView
  otherwise.
  """
  use Phoenix.Component

  import AlterneraWeb.Components.Disclosure, only: [disclosure_chevron: 1]
  import AlterneraWeb.Components.FilterActions, only: [clear_filters_button: 1, refresh_button: 1]
  import AlterneraWeb.Components.Icon, only: [icon: 1]

  alias Phoenix.LiveView.JS

  attr :id, :string, required: true, doc: "the filter form's id"
  attr :active_filter_count, :integer, default: 0
  attr :filter_event, :string, default: "update_filters"
  attr :clear_event, :string, default: "clear_filters"

  attr :refresh_event, :any,
    default: "refresh_list",
    doc: "the event Refresh sends; nil draws no Refresh, for a list with nothing to reload it"

  attr :refresh_id, :string, default: nil
  attr :loading, :boolean, default: false
  attr :target, :any, default: nil

  slot :inner_block, required: true, doc: "the filters, `compact`"

  slot :left,
    doc: "the second line's left side: the grouping; without it there is no second line"

  slot :right,
    doc:
      "the second line's right side: count, versions, view; without `left`, " <>
        "it ends the first line"

  slot :below, doc: "a line of its own under both, such as the opened compile controls"

  def list_toolbar(assigns) do
    ~H"""
    <div class="alternera-card alternera-toolbar">
      <div class="alternera-toolbar-row" data-palette-section="Filters">
        <%!-- A plain <form>, not <.form>, and with phx-submit: see
             `AlterneraFilterPanel`. --%>
        <form
          id={@id}
          phx-change={@filter_event}
          phx-submit={@filter_event}
          phx-target={@target}
          class={
            [
              "flex flex-1 flex-wrap items-center gap-2",
              # Beside the count, the fields keep their width and the count
              # moves to a line under them where the two do not fit.
              if(@left == [], do: "min-w-[16rem]", else: "min-w-0")
            ]
          }
        >
          {render_slot(@inner_block)}
          <.clear_filters_button
            disabled={@active_filter_count == 0}
            phx-click={@clear_event}
            phx-target={@target}
          />
        </form>
        <%= if @left == [] do %>
          {render_slot(@right)}
        <% end %>
        <.refresh_button
          :if={@refresh_event}
          id={@refresh_id}
          compact
          loading={@loading}
          phx-click={@refresh_event}
          phx-target={@target}
        />
      </div>
      <%!-- One flow of controls, so a narrow line fills before it breaks;
           `shown_count/1`, first on the right, pushes the rest over. --%>
      <div :if={@left != []} class="alternera-toolbar-row" data-palette-section="View">
        {render_slot(@left)}
        {render_slot(@right)}
      </div>
      {render_slot(@below)}
    </div>
    """
  end

  attr :shown, :integer, required: true
  attr :total, :integer, required: true
  attr :noun, :string, required: true, doc: "plural: \"tests\""
  attr :loading, :boolean, default: false

  @doc "\"Showing 12 of 340 tests\"."
  def shown_count(assigns) do
    ~H"""
    <span class="ml-auto whitespace-nowrap text-xs text-gray-600 dark:text-gray-300">
      {if @loading and @shown == 0,
        do: "Loading…",
        else: "Showing #{@shown} of #{@total} #{@noun}"}
    </span>
    """
  end

  attr :id, :string, required: true, doc: "the panel it opens is `<id>-panel`"
  attr :title, :string, default: nil
  attr :open, :boolean, default: false, doc: "open as the page loads"
  slot :inner_block, required: true, doc: "what stands in the panel, in short"

  @doc """
  The button that opens a panel in the toolbar's `:below`, in the browser:
  the panel is always in the page, so what it holds is a `JS` command away
  and a patch keeps it as the user left it.
  """
  def panel_button(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      title={@title}
      aria-expanded={to_string(@open)}
      aria-controls={"#{@id}-panel"}
      phx-click={
        JS.toggle_class("hidden", to: "##{@id}-panel")
        |> JS.toggle_attribute({"aria-expanded", "true", "false"})
        |> JS.toggle_attribute({"data-open", "true"}, to: "##{@id} .alternera-chevron")
      }
      class="alternera-btn alternera-btn-secondary alternera-btn-sm gap-1.5"
    >
      {render_slot(@inner_block)}
      <.disclosure_chevron open={@open} size={:sm} />
    </button>
    """
  end

  attr :id, :string, required: true, doc: "the row of levels, on the `SortableGroupBy` hook"
  attr :form_id, :string, required: true, doc: "the \"+ Add level\" form"
  attr :keys, :list, required: true, doc: "the levels in order: a key, or `{key, label}`"
  attr :unused, :list, default: [], doc: "the keys that can be added, as `keys`"
  attr :add_event, :string, default: "add_group_key_select"
  attr :remove_id_prefix, :string, default: nil, doc: "gives each remove button an id"
  attr :collapse_event, :string, default: "collapse_all_labels_nodes"
  attr :collapse_id, :string, default: nil
  attr :can_collapse, :boolean, default: false, doc: "something is open"
  attr :expand_event, :string, default: nil
  attr :expand_id, :string, default: nil
  attr :target, :any, default: nil
  slot :inner_block, doc: "controls of the caller's own, before Collapse all"

  @doc """
  The levels a tree groups by: a pill each, dragged to reorder
  (`reorder_group_keys`) and removed with its cross (`remove_group_key`), a
  select that adds one, and Collapse all.
  """
  def organize_by(assigns) do
    ~H"""
    <span class="text-xs text-gray-600 dark:text-gray-300">Organize by</span>
    <div id={@id} phx-hook="SortableGroupBy" class="flex flex-wrap items-center gap-1.5">
      <div
        :for={{key, label} <- pairs(@keys)}
        class={[
          "group-key-pill inline-flex items-center gap-1 rounded-full bg-blue-600 px-2.5 py-0.5 text-xs font-medium text-white whitespace-nowrap",
          length(@keys) > 1 && "drag-handle cursor-grab"
        ]}
      >
        <.icon :if={length(@keys) > 1} name="hero-bars-2" class="h-3 w-3 opacity-60" />
        {label}
        <button
          type="button"
          id={@remove_id_prefix && "#{@remove_id_prefix}#{key}"}
          phx-click="remove_group_key"
          phx-target={@target}
          phx-value-key={key}
          class="cursor-pointer rounded-full p-0.5 hover:bg-blue-800"
          title={"Remove grouping by #{label}"}
          aria-label={"Remove grouping by #{label}"}
        >
          <.icon name="hero-x-mark" class="h-3 w-3" />
        </button>
      </div>
    </div>
    <form :if={@unused != []} id={@form_id} phx-change={@add_event} phx-target={@target}>
      <select name="key" aria-label="Add a grouping level" class="alternera-input-xs w-28">
        <option value="">+ Add level</option>
        <option :for={{key, label} <- pairs(@unused)} value={key}>{label}</option>
      </select>
    </form>
    {render_slot(@inner_block)}
    <button
      :if={@expand_event}
      type="button"
      id={@expand_id}
      phx-click={@expand_event}
      phx-target={@target}
      class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
    >
      <.icon name="hero-chevron-double-down" class="h-3.5 w-3.5" /> Expand all
    </button>
    <%!-- Keyboard-reachable counterpart to Alt-clicking a chevron. Hidden
         when nothing is open, so it never offers a no-op. --%>
    <button
      :if={@can_collapse}
      type="button"
      id={@collapse_id}
      phx-click={@collapse_event}
      phx-target={@target}
      title="Collapse every group in the tree"
      class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
    >
      <.icon name="hero-chevron-double-up" class="h-3.5 w-3.5" /> Collapse all
    </button>
    """
  end

  defp pairs(keys) do
    Enum.map(keys, fn
      {key, label} -> {key, label}
      key -> {key, key}
    end)
  end

  attr :id, :string, required: true
  attr :failing, :integer, required: true
  attr :updates, :integer, required: true

  attr :only, :atom,
    default: nil,
    doc: "what the list is narrowed to: `:failing`, `:updates` or nil"

  attr :waiting, :boolean,
    default: false,
    doc: "something waits outside the list, for a review button only"

  attr :target, :any, default: nil
  slot :inner_block, doc: "the review buttons"

  @doc """
  What needs looking at in a list, over it: how many fail and how many
  updates wait, each narrowing the list to them (`show_only` with `kind`),
  and the caller's review buttons. Nothing to look at, nothing drawn.
  """
  def attention_strip(assigns) do
    ~H"""
    <div
      :if={@failing > 0 or @updates > 0 or @only != nil or @waiting}
      id={@id}
      data-palette-section="Actions"
      class={[
        "alternera-card mb-3 flex flex-wrap items-center gap-x-4 gap-y-2 border-l-4 px-3 py-2",
        if(@failing > 0,
          do: "border-l-orange-500 dark:border-l-orange-500",
          else: "border-l-amber-500 dark:border-l-amber-500"
        )
      ]}
    >
      <span class={[
        "inline-flex items-center gap-1.5 text-sm font-medium",
        if(@failing > 0,
          do: "text-orange-700 dark:text-orange-300",
          else: "text-amber-700 dark:text-amber-300"
        )
      ]}>
        <.icon name="hero-exclamation-circle" class="h-4 w-4" /> Needs attention
      </span>
      <div
        :if={@failing > 0 or @updates > 0 or @only != nil}
        class="flex flex-wrap items-center gap-1.5"
      >
        <span class="text-xs text-gray-600 dark:text-gray-300">Show only</span>
        <.only_button
          :if={@failing > 0}
          id={"#{@id}-failing"}
          kind={:failing}
          count={@failing}
          only={@only}
          target={@target}
        />
        <.only_button
          :if={@updates > 0}
          id={"#{@id}-updates"}
          kind={:updates}
          count={@updates}
          only={@only}
          target={@target}
        />
        <button
          :if={@only}
          type="button"
          id={"#{@id}-all"}
          phx-click="show_only"
          phx-target={@target}
          phx-value-kind="all"
          class="text-xs text-blue-700 underline hover:text-blue-900 dark:text-blue-300 dark:hover:text-blue-200"
        >
          Show all
        </button>
      </div>
      <div class="ml-auto flex flex-wrap items-center gap-2">{render_slot(@inner_block)}</div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :kind, :atom, required: true
  attr :count, :integer, required: true
  attr :only, :atom, required: true
  attr :target, :any, required: true

  # Pressed again, it shows everything.
  defp only_button(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      phx-click="show_only"
      phx-target={@target}
      phx-value-kind={if @only == @kind, do: "all", else: @kind}
      aria-pressed={to_string(@only == @kind)}
      class={[
        "alternera-pill cursor-pointer gap-1 hover:opacity-80 aria-pressed:ring-2 aria-pressed:ring-current",
        attention_pill(@kind)
      ]}
    >
      <.icon name={attention_icon(@kind)} class="h-3 w-3" />{attention_label(@kind, @count)}
    </button>
    """
  end

  attr :id, :string, default: nil
  attr :kind, :atom, required: true, values: [:failing, :updates]
  attr :count, :integer, required: true
  attr :path, :string, required: true
  attr :title, :string, required: true
  attr :target, :any, default: nil
  attr :rest, :global

  @doc """
  A tree group's count of what fails or waits under it: pressed, it narrows
  the tree to that and opens the way there (`show_only` with the group's
  `path`).
  """
  def attention_count(assigns) do
    ~H"""
    <button
      :if={@count > 0}
      type="button"
      id={@id}
      phx-click="show_only"
      phx-target={@target}
      phx-value-kind={@kind}
      phx-value-path={@path}
      title={@title}
      class={["alternera-pill cursor-pointer gap-1 px-1.5 hover:opacity-80", attention_pill(@kind)]}
      {@rest}
    >
      <.icon name={attention_icon(@kind)} class="h-3 w-3" />{attention_label(@kind, @count)}
    </button>
    """
  end

  defp attention_pill(:failing), do: "alternera-pill-orange"
  defp attention_pill(:updates), do: "alternera-pill-yellow"

  defp attention_icon(:failing), do: "hero-x-circle"
  defp attention_icon(:updates), do: "hero-exclamation-circle"

  defp attention_label(:failing, n), do: "#{n} failing"
  defp attention_label(:updates, 1), do: "1 update"
  defp attention_label(:updates, n), do: "#{n} updates"
end

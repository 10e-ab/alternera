defmodule AlterneraWeb.Components.ListView do
  @moduledoc """
  The pieces the Pipelines list and the Tests list share, and the Tree/Table
  toggle Search shares with them: the view toggle, a record's label chips,
  the bar of active label filters, the shell of a tree leaf row, and a tree
  group's switch and menu items.

  Every event goes to `target` when one is given (the Tests list is a live
  component) and to the LiveView otherwise; a `nil` target leaves
  `phx-target` off. Event names stay with the caller where they differ.
  """
  use Phoenix.Component

  import AlterneraWeb.Components.Icon, only: [icon: 1]
  import AlterneraWeb.Components.Disclosure, only: [disclosure_chevron: 1]
  import AlterneraWeb.Components.ListChangeChip, only: [change_dot: 1]
  import AlterneraWeb.Components.EnabledSwitch, only: [switch_button: 1]
  import AlterneraWeb.Components.AlterneraExpandableTree, only: [indent: 1]

  @doc """
  The Tree/Table toggle group. `mode` is the current view; `tree_mode` is
  the atom the caller's tree view goes by (`:labels` or `:tree`), sent as
  `phx-value-mode` with `event`. `id_prefix` gives the two buttons ids
  (`<prefix>-tree`, `<prefix>-table`). `views` adds a button each after
  Table (the Resources page's package views): `%{id, label, icon}`, sent
  as `phx-value-mode={id}`, pressed while `mode` is `{:view, id}`, with
  the id `<prefix>-<id>`.
  """
  attr :mode, :any, required: true
  attr :views, :list, default: []
  attr :tree_mode, :atom, default: :labels
  attr :event, :string, default: "switch_view"
  attr :target, :any, default: nil
  attr :id_prefix, :string, default: nil

  def view_toggle(assigns) do
    ~H"""
    <%!-- One box, so that a row that wraps on a narrow window keeps the
         label beside its buttons. --%>
    <div class="inline-flex items-center gap-2">
      <div role="group" aria-label="View" class="alternera-segmented">
        <button
          type="button"
          id={@id_prefix && "#{@id_prefix}-tree"}
          phx-click={@event}
          phx-target={@target}
          phx-value-mode={@tree_mode}
          aria-pressed={to_string(@mode == @tree_mode)}
          class="alternera-segment px-3 py-1.5"
        >
          <.icon name="hero-bars-3-bottom-left" class="w-3.5 h-3.5 mr-1 inline" /> Tree
        </button>
        <button
          type="button"
          id={@id_prefix && "#{@id_prefix}-table"}
          phx-click={@event}
          phx-target={@target}
          phx-value-mode="table"
          aria-pressed={to_string(@mode == :table)}
          class="alternera-segment px-3 py-1.5"
        >
          <.icon name="hero-table-cells" class="w-3.5 h-3.5 mr-1 inline" /> Table
        </button>
        <button
          :for={view <- @views}
          type="button"
          id={@id_prefix && "#{@id_prefix}-#{view.id}"}
          phx-click={@event}
          phx-target={@target}
          phx-value-mode={view.id}
          aria-pressed={to_string(@mode == {:view, view.id})}
          title={Map.get(view, :description)}
          class="alternera-segment px-3 py-1.5"
        >
          <.icon name={Map.get(view, :icon) || "hero-squares-2x2"} class="w-3.5 h-3.5 mr-1 inline" /> {view.label}
        </button>
      </div>
    </div>
    """
  end

  @doc """
  A record's labels, each a button that narrows the list to records
  carrying that label (`filter_by_label`). The active label filters show
  above the list, where each can be removed again. `data-no-expand` keeps a
  click in an expanded table row from also collapsing the row.
  """
  attr :labels, :map, default: nil
  attr :target, :any, default: nil

  def label_filter_chips(assigns) do
    ~H"""
    <div :if={is_map(@labels) && map_size(@labels) > 0}>
      <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Labels:</span>
      <div class="flex flex-wrap gap-1 mt-1">
        <button
          :for={{key, value} <- Enum.sort(@labels)}
          type="button"
          data-no-expand="true"
          phx-click="filter_by_label"
          phx-target={@target}
          phx-value-key={key}
          phx-value-label={value}
          class="alternera-pill alternera-pill-indigo px-1.5 font-normal hover:bg-indigo-200 dark:hover:bg-indigo-900/50 cursor-pointer"
          title={"Filter by #{key}: #{value}"}
        >
          {key}: {value}
        </button>
      </div>
    </div>
    """
  end

  @doc """
  The bar of active label filters above a list: one removable chip per
  filter (`remove_label_filter`) and a Clear all (`clear_label_filters`).
  Renders nothing while no filter is set.
  """
  attr :filters, :map, required: true
  attr :target, :any, default: nil

  def active_label_filters(assigns) do
    ~H"""
    <div :if={map_size(@filters) > 0} class="flex items-center gap-2 mb-3 flex-wrap">
      <span class="text-xs text-gray-500 dark:text-gray-300">Labels:</span>
      <button
        :for={{key, value} <- Enum.sort(@filters)}
        type="button"
        phx-click="remove_label_filter"
        phx-target={@target}
        phx-value-key={key}
        class="alternera-pill alternera-pill-round alternera-pill-indigo gap-1 font-normal hover:bg-indigo-200 dark:hover:bg-indigo-900/50 cursor-pointer"
        title={"Remove filter #{key}: #{value}"}
      >
        <span class="font-medium">{key}:</span>
        <span>{value}</span>
        <.icon name="hero-x-mark" class="w-3 h-3" />
      </button>
      <button
        type="button"
        phx-click="clear_label_filters"
        phx-target={@target}
        class="text-xs text-gray-500 hover:text-gray-700 dark:text-gray-300 dark:hover:text-gray-200"
      >
        Clear all
      </button>
    </div>
    """
  end

  @doc """
  The shell of a tree leaf (a `tree_leaf/1` renderer for
  `AlterneraExpandableTree`), on the columns of its card: the clickable row
  with its chevron, name line and description, its status cells, its switch
  and its actions, and the expanded details panel under it.

  A click on the row sends `toggle_tree_expand` with `phx-value-path`; extra
  `phx-value-*` attributes ride along on the row. The `:tag` slot goes before
  the name, `:badges` after its change dot, `:status` gives the cells before
  the count's column (one `tree_cell/1` each), `:switch` and `:actions` the
  two after it (whose clicks stop at `noop`), and the inner block is the
  expanded panel's content.

  `main-row-content` with `data-row-id`, `data-expanded` and
  `data-expand-label` is what the command palette reads to offer the row as
  "Expand: <name>", the name the table view gives it.
  """
  attr :path, :string, required: true
  attr :depth, :integer, required: true
  attr :expanded, :boolean, required: true
  attr :item_id, :any, required: true
  attr :name, :string, required: true, doc: "the name shown"
  attr :expand_label, :string, required: true, doc: "the palette's name for the row"

  attr :aria_label, :string,
    required: true,
    doc: "the expand button's name: the row's, with no verb, as aria-expanded says open or shut"

  attr :description, :string, default: nil

  attr :muted, :boolean,
    default: false,
    doc: "the record is switched off: the name side is dimmed as a hint (`data-muted`)"

  attr :change_mark, :any, default: nil
  attr :target, :any, default: nil
  attr :rest, :global, doc: "extra `phx-value-*` attributes for the row's click"

  slot :tag
  slot :badges
  slot :status
  slot :switch
  slot :actions
  slot :inner_block

  def tree_leaf_row(assigns) do
    ~H"""
    <div
      class="main-row-content alternera-tree-row cursor-pointer"
      phx-click="toggle_tree_expand"
      phx-target={@target}
      phx-value-path={@path}
      data-tree-node="leaf"
      data-change-row={@item_id}
      data-row-id={@path}
      data-expanded={@expanded && "true"}
      data-expand-label={@expand_label}
      data-muted={@muted && "true"}
      {@rest}
    >
      <div class="flex min-w-0 items-center gap-2 py-1" style={indent(@depth)}>
        <%!-- The row is a mouse-only div; this button makes it expandable
             from the keyboard, its click bubbling to the row's phx-click. The
             palette already offers the row itself, hence data-palette-exclude. --%>
        <button
          type="button"
          aria-expanded={to_string(@expanded)}
          aria-label={@aria_label}
          data-palette-exclude
          class="alternera-icon-btn p-0"
        >
          <.disclosure_chevron open={@expanded} size={:sm} class="text-gray-400" />
        </button>
        <div class="min-w-0 flex-1">
          <div class="flex items-center gap-2">
            {render_slot(@tag)}
            <span class="text-sm text-gray-900 dark:text-white truncate" title={@name}>
              {@name}
            </span>
            <.change_dot id={to_string(@item_id)} mark={@change_mark} />
            {render_slot(@badges)}
          </div>
          <div
            :if={@description && @description != ""}
            class="alternera-tree-wide text-xs text-gray-500 dark:text-gray-300 truncate"
            title={@description}
          >
            {@description}
          </div>
        </div>
      </div>
      {render_slot(@status)}
      <span></span>
      <div class="flex items-center" phx-click="noop" phx-target={@target}>
        {render_slot(@switch)}
      </div>
      <div class="flex items-center justify-end" phx-click="noop" phx-target={@target}>
        {render_slot(@actions)}
      </div>
    </div>
    <div
      :if={@expanded}
      class="mb-2 mr-3 rounded-r-lg border-l-2 border-blue-400 bg-gray-50 px-4 py-3 dark:bg-gray-900/40"
      style={"margin-left: #{@depth * 16 + 20}px"}
    >
      {render_slot(@inner_block)}
    </div>
    """
  end

  @doc """
  One action in a tree group's menu (`<.actions_menu>`): an item sending
  `event` with the group's `phx-value-path`. `running` swaps the icon for a
  spinning arrow; `danger` is for the one that deletes, last in the menu.
  """
  attr :event, :string, required: true
  attr :path, :string, required: true
  attr :icon, :string, required: true
  attr :title, :string, default: nil, doc: "what it does, where its words do not say it all"
  attr :target, :any, default: nil
  attr :disabled, :boolean, default: false
  attr :running, :boolean, default: false
  attr :danger, :boolean, default: false
  attr :rest, :global, include: ~w(data-confirm)
  slot :inner_block, required: true

  def group_menu_item(assigns) do
    ~H"""
    <button
      type="button"
      phx-click={@event}
      phx-target={@target}
      phx-value-path={@path}
      disabled={@disabled}
      title={@title}
      class={[
        "alternera-menu-item gap-2 disabled:cursor-default disabled:opacity-60",
        @danger && "alternera-menu-item-danger"
      ]}
      {@rest}
    >
      <.icon
        name={if @running, do: "hero-arrow-path", else: @icon}
        class={["h-4 w-4 shrink-0", @running && "animate-spin"]}
      />
      <span>{render_slot(@inner_block)}</span>
    </button>
    """
  end

  @doc """
  The Enable all and Disable all of a tree group's menu, each while some leaf
  is not so already. The switch beside the menu turns a half-on group on;
  only the menu can turn it off.
  """
  attr :node, :map, required: true
  attr :enable_event, :string, required: true
  attr :disable_event, :string, required: true
  attr :target, :any, default: nil

  def group_enable_items(assigns) do
    ~H"""
    <.group_menu_item
      :if={@node.enabled_count < @node.total_count}
      event={@enable_event}
      target={@target}
      path={@node.group.path}
      icon="hero-check-circle"
      disabled={@node.busy?}
    >
      Enable all
    </.group_menu_item>
    <.group_menu_item
      :if={@node.enabled_count > 0}
      event={@disable_event}
      target={@target}
      path={@node.group.path}
      icon="hero-no-symbol"
      disabled={@node.busy?}
    >
      Disable all
    </.group_menu_item>
    """
  end

  @doc """
  A tree group's on/off switch: on when every leaf
  under the group is enabled, its knob halfway along the off track
  (`data-mixed`) when only some are. A click sends `enable_event`, or
  `disable_event` once all are on, with the group's `phx-value-path`.
  Disabled while a bulk action runs on the group (`busy?`), and disabled
  with no event at all when `can_write` is false. Its spoken name carries
  the count, as aria-checked alone says "off" for a half-on group.
  """
  attr :id, :string, required: true
  attr :node, :map, required: true, doc: "the tree node: `group`, counts, `busy?`, `running`"
  attr :noun, :string, required: true, doc: "what the leaves are, plural: \"pipelines\""
  attr :enable_event, :string, required: true
  attr :disable_event, :string, required: true
  attr :target, :any, default: nil
  attr :can_write, :boolean, default: true

  def group_enabled_switch(assigns) do
    %{enabled_count: on, total_count: total} = assigns.node
    all_on? = total > 0 and on == total

    assigns =
      assign(assigns,
        all_on?: all_on?,
        mixed?: on > 0 and not all_on?,
        count: "#{on} of #{total} on",
        group: "group #{assigns.node.group.key}: #{assigns.node.group.value}",
        event: if(all_on?, do: assigns.disable_event, else: assigns.enable_event)
      )

    ~H"""
    <.switch_button
      id={@id}
      checked={@all_on?}
      data-mixed={@mixed? && "true"}
      disabled={not @can_write or @node.busy?}
      phx-click={@can_write && @event}
      phx-target={@target}
      phx-value-path={@node.group.path}
      aria-label={"All #{@noun} on in #{@group} (#{@count})"}
      palette_label={"#{if @all_on?, do: "Disable", else: "Enable"} all #{@noun} in #{@group}"}
      title={@count}
      class={("enable" in @node.running or "disable" in @node.running) && "animate-pulse"}
    />
    """
  end
end

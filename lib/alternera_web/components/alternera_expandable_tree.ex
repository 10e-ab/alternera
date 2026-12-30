defmodule AlterneraWeb.Components.AlterneraExpandableTree do
  @moduledoc """
  A tree of label groups whose leaves the caller renders.

  The tree counterpart to `AlterneraWeb.Components.AlterneraExpandableTable`:
  this owns the branches — grouping, indentation, the expand/collapse toggle,
  the subtree count and the recursion — and nothing about what is being
  grouped. Pipelines and tests share every one of those and agree on nothing about
  a leaf, which is why they each carried a copy of the branch markup before
  this existed.

  It renders entries from `entries/5`, built from the shape the grouping
  code already produces:

      {:group, %{path:, key:, value:, count:, children:}}
      {kind, item, path}

  The leaf tag is not matched on, so a caller can keep emitting `{:pipeline, ...}`
  or `{:test, ...}`; only `:group` is reserved.

  Every row lies on the columns of the card around it (`tree_card/1`): the
  name, then the caller's cells, with the group's count between them.

  The domain markup comes from a `renderer` module, which defines four
  function components:

    * `tree_leaf/1` — the whole leaf row, including its own click wiring and
      any expanded detail panel. Gets `item`, `path`, `depth`, `expanded?`,
      the leaf's `state` and `ctx`.
    * `tree_node_badges/1` — anything to show beside a group's name, such as
      the clock of a schedule. Gets `node` and `ctx`.
    * `tree_node_status/1` — a group's cells before the count, such as a
      failure tally: one `tree_cell/1` per column. Gets `node` and `ctx`.
    * `tree_node_actions/1` — a group's cells after the count: its on/off
      switch and its actions menu. Gets `node` and `ctx`.

  `node` holds the `group` (without its children), `busy?`, the
  `enabled_count` / `total_count` of the subtree, `running` (the bulk actions
  running on this very node, as strings) and whatever the caller's
  `node_state` function adds. `ctx` is the caller's shared, rarely changing
  context, such as its `@myself`.

  Why entries, a renderer module and a component per level rather than slots
  and a recursive function component: every one of those re-sent the whole
  tree on every toggle. Slot entries hold closures, which never compare
  equal, so everything reading them re-rendered on every render; each node
  read the expansion and bulk-action sets as `<% x = ... %>` locals, which
  are not change-tracked; and a function component rendered inside a changed
  comprehension entry has no previous render to diff against. An entry now
  carries its own state, a renderer is an atom, and each expanded group's
  children live in a `AlterneraWeb.Components.AlterneraExpandableTreeLevel`
  that keeps its own last render, so a toggle sends the nodes it moved.

  A level of more than 50 leaves shows the first ones and a button for the
  next (`shown`, `show_more_leaves` with the level's `path`): one group of a
  thousand tests is otherwise a thousand rows, and their menus with them.

  Two events are fixed, because both callers name them the same:
  `toggle_labels_node` (a group's toggle, which covers its row) and
  `show_more_leaves`. Pass `target` when the caller is a LiveComponent; a nil
  target renders no `phx-target` at all.
  """
  use Phoenix.Component

  import AlterneraWeb.Components.Disclosure, only: [disclosure_chevron: 1]

  alias AlterneraWeb.Components.AlterneraExpandableTreeLevel
  alias AlterneraWeb.Live.Shared.TreePaths
  alias Phoenix.LiveView.TagEngine

  @page 50

  @doc """
  The key under which a bulk action on a node is tracked while it runs.
  """
  def node_bulk_key(path, action), do: "#{path}:#{action}"

  @doc """
  Busy while a bulk action runs on this node, an ancestor, or a descendant —
  their item sets overlap, so concurrent actions would race on the same rows.
  """
  def node_busy?(node_bulk_running, path) do
    Enum.any?(node_bulk_running, fn key ->
      case String.split(key, ":", parts: 2) do
        [running_path, _action] -> TreePaths.overlap?(running_path, path)
        _ -> false
      end
    end)
  end

  @doc """
  How many leaves under these nodes are enabled, and how many there are. A
  leaf with no `enabled` field (a stored schema) counts as not enabled.
  """
  def subtree_enabled_counts(nodes) do
    Enum.reduce(nodes, {0, 0}, fn
      {:group, group}, {enabled, total} ->
        {child_enabled, child_total} = subtree_enabled_counts(group.children)
        {enabled + child_enabled, total + child_total}

      {_kind, item, _path}, {enabled, total} ->
        {if(Map.get(item, :enabled, false), do: enabled + 1, else: enabled), total + 1}
    end)
  end

  @doc """
  One entry per node, carrying everything the node renders from.

  `node_state` gets a group (with its children) and returns extra fields for
  its `node`; `leaf_state` gets a leaf's item and whether it is expanded and
  returns its `state`. Keep both to plain values that change only when what
  the node shows does: an entry that compares equal to its last render sends
  nothing. A collapsed group's children are not walked; they are not
  rendered.

  `shown` holds how many leaves a level shows past the first #{@page}, by the
  path of its group (`""` for a tree without groups). An expanded leaf is
  always among them: a link or a review that opened it must find it.
  """
  def entries(
        nodes,
        expanded,
        node_bulk_running,
        node_state \\ fn _group -> %{} end,
        leaf_state \\ fn _item, _expanded? -> %{} end,
        shown \\ %{}
      ) do
    level(nodes, "", {expanded, node_bulk_running, node_state, leaf_state, shown})
  end

  defp level(nodes, parent, {expanded, node_bulk_running, node_state, leaf_state, shown} = opts) do
    total = Enum.count(nodes, &(elem(&1, 0) != :group))
    limit = leaf_limit(nodes, total, Map.get(shown, parent, @page), expanded)

    # A level holds groups or leaves, never both, so its first `limit` nodes
    # are leaves whenever anything is cut.
    drawn = if total > limit, do: Enum.take(nodes, limit), else: nodes

    node_entries(drawn, opts, expanded, node_bulk_running, node_state, leaf_state) ++
      if(total > limit,
        do: [
          %{
            kind: :more,
            path: "#{parent}.more",
            parent: parent,
            shown: limit,
            total: total,
            next: min(total - limit, @page)
          }
        ],
        else: []
      )
  end

  defp leaf_limit(_nodes, total, wanted, _expanded) when total <= wanted, do: wanted

  defp leaf_limit(nodes, _total, wanted, expanded) do
    nodes
    |> Enum.with_index(1)
    |> Enum.reduce(wanted, fn
      {{_kind, _item, path}, position}, limit when position > limit ->
        if MapSet.member?(expanded, path), do: position, else: limit

      _node, limit ->
        limit
    end)
  end

  @doc """
  `shown` after `show_more_leaves` on the level at `path`: #{@page} more than
  are drawn, which an expanded leaf can have made more than `shown` says.
  """
  def show_more(shown, nodes, expanded, path) do
    case level_limit(shown, nodes, expanded, path) do
      nil -> shown
      limit -> Map.put(shown, path, limit + @page)
    end
  end

  @doc """
  `shown` when what is expanded goes from `before` to `now`: a level that
  reached down to a leaf now closed keeps its length, so the leaf that was
  just closed, and those above it, stay where they are.
  """
  def keep_shown(shown, nodes, before, now) do
    before
    |> MapSet.difference(now)
    |> Enum.map(&(TreePaths.parent(&1) || ""))
    |> Enum.uniq()
    |> Enum.reduce(shown, fn parent, acc ->
      case level_limit(shown, nodes, before, parent) do
        limit when is_integer(limit) and limit > @page -> Map.put(acc, parent, limit)
        _ -> acc
      end
    end)
  end

  # How many leaves the level under `parent` draws, nil when it is gone.
  defp level_limit(shown, nodes, expanded, parent) do
    level =
      case {parent, parent != "" && TreePaths.find_group(nodes, parent)} do
        {"", _} -> nodes
        {_, nil} -> nil
        {_, group} -> group.children
      end

    if level do
      total = Enum.count(level, &(elem(&1, 0) != :group))
      leaf_limit(level, total, Map.get(shown, parent, @page), expanded)
    end
  end

  @doc "The ids of every leaf in `nodes`, as strings."
  def leaf_ids(nodes) do
    Enum.flat_map(nodes, fn
      {:group, group} -> leaf_ids(group.children)
      {_kind, item, _path} -> [to_string(item.id)]
    end)
  end

  @doc """
  The nodes whose leaves `keep?` accepts, and the groups that hold one, each
  with its count of them. Paths stay as they were, so what is open, a link
  to a row and an action on a group still name the same node.
  """
  def prune(nodes, keep?) do
    Enum.flat_map(nodes, fn
      {:group, group} ->
        case prune(group.children, keep?) do
          [] -> []
          children -> [{:group, %{group | children: children, count: count_leaves(children)}}]
        end

      {_kind, item, _path} = leaf ->
        if keep?.(item), do: [leaf], else: []
    end)
  end

  defp count_leaves(nodes) do
    Enum.reduce(nodes, 0, fn
      {:group, group}, count -> count + group.count
      _leaf, count -> count + 1
    end)
  end

  @doc "The path of every group in `nodes`, at any depth."
  def group_paths(nodes) do
    Enum.flat_map(nodes, fn
      {:group, group} -> [group.path | group_paths(group.children)]
      _leaf -> []
    end)
  end

  defp node_entries(nodes, opts, expanded, node_bulk_running, node_state, leaf_state) do
    Enum.map(nodes, fn
      {:group, group} ->
        expanded? = MapSet.member?(expanded, group.path)
        {enabled_count, total_count} = subtree_enabled_counts(group.children)
        info = Map.delete(group, :children)

        node =
          group
          |> node_state.()
          |> Map.merge(%{
            group: info,
            busy?: node_busy?(node_bulk_running, group.path),
            running: running_actions(node_bulk_running, group.path),
            enabled_count: enabled_count,
            total_count: total_count
          })

        children =
          if expanded?, do: level(group.children, group.path, opts), else: []

        %{
          kind: :group,
          path: group.path,
          group: info,
          expanded?: expanded?,
          node: node,
          children: children
        }

      {_kind, item, path} ->
        expanded? = MapSet.member?(expanded, path)

        %{
          kind: :leaf,
          path: path,
          item: item,
          expanded?: expanded?,
          state: leaf_state.(item, expanded?)
        }
    end)
  end

  defp running_actions(node_bulk_running, path) do
    prefix = path <> ":"

    for key <- node_bulk_running,
        String.starts_with?(key, prefix),
        into: MapSet.new(),
        do: String.replace_prefix(key, prefix, "")
  end

  attr :id, :string, default: nil

  attr :layout, :string,
    required: true,
    values: ~w(tests pipelines search resources),
    doc: "the list, which names its column widths in app.css (`alternera-tree-<layout>`)"

  attr :title, :string, required: true, doc: "the name column's heading: the levels, `host › app`"

  slot :col, doc: "a column's heading, in order" do
    attr :class, :string
  end

  slot :inner_block, required: true

  @doc """
  The card a tree is drawn in: its header row and the columns every row
  below lies on.
  """
  def tree_card(assigns) do
    ~H"""
    <div id={@id} class="alternera-card alternera-tree">
      <div class={["alternera-tree-body", "alternera-tree-#{@layout}"]}>
        <div class="alternera-tree-row alternera-tree-head">
          <span class="truncate" title={@title}>{@title}</span>
          <span :for={col <- @col} class={["truncate", col[:class]]}>{render_slot(col)}</span>
        </div>
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  attr :class, :any, default: nil
  slot :inner_block

  @doc "One cell of a tree row after its name. Empty, it still takes its column."
  def tree_cell(assigns) do
    ~H"""
    <div class={["alternera-tree-cell", @class]}>{render_slot(@inner_block)}</div>
    """
  end

  @doc "Where a row at `depth` starts, as a style."
  def indent(depth, extra \\ 0), do: "padding-left: #{depth * 16 + 12 + extra}px"

  attr :key, :string, required: true
  attr :value, :string, required: true
  attr :missing, :boolean, default: false, doc: "the \"(no host)\" group"
  attr :mono, :boolean, default: false

  @doc """
  A group's name: the label it groups by, then its value on one line, whole
  in the tooltip.
  """
  def group_name(assigns) do
    ~H"""
    <span class="alternera-tree-key">{@key}</span>
    <span
      class={[
        "min-w-0 truncate",
        @mono && "font-mono",
        if(@missing,
          do: "italic text-gray-600 dark:text-gray-300",
          else: "text-gray-900 dark:text-white"
        )
      ]}
      title={@value}
    >
      {@value}
    </span>
    """
  end

  attr :entries, :list, required: true, doc: "from `entries/5`"
  attr :renderer, :atom, required: true, doc: "the module defining the tree_* components"
  attr :ctx, :map, default: %{}, doc: "shared context handed to every renderer component"
  attr :depth, :integer, default: 0

  attr :trail, :list,
    default: [],
    doc: "`key: value` of each group above, so a group's toggle is named by its path"

  attr :target, :any,
    default: nil,
    doc: "phx-target for a LiveComponent caller; omitted entirely when nil"

  attr :id_prefix, :string,
    default: "tree",
    doc: "distinguishes the toggle ids when two trees can appear on one page"

  def alternera_expandable_tree(assigns) do
    ~H"""
    <div :for={entry <- @entries} :key={entry.path}>
      <%= case entry.kind do %>
        <% :group -> %>
          <%!-- data-tree-path: the live lists pulse a collapsed group when a
               record under it changed (ListChangeMarks, spec 061). --%>
          <div
            class={["alternera-tree-row", @depth == 0 && "alternera-tree-root"]}
            data-tree-path={entry.path}
          >
            <div class="flex min-w-0 items-center gap-2" style={indent(@depth)}>
              <button
                type="button"
                id={"#{@id_prefix}-group-toggle-#{dom_path(entry.path)}"}
                phx-click="toggle_labels_node"
                phx-target={@target}
                phx-value-path={entry.path}
                data-tree-node="group"
                aria-label={"#{if entry.expanded?, do: "Collapse", else: "Expand"} group: #{Enum.join(@trail ++ [group_label(entry.group)], " › ")}"}
                aria-expanded={to_string(entry.expanded?)}
                title={entry.group.value}
                data-tree-name={entry.group.value}
                class="alternera-tree-toggle flex min-w-0 items-center gap-2 text-left"
              >
                <.disclosure_chevron open={entry.expanded?} class="text-gray-400" />
                <.group_name
                  key={entry.group.key}
                  value={entry.group.value}
                  missing={Map.get(entry.group, :missing?, false)}
                />
              </button>
              <.renderer_component
                renderer={@renderer}
                fun={:tree_node_badges}
                node={entry.node}
                ctx={@ctx}
              />
            </div>
            <.renderer_component
              renderer={@renderer}
              fun={:tree_node_status}
              node={entry.node}
              ctx={@ctx}
            />
            <span class="alternera-tree-number">{entry.group.count}</span>
            <.renderer_component
              renderer={@renderer}
              fun={:tree_node_actions}
              node={entry.node}
              ctx={@ctx}
            />
          </div>
          <.live_component
            :if={entry.expanded?}
            module={AlterneraExpandableTreeLevel}
            id={"#{@id_prefix}-level-#{dom_path(entry.path)}"}
            class={@depth == 0 && "pb-1"}
            entries={entry.children}
            renderer={@renderer}
            ctx={@ctx}
            depth={@depth + 1}
            trail={@trail ++ [group_label(entry.group)]}
            target={@target}
            id_prefix={@id_prefix}
          />
        <% :more -> %>
          <div class="flex items-center gap-2 py-2 text-xs" style={indent(@depth, 24)}>
            <button
              type="button"
              id={"#{@id_prefix}-more-#{dom_path(entry.parent)}"}
              phx-click="show_more_leaves"
              phx-target={@target}
              phx-value-path={entry.parent}
              class="alternera-btn alternera-btn-secondary alternera-btn-xs"
            >
              Show {entry.next} more
            </button>
            <span class="text-gray-600 dark:text-gray-300">{entry.shown} of {entry.total} shown</span>
          </div>
        <% :leaf -> %>
          <.renderer_component
            renderer={@renderer}
            fun={:tree_leaf}
            item={entry.item}
            path={entry.path}
            depth={@depth}
            expanded?={entry.expanded?}
            state={entry.state}
            ctx={@ctx}
          />
      <% end %>
    </div>
    """
  end

  defp group_label(group), do: "#{group.key}: #{group.value}"

  defp dom_path(path), do: String.replace(path, ".", "-")

  # Calls `renderer.fun(assigns)` with every assign except `renderer` and
  # `fun`, keeping `__changed__` as the call site computed it, so change
  # tracking inside the renderer's template works as for a literal call.
  # No attr declarations: they would drop every undeclared assign.
  defp renderer_component(assigns) do
    %{renderer: renderer, fun: fun} = assigns

    TagEngine.component(
      Function.capture(renderer, fun, 1),
      Map.drop(assigns, [:renderer, :fun, :__given__]),
      {__MODULE__, {:renderer_component, 1}, __ENV__.file, __ENV__.line}
    )
  end
end

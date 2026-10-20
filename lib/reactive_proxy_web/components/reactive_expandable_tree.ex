defmodule ReactiveProxyWeb.Components.ReactiveExpandableTree do
  @moduledoc """
  A tree of label groups whose leaves the caller renders.

  The tree counterpart to `ReactiveProxyWeb.Components.ReactiveExpandableTable`:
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

  The domain markup comes from a `renderer` module, which defines three
  function components:

    * `tree_leaf/1` — the whole leaf row, including its own click wiring and
      any expanded detail panel. Gets `item`, `path`, `depth`, `expanded?`,
      the leaf's `state` and `ctx`.
    * `tree_node_actions/1` — bulk-action buttons for a group, revealed on
      hover. Gets `node` and `ctx`.
    * `tree_node_badges/1` — anything to show beside the count, such as a
      failure tally. Gets `node` and `ctx`.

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
  children live in a `ReactiveProxyWeb.Components.ReactiveExpandableTreeLevel`
  that keeps its own last render, so a toggle sends the nodes it moved.

  One event is fixed, because both callers already named it the same:
  `toggle_labels_node` (a group's toggle button and its count chip). Pass
  `target` when the caller is a LiveComponent; a nil target renders no
  `phx-target` at all.
  """
  use Phoenix.Component

  import ReactiveProxyWeb.Components.Icon, only: [icon: 1]

  alias Phoenix.LiveView.TagEngine
  alias ReactiveProxyWeb.Components.ReactiveExpandableTreeLevel
  alias ReactiveProxyWeb.Live.Shared.TreePaths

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
  How many leaves under these nodes are enabled, and how many there are.
  """
  def subtree_enabled_counts(nodes) do
    Enum.reduce(nodes, {0, 0}, fn
      {:group, group}, {enabled, total} ->
        {child_enabled, child_total} = subtree_enabled_counts(group.children)
        {enabled + child_enabled, total + child_total}

      {_kind, item, _path}, {enabled, total} ->
        {if(item.enabled, do: enabled + 1, else: enabled), total + 1}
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
  """
  def entries(
        nodes,
        expanded,
        node_bulk_running,
        node_state \\ fn _group -> %{} end,
        leaf_state \\ fn _item, _expanded? -> %{} end
      ) do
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
          if expanded?,
            do: entries(group.children, expanded, node_bulk_running, node_state, leaf_state),
            else: []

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

  def reactive_expandable_tree(assigns) do
    ~H"""
    <div
      :for={entry <- @entries}
      :key={entry.path}
      class={
        entry.kind == :group &&
          [
            "rounded-lg",
            @depth == 0 &&
              "bg-white dark:bg-gray-800 border border-gray-300 dark:border-gray-700 shadow-sm"
          ]
      }
    >
      <%= if entry.kind == :group do %>
        <%!-- data-tree-path: the live lists pulse a collapsed group when a
             record under it changed (ListChangeMarks, spec 061). --%>
        <div class="flex items-center group/node rounded-lg" data-tree-path={entry.path}>
          <button
            type="button"
            id={"#{@id_prefix}-group-toggle-#{dom_path(entry.path)}"}
            phx-click="toggle_labels_node"
            phx-target={@target}
            phx-value-path={entry.path}
            data-tree-node="group"
            aria-label={"#{if entry.expanded?, do: "Collapse", else: "Expand"} group: #{Enum.join(@trail ++ [group_label(entry.group)], " › ")}"}
            aria-expanded={to_string(entry.expanded?)}
            class={[
              "flex-1 flex items-center gap-2 px-3 py-2 text-left hover:bg-gray-50 dark:hover:bg-gray-700/50 rounded-lg transition-colors",
              @depth == 0 && "text-sm font-semibold",
              @depth > 0 && "text-sm"
            ]}
            style={"padding-left: #{@depth * 20 + 12}px"}
          >
            <.icon
              name="hero-chevron-right"
              class={
                "delayed-spin w-4 h-4 text-gray-400 flex-shrink-0 transition-transform duration-150 " <>
                  if(entry.expanded?, do: "rotate-90", else: "")
              }
            />
            <span class="text-gray-900 dark:text-white">{entry.group.value}</span>
          </button>
          <div class={[
            "items-center gap-2",
            if(entry.node.busy?, do: "flex", else: "hidden group-hover/node:flex")
          ]}>
            <.renderer_component
              renderer={@renderer}
              fun={:tree_node_actions}
              node={entry.node}
              ctx={@ctx}
            />
          </div>
          <.renderer_component
            renderer={@renderer}
            fun={:tree_node_badges}
            node={entry.node}
            ctx={@ctx}
          />
          <span
            phx-click="toggle_labels_node"
            phx-target={@target}
            phx-value-path={entry.path}
            class="pl-2 pr-3 text-xs text-gray-600 dark:text-gray-300 tabular-nums cursor-pointer"
          >
            {entry.group.count}
          </span>
        </div>
        <.live_component
          :if={entry.expanded?}
          module={ReactiveExpandableTreeLevel}
          id={"#{@id_prefix}-level-#{dom_path(entry.path)}"}
          class={@depth == 0 && "pb-2"}
          entries={entry.children}
          renderer={@renderer}
          ctx={@ctx}
          depth={@depth + 1}
          trail={@trail ++ [group_label(entry.group)]}
          target={@target}
          id_prefix={@id_prefix}
        />
      <% else %>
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

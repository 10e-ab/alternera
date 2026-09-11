defmodule ReactiveProxyWeb.Components.ReactiveExpandableTree do
  @moduledoc """
  A tree of label groups whose leaves the caller renders.

  The tree counterpart to `ReactiveProxyWeb.Components.ReactiveExpandableTable`:
  this owns the branches — grouping, indentation, the expand/collapse toggle,
  the subtree count and the recursion — and nothing about what is being
  grouped. Rules and tests share every one of those and agree on nothing about
  a leaf, which is why they each carried a copy of the branch markup before
  this existed.

  Nodes are the shape the grouping code already produces:

      {:group, %{path:, key:, value:, count:, children:}}
      {kind, item, path}

  The leaf tag is not matched on, so a caller can keep emitting `{:rule, ...}`
  or `{:test, ...}`; only `:group` is reserved.

  Three slots carry everything domain-specific:

    * `:leaf` — the whole leaf row, including its own click wiring and any
      expanded detail panel. Gets `item`, `path`, `depth` and `expanded?`.
    * `:node_actions` — bulk-action buttons for a group, revealed on hover.
      Gets `group`, `busy?` and the `enabled_count` / `total_count` of the
      subtree, so a caller can disable "enable all" when all of them already
      are.
    * `:node_badges` — anything to show beside the count, such as a failure
      tally.

  Two events are fixed, because both callers already named them the same:
  `toggle_labels_node` (a group's toggle button and its count chip) and, by
  convention, whatever the `:leaf` slot wires up itself. Pass `target` when
  the caller is a LiveComponent; a nil target renders no `phx-target` at all.
  """
  use Phoenix.Component

  import ReactiveProxyWeb.Components.Icon, only: [icon: 1]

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

  attr :nodes, :list, required: true
  attr :expanded, :any, required: true
  attr :depth, :integer, default: 0
  attr :node_bulk_running, :any, default: MapSet.new()

  attr :target, :any,
    default: nil,
    doc: "phx-target for a LiveComponent caller; omitted entirely when nil"

  attr :id_prefix, :string,
    default: "tree",
    doc: "distinguishes the toggle ids when two trees can appear on one page"

  slot :leaf, required: true
  slot :node_actions
  slot :node_badges

  def reactive_expandable_tree(assigns) do
    ~H"""
    <.tree_nodes
      nodes={@nodes}
      expanded={@expanded}
      depth={@depth}
      node_bulk_running={@node_bulk_running}
      target={@target}
      id_prefix={@id_prefix}
      trail={[]}
      leaf={@leaf}
      node_actions={@node_actions}
      node_badges={@node_badges}
    />
    """
  end

  # Declares no attrs or slots, and so may carry the caller's slots down the
  # recursion as ordinary assigns. The public component above cannot: passing
  # a declared slot as an attribute is a compile error, which is what makes a
  # recursive component with slots need this second function.
  defp tree_nodes(assigns) do
    ~H"""
    <%= for node <- @nodes do %>
      <%= case node do %>
        <% {:group, group} -> %>
          <% is_expanded = MapSet.member?(@expanded, group.path) %>
          <% node_busy = node_busy?(@node_bulk_running, group.path) %>
          <% {enabled_count, total_count} = subtree_enabled_counts(group.children) %>
          <div class={[
            "rounded-lg",
            @depth == 0 &&
              "bg-white dark:bg-gray-800 border border-gray-300 dark:border-gray-700 shadow-sm"
          ]}>
            <div class="flex items-center group/node">
              <button
                type="button"
                id={"#{@id_prefix}-group-toggle-#{String.replace(group.path, ".", "-")}"}
                phx-click="toggle_labels_node"
                phx-target={@target}
                phx-value-path={group.path}
                data-tree-node="group"
                aria-label={"#{if is_expanded, do: "Collapse", else: "Expand"} group: #{Enum.join(@trail ++ ["#{group.key}: #{group.value}"], " › ")}"}
                aria-expanded={to_string(is_expanded)}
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
                      if(is_expanded, do: "rotate-90", else: "")
                  }
                />
                <span class="text-gray-900 dark:text-white">{group.value}</span>
              </button>
              <div class={[
                "items-center gap-2",
                if(node_busy, do: "flex", else: "hidden group-hover/node:flex")
              ]}>
                {render_slot(@node_actions, %{
                  group: group,
                  busy?: node_busy,
                  enabled_count: enabled_count,
                  total_count: total_count
                })}
              </div>
              {render_slot(@node_badges, %{group: group})}
              <span
                phx-click="toggle_labels_node"
                phx-target={@target}
                phx-value-path={group.path}
                class="pl-2 pr-3 text-xs text-gray-600 dark:text-gray-300 tabular-nums cursor-pointer"
              >
                {group.count}
              </span>
            </div>
            <%= if is_expanded do %>
              <div class={[@depth == 0 && "pb-2"]}>
                <.tree_nodes
                  nodes={group.children}
                  expanded={@expanded}
                  depth={@depth + 1}
                  node_bulk_running={@node_bulk_running}
                  target={@target}
                  id_prefix={@id_prefix}
                  trail={@trail ++ ["#{group.key}: #{group.value}"]}
                  leaf={@leaf}
                  node_actions={@node_actions}
                  node_badges={@node_badges}
                />
              </div>
            <% end %>
          </div>
        <% {_kind, item, path} -> %>
          {render_slot(@leaf, %{
            item: item,
            path: path,
            depth: @depth,
            expanded?: MapSet.member?(@expanded, path)
          })}
      <% end %>
    <% end %>
    """
  end
end

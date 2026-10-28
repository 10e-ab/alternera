defmodule AlterneraProxyWeb.Components.AlterneraExpandableTreeLevel do
  @moduledoc """
  The children of one expanded group in a
  `AlterneraProxyWeb.Components.AlterneraExpandableTree`.

  A LiveComponent for its change tracking, not for state: it holds none, and
  its nodes' clicks carry the tree's own `phx-target` (none for a LiveView
  caller), so they still go to the tree's owner.

  A function component rendered inside a changed comprehension entry has no
  previous render to diff against, so a recursive call re-sent every node
  below a group whenever anything under it changed. A component keeps its
  own last render, so its entries are compared one by one and only the node
  that moved is sent.
  """

  use AlterneraProxyWeb, :live_component

  import AlterneraProxyWeb.Components.AlterneraExpandableTree,
    only: [alternera_expandable_tree: 1]

  @impl true
  def render(assigns) do
    ~H"""
    <div class={@class}>
      <.alternera_expandable_tree
        entries={@entries}
        renderer={@renderer}
        ctx={@ctx}
        depth={@depth}
        trail={@trail}
        target={@target}
        id_prefix={@id_prefix}
      />
    </div>
    """
  end
end

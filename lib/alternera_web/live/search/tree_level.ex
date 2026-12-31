defmodule AlterneraWeb.Search.TreeLevel do
  @moduledoc """
  The children of one expanded group in the Search tree.

  A LiveComponent for its change tracking, not for state: it holds none, and
  its nodes' clicks carry no `phx-target`, so they still go to `SearchLive`.

  `SearchLive.search_tree_nodes/1` used to recurse into itself. When anything
  under a group changed, the group's entry changed, and a function component
  rendered inside a changed comprehension entry has no previous render to
  diff against: every node below it was sent again. Opening one leaf re-sent
  its dozen collapsed siblings (5.4 KB). A component keeps its own last
  render, so its entries are compared one by one and only the node that moved
  is sent.
  """

  use AlterneraWeb, :live_component

  @impl true
  def render(assigns) do
    ~H"""
    <div class="pb-1 space-y-0.5">
      <AlterneraWeb.SearchLive.search_tree_nodes
        target={@target}
        dom_prefix={@dom_prefix}
        open_rows?={@open_rows?}
        entries={@entries}
        depth={@depth}
        trail={@trail}
        timezone={@timezone}
        masking_enabled={@masking_enabled}
        peek={@peek}
        mask_headers={@mask_headers}
        mask_query_params={@mask_query_params}
        tenant_id={@tenant_id}
        recording_mode={@recording_mode}
        probes_enabled={@probes_enabled}
        can_create_test={@can_create_test}
        can_create_pipeline={@can_create_pipeline}
        operator={@operator}
        search_mode={@search_mode}
      />
    </div>
    """
  end
end

defmodule AlterneraWeb.PipelinesLive.FlowParallelEditor do
  @moduledoc """
  The pipeline editor (`PipelinesLive.Editor`) in the flow's Parallel
  layout (`FlowParallel`). A thin component around it: the editor runs its
  preview again whenever it is given anything, and the flow's state
  changes often (a selection, a draft followed). This one takes the whole
  flow and gives the editor only what it follows
  (`FlowParallel.editor_assigns/4`), assigned whole: an unchanged map is
  not a change, so the editor is not updated.
  """

  use AlterneraWeb, :live_component

  alias AlterneraWeb.PipelinesLive.Editor
  alias AlterneraWeb.PipelinesLive.FlowParallel

  @impl true
  def update(assigns, socket) do
    editor =
      FlowParallel.editor_assigns(
        assigns.flow,
        assigns.current_user,
        assigns.host_tag,
        assigns.dom_prefix
      )
      # Who is in the draft goes in the frame: the page's bar, the Workbench's
      # title row when unsplit.
      |> Map.put(:presence_in_frame?, Map.get(assigns, :presence_in_frame?, false))

    {:ok, socket |> assign(:id, assigns.id) |> assign(:editor, editor)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="alternera-flow-parallel">
      <.live_component module={Editor} {@editor} />
    </div>
    """
  end
end

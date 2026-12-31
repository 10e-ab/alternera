defmodule AlterneraWeb.PipelinesLive.ClampBox do
  @moduledoc """
  The rows of a list in the flow's Summary (`FlowSummary`: Called by, Wrapped
  by, Calls), or a Script step's callees on its card, held at a
  set height so a long list does not stretch the canvas: past it they fade
  out and **Show more** opens them whole (**Show less** folds them again).

  The `FlowBoxClamp` hook says whether the rows overflow, so a short box has
  no button, and opens the box when focus moves into a row below the cut.
  The toggle is a `JS` command on `data-expanded`, kept across patches, and
  the hook mirrors it to the button's `aria-expanded`. The height is `--alternera-clamp-max` in
  `assets/css/app.css`. On a step the toggle (`data-flow-clamp-toggle`) does
  not pick the step (`FlowCanvas`).
  """

  use AlterneraWeb, :html

  @box {:closest, ".alternera-flow-clamp"}

  attr :id, :string, required: true

  attr :label, :string,
    required: true,
    doc: "the box's name, for its toggle in the command palette (`Expand: Triggers`)"

  slot :inner_block, required: true

  def clamp_box(assigns) do
    ~H"""
    <div id={@id} phx-hook="FlowBoxClamp" class="alternera-flow-clamp max-w-full">
      <div class="alternera-flow-clamp-content">
        <div data-clamp-inner class="space-y-0.5">{render_slot(@inner_block)}</div>
      </div>
      <button
        type="button"
        id={@id <> "-toggle"}
        phx-click={toggle()}
        aria-expanded="false"
        aria-controls={@id}
        class="alternera-flow-clamp-toggle"
        data-flow-clamp-toggle
        data-palette-disclosure={@label}
      >
        <span class="alternera-flow-clamp-more">Show more</span>
        <span class="alternera-flow-clamp-less">Show less</span>
      </button>
    </div>
    """
  end

  defp toggle, do: JS.toggle_attribute({"data-expanded", "true"}, to: @box)
end

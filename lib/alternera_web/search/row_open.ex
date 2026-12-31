defmodule AlterneraWeb.Search.RowOpen do
  @moduledoc """
  A result row's Open in a search in a Workbench tab: the row's item as a tab
  of its own, or in the other pane of a split. While another pane shows it
  the row says Shown instead: `Workbench.SearchItem` sets the two properties
  below for that row, since a stream row is not drawn again for it.
  """

  use Phoenix.Component

  import AlterneraWeb.Components.ItemLink, only: [item_link: 1]

  attr :item, :string, required: true, doc: "the item's key"
  attr :what, :string, required: true, doc: "what it opens, for its name"

  def row_open(assigns) do
    ~H"""
    <.item_link
      item={@item}
      data-row-open={@item}
      data-no-expand
      data-palette-exclude
      title={"Open #{@what} as a tab"}
      class="alternera-btn alternera-btn-secondary alternera-btn-xs"
    >
      <span style="display: var(--row-open, inline)">Open</span>
      <span style="display: var(--row-shown, none)">Shown</span>
    </.item_link>
    """
  end
end

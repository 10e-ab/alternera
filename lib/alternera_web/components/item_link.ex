defmodule AlterneraWeb.Components.ItemLink do
  @moduledoc """
  A link to an item of the Workbench, named by its key: the only way a page
  or an item writes one (`Alternera.Credo.Check.ItemLink` refuses the
  attribute anywhere else).

  A click opens the item as a tab: the `Workbench` hook
  (assets/js/hooks/workbench.js) takes it before LiveView does. The link
  also holds the item's own address (`Workbench.item_path/2`), so it can be
  opened in a new browser tab, copied, and followed on a page without a
  Workbench. One without an address (a new test's own tab), or `disabled`,
  is drawn as a button.

  From the server the same is `Workbench.open_or_queue/3`.
  """

  use Phoenix.Component

  alias AlterneraWeb.Workbench

  attr :item, :string, required: true, doc: "the item's key, `trace:<exchange id>`"

  attr :tenant_id, :string,
    default: nil,
    doc:
      "the tenant in the address; without one a click adds the page's (live_link_urls.js), " <>
        "and an item with its tenant in the key has that one"

  attr :path, :string,
    default: nil,
    doc: "the address in place of the item's own, when it carries more of the page's"

  attr :tab?, :boolean,
    default: true,
    doc: "false follows the address where the Workbench would open a tab"

  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(disabled)
  slot :inner_block, required: true

  def item_link(assigns) do
    path = assigns.path || Workbench.item_path(assigns.item, assigns.tenant_id)

    # A link cannot be disabled.
    if path == nil or assigns.rest[:disabled],
      do: button(assigns),
      else: assigns |> assign(:path, path) |> link_to()
  end

  defp link_to(assigns) do
    ~H"""
    <.link navigate={@path} data-workbench-open={@tab? && @item} class={@class} {@rest}>
      {render_slot(@inner_block)}
    </.link>
    """
  end

  defp button(assigns) do
    ~H"""
    <button type="button" data-workbench-open={@item} class={@class} {@rest}>
      {render_slot(@inner_block)}
    </button>
    """
  end

  @doc """
  What makes a link another component draws open `item` as a tab, for its
  attributes; its address is `Workbench.item_path/2`'s.
  """
  @spec open_attrs(String.t()) :: keyword()
  def open_attrs(item), do: ["data-workbench-open": item]
end

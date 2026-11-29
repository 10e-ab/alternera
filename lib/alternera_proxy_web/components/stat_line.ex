defmodule AlterneraProxyWeb.Components.StatLine do
  @moduledoc """
  A page header's line of counts, "5 members · 10 proxy users · 49,542
  requests", each count a way to where its things are. It takes the place
  of a row of stat cards where the counts are context, not the page's
  subject.

  An item with `navigate` is a link, one with `click` a button that sends
  that event (with `value` as `phx-value-tab`, for a page's own sections),
  and one with neither plain text. Items with `:if` false drop out and take
  their separator with them.

  ## Example

      <.stat_line id="tenant-stats">
        <:item id="tenant-stats-members" click="switch_tab" value="members">
          {count_label(length(@members), "member", "members")}
        </:item>
        <:item id="tenant-stats-requests" navigate={~p"/monitor"}>12 requests</:item>
      </.stat_line>
  """

  use Phoenix.Component

  attr :id, :string, required: true
  attr :class, :any, default: nil

  attr :palette_section, :string,
    default: "Summary",
    doc: "the command palette section its links and buttons are listed under"

  slot :item, required: true do
    attr :id, :string
    attr :navigate, :string, doc: "a link to another page"
    attr :click, :string, doc: "an event the item sends as a button"
    attr :value, :string, doc: "the button's `phx-value-tab`"
  end

  def stat_line(assigns) do
    ~H"""
    <p
      id={@id}
      data-palette-section={@palette_section}
      class={["text-sm text-gray-600 dark:text-gray-300", @class]}
    >
      <%= for {item, index} <- Enum.with_index(@item) do %>
        <span :if={index > 0} aria-hidden="true" class="mx-1">·</span>
        <%= cond do %>
          <% item[:navigate] -> %>
            <.link id={item[:id]} navigate={item.navigate} class="hover:underline">
              {render_slot(item)}
            </.link>
          <% item[:click] -> %>
            <button
              type="button"
              id={item[:id]}
              phx-click={item.click}
              phx-value-tab={item[:value]}
              class="hover:underline"
            >
              {render_slot(item)}
            </button>
          <% true -> %>
            <span id={item[:id]}>{render_slot(item)}</span>
        <% end %>
      <% end %>
    </p>
    """
  end
end

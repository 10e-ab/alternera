defmodule AlterneraWeb.Components.ListPage do
  @moduledoc """
  What every list page (a table under a filter card) has around its list:
  `list_line/1`, the one line above the table with the count and the view
  switch, and `scan_cap_note/1`. The page's name and its actions, the button
  that makes a new row among them, are the frame's (`Layouts.app`).

  `<.alternera_filter_panel>` draws the filter card and, given a
  `displayed_count`, the list line under it. A page calls `list_line/1`
  itself only where something stands between its filters and its list.
  """
  use Phoenix.Component

  import AlterneraWeb.Components.Icon, only: [icon: 1]
  import AlterneraWeb.CoreComponents, only: [format_integer: 1]

  alias AlterneraWeb.ProxyMonitor.Shared.ScanCap

  @doc """
  The line above a list: how many rows it shows, what the page adds to that
  (`note`), and at the right the view switch or the list's own buttons
  (`right`). `pending` counts the rows that came while the list was paused.
  """
  attr :id, :string, required: true
  attr :displayed_count, :integer, default: 0
  attr :text, :string, default: nil, doc: "said instead of the count, for a list that has none"
  attr :total_count, :integer, default: nil
  attr :item_type, :string, default: "items"
  attr :loading, :boolean, default: false
  attr :pending, :integer, default: 0
  slot :note
  slot :right

  def list_line(assigns) do
    ~H"""
    <div id={@id} class="alternera-list-line" data-palette-section="View">
      <div class="alternera-list-count">
        <%!-- The count stays in place during a reload, so the line does not shift. --%>
        <span id={"#{@id}-count"}>
          <%= cond do %>
            <% @loading && (@displayed_count || 0) == 0 -> %>
              Loading...
            <% @text -> %>
              {@text}
            <% true -> %>
              Showing {@displayed_count}<span :if={is_integer(@total_count) and @total_count > 0}> of {@total_count}</span> {@item_type}
          <% end %>
        </span>
        <b :if={@pending > 0} id={"#{@id}-pending"} class="alternera-list-pending">
          {@pending} new while paused
        </b>
        {render_slot(@note)}
      </div>
      <div :if={@right != []} class="flex flex-wrap items-center gap-2">
        {render_slot(@right)}
      </div>
    </div>
    """
  end

  @doc """
  Says which part of the time range a filtered list searched, `from` to `to`:
  its newest `limit` rows. Links to Search for the rest; nothing while `from`
  is nil.
  """
  attr :from, :any, required: true
  attr :to, :any, required: true, doc: "`ScanCap.searched_to/1`, taken when the list was read"
  attr :limit, :any, required: true
  attr :timezone, :string, required: true
  attr :search_path, :string, default: "/search"

  def scan_cap_note(assigns) do
    ~H"""
    <div
      :if={@from}
      class="mb-2 flex items-center gap-1.5 text-xs text-amber-600 dark:text-amber-400"
    >
      <.icon name="hero-exclamation-triangle-mini" class="w-4 h-4 flex-shrink-0" />
      <span>
        Searched {ScanCap.format_searched(@from, @to, @timezone)}, the newest {format_integer(@limit)} rows.
        Use
        <.link
          navigate={@search_path}
          class="underline hover:text-amber-700 dark:hover:text-amber-300"
        >
          Search
        </.link>
        for full history.
      </span>
    </div>
    """
  end
end

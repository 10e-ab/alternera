defmodule AlterneraWeb.Components.ListPage do
  @moduledoc """
  What every list page (a table under a filter card) has around its list:
  `list_header/1`, the title with the page's actions, where the button that
  makes a new row always stands; and `list_line/1`, the one line above the
  table with the count and the view switch.

  `<.alternera_filter_panel>` draws the filter card and, given a
  `displayed_count`, the list line under it. A page calls `list_line/1`
  itself only where something stands between its filters and its list.
  """
  use Phoenix.Component

  import AlterneraWeb.Components.HelpLink, only: [help_link: 1]
  import AlterneraWeb.Components.Icon, only: [icon: 1]
  import AlterneraWeb.CoreComponents, only: [format_integer: 1]

  alias AlterneraWeb.ProxyMonitor.Shared.ScanCap

  @doc """
  A list page's heading. The `action` slot holds its actions: secondary ones
  first (Export, Import), then the primary one last.

      <.list_header title="Systems" topic={:systems} subtitle="The systems …">
        <:action>
          <.alternera_button id="new-system" phx-click="new_system">…</.alternera_button>
        </:action>
      </.list_header>
  """
  attr :title, :string, required: true
  attr :topic, :atom, default: nil, doc: "the help topic beside the title"
  attr :subtitle, :string, default: nil
  slot :note, doc: "beside the title, such as (Paused)"
  slot :inner_block, doc: "under the subtitle, such as a stat line"
  slot :action

  def list_header(assigns) do
    ~H"""
    <div class="mb-4 flex flex-wrap items-start justify-between gap-3">
      <div class="min-w-0 flex-1 basis-80">
        <h1 class="text-2xl font-bold text-gray-900 dark:text-white">
          {@title} <.help_link :if={@topic} topic={@topic} />
          {render_slot(@note)}
        </h1>
        <p :if={@subtitle} class="mt-1 text-sm text-gray-600 dark:text-gray-300">{@subtitle}</p>
        {render_slot(@inner_block)}
      </div>
      <div
        :if={@action != []}
        class="flex flex-wrap items-center gap-2"
        data-palette-section="Actions"
      >
        {render_slot(@action)}
      </div>
    </div>
    """
  end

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
  Says that a filtered list read only the newest `limit` rows, back to
  `from`, with a link to Search for the rest; nothing while `from` is nil.
  """
  attr :from, :any, required: true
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
        Filtered search limited to most recent {format_integer(@limit)} rows (from {ScanCap.format_scan_cap_time(
          @from,
          @timezone
        )}).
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

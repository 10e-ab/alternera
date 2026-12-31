defmodule AlterneraWeb.Search.TabComponents do
  @moduledoc """
  What the Search template draws differently in a tab of the Workbench
  (`AlterneraWeb.SearchTabLive`): no page around it (`search_frame/1`), and
  its filters as one line (`tab_summary/1`).
  """

  use AlterneraWeb, :html

  alias AlterneraWeb.Search.Summary

  @doc """
  The page's frame (`Layouts.app`, which takes every attribute and slot as
  they are), or in a tab the content alone. The tab's is a size container,
  `search-tab`: a narrow pane leaves the timeline out.
  """
  def search_frame(%{in_tab?: true} = assigns) do
    ~H"""
    <div id={@dom_prefix <> "search-tab"} class="alternera-search-tab @container/search-tab">
      {render_slot(@inner_block)}
    </div>
    """
  end

  def search_frame(assigns), do: Layouts.app(assigns)

  attr :dom_prefix, :string, required: true
  attr :target, :atom, required: true
  attr :filters, :map, required: true
  attr :mode, :string, required: true
  attr :query_structure, :map, required: true
  attr :timezone, :string, required: true
  attr :filters_open?, :boolean, required: true
  attr :filter_errors, :map, required: true
  attr :searched_at, :any, required: true
  attr :loading?, :boolean, required: true
  attr :count, :any, required: true, doc: "the total, or the rows shown while it is not known"
  attr :exact?, :boolean, required: true

  @doc "The search in one line: its filters, how many it found and when, and Search again."
  def tab_summary(assigns) do
    assigns =
      assign(
        assigns,
        :chips,
        Summary.chips(
          assigns.target,
          assigns.filters,
          assigns.mode,
          assigns.query_structure,
          assigns.timezone
        )
      )

    ~H"""
    <div
      id={@dom_prefix <> "search-tab-summary"}
      class="mb-4 flex flex-wrap items-center gap-2 border-b border-gray-200 pb-3 dark:border-gray-700"
    >
      <%= if not @filters_open? do %>
        <.alternera_badge :for={chip <- @chips} color="gray" class="max-w-full">
          <span class="truncate" title={chip}>{chip}</span>
        </.alternera_badge>
      <% end %>
      <button
        type="button"
        id={@dom_prefix <> "search-tab-filters"}
        phx-click="toggle_tab_filters"
        aria-expanded={to_string(@filters_open?)}
        class="alternera-btn alternera-btn-secondary alternera-btn-sm gap-1"
      >
        <.icon name="hero-adjustments-horizontal" class="w-3.5 h-3.5" />
        {if @filters_open?, do: "Hide filters", else: "Change filters"}
      </button>
      <div class="ml-auto flex items-center gap-2">
        <span
          id={@dom_prefix <> "search-tab-status"}
          role="status"
          class="text-xs text-gray-600 dark:text-gray-300"
        >
          <%= cond do %>
            <% @loading? -> %>
              Searching…
            <% @searched_at -> %>
              {results(@count, @exact?)} · searched {Summary.searched_at(@searched_at, @timezone)}
            <% true -> %>
          <% end %>
        </span>
        <button
          :if={@loading?}
          type="button"
          id={@dom_prefix <> "search-tab-cancel"}
          phx-click="cancel_search"
          class="alternera-btn alternera-btn-secondary alternera-btn-sm"
        >
          Cancel
        </button>
        <button
          :if={not @loading? and not @filters_open?}
          type="button"
          id={@dom_prefix <> "search-tab-run"}
          data-run-shortcut
          phx-click="search_tab"
          disabled={@filter_errors != %{}}
          title={
            if(@filter_errors != %{}, do: "Fix the filters first", else: "Search (⌘/Ctrl+Enter)")
          }
          class={[
            "alternera-btn alternera-btn-sm gap-1",
            if(@searched_at, do: "alternera-btn-secondary", else: "alternera-btn-primary")
          ]}
        >
          <.icon name="hero-magnifying-glass" class="w-3.5 h-3.5" />
          {if @searched_at, do: "Search again", else: "Search"}
        </button>
      </div>
    </div>
    """
  end

  defp results(1, true), do: "1 result"
  defp results(count, true), do: "#{format_integer(count)} results"
  defp results(count, false), do: "#{format_integer(count)} results shown"
end

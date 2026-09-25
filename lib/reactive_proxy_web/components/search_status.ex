defmodule ReactiveProxyWeb.Components.SearchStatus do
  @moduledoc """
  The result-count line under the Search page's filter panel, shared by the
  simple and advanced tabs and by their collapsed headers.

  Every search is a chunked scan, so the line has two sources: what the scan
  has accumulated, and the timeline's count of the whole range. Until the
  count lands the scan's own figures are all there is. Once it has landed
  the line reads "Showing D of C results", with how far the scan got in
  parentheses while it is paused short of the range's end. The count is
  what says how much is left, which is why the "Search deeper" button is
  gone: paging forward resumes the scan on demand.
  """
  use Phoenix.Component

  import ReactiveProxyWeb.CoreComponents, only: [format_integer: 1]
  import ReactiveProxyWeb.Components.Icon, only: [icon: 1]

  attr :chunked_search_active, :boolean, required: true
  attr :search_loading, :boolean, required: true
  attr :scan_complete, :boolean, required: true
  attr :rows_scanned, :integer, required: true
  attr :accumulated_count, :integer, required: true
  attr :total_count, :any, required: true, doc: "integer, :loading or nil"
  attr :displayed_count, :integer, required: true

  attr :verbose, :boolean,
    default: false,
    doc: "the expanded panel's version: icons and the counting hint"

  def search_status(assigns) do
    ~H"""
    <%= cond do %>
      <% @chunked_search_active and @search_loading -> %>
        <.icon :if={@verbose} name="hero-arrow-path" class="w-3 h-3 animate-spin inline-block mr-1" />
        Scanning... ~{format_integer(@rows_scanned)} rows, {format_integer(@accumulated_count)}{of_total(
          @total_count
        )} matches
      <% @chunked_search_active and is_integer(@total_count) -> %>
        <.icon
          :if={@verbose and @scan_complete}
          name="hero-check-circle"
          class="w-3 h-3 inline-block mr-1 text-green-500"
        />
        Showing {format_integer(@displayed_count)} of {format_integer(@total_count)} results{scanned_so_far(
          @scan_complete,
          @rows_scanned
        )}
      <% @chunked_search_active and @scan_complete -> %>
        <.icon
          :if={@verbose}
          name="hero-check-circle"
          class="w-3 h-3 inline-block mr-1 text-green-500"
        />
        Searched all ~{format_integer(@rows_scanned)} rows. {format_integer(@accumulated_count)} results found.
      <% @chunked_search_active -> %>
        {format_integer(@accumulated_count)} matches found (~{format_integer(@rows_scanned)} rows scanned)
      <% is_integer(@total_count) -> %>
        Showing {format_integer(@displayed_count)} of {format_integer(@total_count)} results
      <% @total_count == :loading and @verbose -> %>
        Showing {format_integer(@displayed_count)} results (counting...)
      <% true -> %>
        Showing {format_integer(@displayed_count)} results
    <% end %>
    """
  end

  defp of_total(count) when is_integer(count), do: " of #{format_integer(count)}"
  defp of_total(_), do: ""

  defp scanned_so_far(true, _rows), do: ""
  defp scanned_so_far(false, rows), do: " (~#{format_integer(rows)} rows scanned so far)"
end

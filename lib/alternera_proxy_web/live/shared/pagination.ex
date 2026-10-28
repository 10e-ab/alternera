defmodule AlterneraProxyWeb.Live.Shared.Pagination do
  @moduledoc """
  One page-slicing rule for every admin table.

  Admin lists are bounded by their own nature — a tenant has tens of members,
  not millions — so they are read whole and sliced in memory. That is the
  `assign_page/5` path, and it is deliberately NOT the rule for traffic tables,
  which must be bounded in the query (see `AlterneraProxy.Ash.Preparations`).
  `offset/2` and `total_pages/2` exist for the two admin tables that *are*
  unbounded (users, tenants) and page in the database instead.

  Every table shares one page size so a reader moving between tabs sees the
  same rhythm; a caller may override it, but the default is the answer.

  ## Assign naming

  `assign_page/5` writes four assigns from one prefix, which is what the
  `alternera_pagination` component reads:

      assign_page(socket, :members, all_members, 2)
      #=> :members, :members_page, :members_total_pages, :members_total_count

  Pass `:as` when the list assign is not simply the prefix:

      assign_page(socket, :domain_cert, certs, 1, as: :domain_certificates)
      #=> :domain_certificates, :domain_cert_page, ...

  ## Clamping

  The requested page is clamped to the range that actually exists, so a stale
  page number — a row deleted out from under page 3 of 3 — lands on the last
  real page rather than rendering an empty table.
  """

  import Phoenix.Component, only: [assign: 3]

  alias AlterneraProxyWeb.SafeParams

  @per_page 10

  @doc "Rows per page for admin tables."
  def per_page, do: @per_page

  @doc """
  Parses a page number from a `phx-value-page` param.

  Anything unreadable is page 1: a mangled param should show the first page,
  never crash the tab. This is `AlterneraProxyWeb.SafeParams.to_page/1` — the
  one page parser in the app — re-exported here so a table has a single module
  to reach for, and accepting an already-parsed integer as well as a string.
  """
  def parse_page(page) when is_integer(page), do: max(page, 1)
  def parse_page(page), do: SafeParams.to_page(page)

  @doc """
  Slices `all` to `page` and assigns the list plus its three page counters.

  Options:

    * `:as` — the assign holding the page's rows (defaults to `prefix`)
    * `:per_page` — rows per page (defaults to `per_page/0`)
  """
  def assign_page(socket, prefix, all, page, opts \\ []) when is_atom(prefix) and is_list(all) do
    per_page = Keyword.get(opts, :per_page, @per_page)
    list_key = Keyword.get(opts, :as, prefix)

    total_count = length(all)
    total_pages = total_pages(total_count, per_page)
    page = page |> parse_page() |> min(total_pages)
    items = all |> Enum.drop((page - 1) * per_page) |> Enum.take(per_page)

    socket
    |> assign(list_key, items)
    |> assign(:"#{prefix}_page", page)
    |> assign(:"#{prefix}_total_pages", total_pages)
    |> assign(:"#{prefix}_total_count", total_count)
  end

  @doc """
  Page count for `total_count` rows. Always at least 1 — an empty table is on
  page 1 of 1, not page 1 of 0.
  """
  def total_pages(total_count, per_page \\ @per_page)
  def total_pages(total_count, per_page) when total_count > 0, do: ceil(total_count / per_page)
  def total_pages(_total_count, _per_page), do: 1

  @doc "Row offset for a 1-based page — for tables that page in the database."
  def offset(page, per_page \\ @per_page), do: (max(page, 1) - 1) * per_page
end

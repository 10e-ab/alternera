defmodule AlterneraProxyWeb.ProxyMonitor.PaginationHelpers do
  @moduledoc """
  Shared pagination utilities for ProxyMonitor tabs.

  Provides consistent pagination handling across all monitor tabs,
  including page size constants and sentinel-based pagination.
  """

  @default_page_size 20

  @doc """
  Splits sentinel results into display results and has_next_page flag.

  Instead of running a separate COUNT query, fetch `per_page + 1` rows.
  If we get more than `per_page` results, there's a next page.
  """
  def sentinel_pagination(results, per_page \\ @default_page_size) do
    has_next = length(results) > per_page
    display_results = Enum.take(results, per_page)
    {display_results, has_next}
  end
end

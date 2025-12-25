defmodule ReactiveProxyWeb.ProxyMonitor.PaginationHelpers do
  @moduledoc """
  Shared pagination utilities for ProxyMonitor tabs.

  Provides consistent pagination handling across all monitor tabs,
  including page size constants, pagination calculations, and
  stream limit management.
  """

  @default_page_size 20

  @doc """
  Returns the default page size for monitor tabs.
  """
  def default_page_size, do: @default_page_size

  @doc """
  Calculates pagination metadata from total count and current page.

  Returns a map with:
  - `:total_pages` - Total number of pages
  - `:current_page` - Current page number (clamped to valid range)
  - `:has_next` - Whether there's a next page
  - `:has_prev` - Whether there's a previous page
  - `:from` - First item index on current page (1-based)
  - `:to` - Last item index on current page (1-based)
  """
  def pagination_metadata(total_count, current_page, per_page \\ @default_page_size) do
    total_pages = max(1, ceil(total_count / per_page))
    clamped_page = clamp_page(current_page, total_pages)

    from = if total_count == 0, do: 0, else: (clamped_page - 1) * per_page + 1
    to = min(clamped_page * per_page, total_count)

    %{
      total_pages: total_pages,
      current_page: clamped_page,
      has_next: clamped_page < total_pages,
      has_prev: clamped_page > 1,
      from: from,
      to: to,
      total_count: total_count,
      per_page: per_page
    }
  end

  @doc """
  Clamps a page number to valid range.
  """
  def clamp_page(page, total_pages) when is_integer(page) do
    page
    |> max(1)
    |> min(max(1, total_pages))
  end

  def clamp_page(page, total_pages) when is_binary(page) do
    case Integer.parse(page) do
      {num, _} -> clamp_page(num, total_pages)
      :error -> 1
    end
  end

  def clamp_page(_, _), do: 1

  @doc """
  Parses a page parameter from string to integer, defaulting to 1.
  """
  def parse_page(nil), do: 1
  def parse_page(""), do: 1

  def parse_page(page_str) when is_binary(page_str) do
    case Integer.parse(page_str) do
      {num, _} when num > 0 -> num
      _ -> 1
    end
  end

  def parse_page(page) when is_integer(page) and page > 0, do: page
  def parse_page(_), do: 1

  @doc """
  Calculates offset for database queries based on page and per_page.
  """
  def offset_for_page(page, per_page \\ @default_page_size) do
    (parse_page(page) - 1) * per_page
  end

  @doc """
  Returns pagination assigns for a LiveView socket.

  Example:
      socket
      |> assign(PaginationHelpers.assigns_for_page(total, page, per_page))
  """
  def assigns_for_page(total_count, current_page, per_page \\ @default_page_size) do
    metadata = pagination_metadata(total_count, current_page, per_page)

    [
      current_page: metadata.current_page,
      total_pages: metadata.total_pages,
      has_next_page: metadata.has_next,
      has_prev_page: metadata.has_prev,
      total_count: metadata.total_count,
      from_record: metadata.from,
      to_record: metadata.to
    ]
  end

  @doc """
  Generates page numbers for pagination UI with ellipsis.

  Returns a list of page numbers and `:ellipsis` markers.

  Example:
      page_numbers(1, 10)  # => [1, 2, 3, :ellipsis, 10]
      page_numbers(5, 10)  # => [1, :ellipsis, 4, 5, 6, :ellipsis, 10]
      page_numbers(10, 10) # => [1, :ellipsis, 8, 9, 10]
  """
  def page_numbers(current_page, total_pages, window \\ 2)

  def page_numbers(current_page, total_pages, window) when total_pages > 0 do
    cond do
      total_pages <= window * 2 + 3 ->
        # Show all pages if total is small
        Enum.to_list(1..total_pages)

      current_page <= window + 2 ->
        # Near start
        Enum.to_list(1..(window * 2 + 1)) ++ [:ellipsis, total_pages]

      current_page >= total_pages - window - 1 ->
        # Near end
        [1, :ellipsis] ++ Enum.to_list((total_pages - window * 2)..total_pages)

      true ->
        # Middle
        [1, :ellipsis] ++
          Enum.to_list((current_page - window)..(current_page + window)) ++
          [:ellipsis, total_pages]
    end
  end

  def page_numbers(_, _, _), do: [1]

  @doc """
  Returns stream limit for LiveView streams (matches page size by default).
  """
  def stream_limit, do: @default_page_size
end

defmodule AlterneraProxyWeb.ProxyMonitor.Shared.ScanCap do
  @moduledoc """
  The scan cap as the monitor tabs and the Search page use it: the query
  is `AlterneraProxy.Search.ScanCap`'s, delegated here, and the two display
  helpers below are the web side's own.
  """

  alias AlterneraProxy.Search.ScanCap

  defdelegate allowed_tables(), to: ScanCap
  defdelegate maybe_tighten_date_range(from_date, to_date, opts, tenant_id), to: ScanCap
  defdelegate scan_cap_cutoff(from_date, to_date, tenant_id, max_scan_rows, opts), to: ScanCap

  @doc """
  Format a scan cap cutoff datetime for display in the template.
  """
  def format_scan_cap_time(dt, timezone) do
    case DateTime.shift_zone(dt, timezone) do
      {:ok, shifted} -> Calendar.strftime(shifted, "%b %d, %H:%M")
      {:error, _} -> Calendar.strftime(dt, "%b %d, %H:%M UTC")
    end
  end

  @doc """
  Build a /search URL from the current monitor URI's query parameters.
  """
  def search_url_from_current_uri(%URI{query: query}) when is_binary(query),
    do: "/search?" <> query

  def search_url_from_current_uri(%URI{}), do: "/search"

  def search_url_from_current_uri(uri) when is_binary(uri) do
    case URI.parse(uri) do
      %URI{query: query} when is_binary(query) -> "/search?" <> query
      _ -> "/search"
    end
  end

  def search_url_from_current_uri(_), do: "/search"
end

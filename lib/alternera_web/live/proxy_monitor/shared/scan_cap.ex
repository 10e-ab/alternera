defmodule AlterneraWeb.ProxyMonitor.Shared.ScanCap do
  @moduledoc """
  The scan cap as the monitor tabs and the Search page use it: the query
  is `Alternera.Search.ScanCap`'s, delegated here, and the two display
  helpers below are the web side's own.
  """

  alias Alternera.Search.ScanCap

  defdelegate allowed_tables(), to: ScanCap
  defdelegate maybe_tighten_date_range(from_date, to_date, opts, tenant_id), to: ScanCap
  defdelegate scan_cap_cutoff(from_date, to_date, tenant_id, max_scan_rows, opts), to: ScanCap

  @doc """
  Where a list read now ends: the end of its window, or now for one that runs
  up to now or past it.
  """
  def searched_to(to_date, now \\ DateTime.utc_now())
  def searched_to(nil, now), do: now
  def searched_to(to_date, now), do: Enum.min([to_date, now], DateTime)

  @doc """
  The part of the time range a capped list searched, on the viewer's clock and
  to the second: a busy tenant's newest rows can be half a minute of traffic.
  The day is named when it is not today's, and twice when the two differ. A
  time zone that is not known (a user's is not checked when saved) reads as
  UTC, and says so.
  """
  def format_searched(from, to, timezone, now \\ DateTime.utc_now()) do
    {zone, suffix} = zone_or_utc(timezone || "Etc/UTC", now)
    [from, to, now] = Enum.map([from, to, now], &DateTime.shift_zone!(&1, zone))
    today = DateTime.to_date(now)

    case {DateTime.to_date(from), DateTime.to_date(to)} do
      {^today, ^today} -> "#{clock(from)} to #{clock(to)}"
      {day, day} -> "#{day_and_clock(from)} to #{clock(to)}"
      _two_days -> "#{day_and_clock(from)} to #{day_and_clock(to)}"
    end <> suffix
  end

  defp zone_or_utc(timezone, now) do
    case DateTime.shift_zone(now, timezone) do
      {:ok, _now} -> {timezone, ""}
      {:error, _unknown_zone} -> {"Etc/UTC", " UTC"}
    end
  end

  defp clock(at), do: Calendar.strftime(at, "%H:%M:%S")
  defp day_and_clock(at), do: Calendar.strftime(at, "%-d %b %H:%M:%S")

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

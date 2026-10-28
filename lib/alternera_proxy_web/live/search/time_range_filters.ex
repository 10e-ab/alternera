defmodule AlterneraProxyWeb.Search.TimeRangeFilters do
  @moduledoc """
  What a Search tab's filter form does to the time range, shared by the simple
  and the advanced tab.

  The time range select names an earlier window the range's ‹ › stepped to
  through an option of its own whose value is `""` (see
  `AlterneraProxyWeb.Filters.RangeSelect`): a form sends that for "keep the
  range", never for no range.
  """

  alias AlterneraProxyWeb.ProxyMonitor.FilterHelpers

  @doc "A form's filters over the tab's own, keeping the range on `\"\"`."
  def merge(current, incoming) do
    incoming =
      if incoming["time_range"] == "", do: Map.delete(incoming, "time_range"), else: incoming

    Map.merge(current, incoming)
  end

  @doc """
  The filters after a change of the time range select, and whether to search
  at once. A range picked from the list leaves the earlier window ‹ › stepped
  to and searches; Custom fills in dates it lacks and waits for them and the
  Search button.
  """
  def range_changed(current, incoming, timezone) do
    picked? = incoming["time_range"] not in [nil, ""]
    filters = merge(current, incoming)
    filters = if picked?, do: Map.put(filters, "time_at", ""), else: filters

    filters =
      if filters["time_range"] == "custom" do
        {date_from, date_to} =
          FilterHelpers.default_custom_date_range(
            filters["date_from"],
            filters["date_to"],
            timezone
          )

        Map.merge(filters, %{"date_from" => date_from, "date_to" => date_to})
      else
        Map.merge(filters, %{"date_from" => "", "date_to" => ""})
      end

    {filters, picked? and filters["time_range"] != "custom"}
  end
end

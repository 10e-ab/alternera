defmodule AlterneraProxyWeb.Search.SpanLink do
  @moduledoc """
  Links from a span row (a WebSocket session, an inbound or outbound
  connection) to another Search type filtered to that row, over the span
  the row was open.

  The traffic a span row carried is timed by its own ids, which fall
  between the moment the row connected and the moment it closed, so that
  span is the custom range that holds all of it: from the minute the row
  connected to the minute after it closed, or after now while it is open.
  The expanded panels on the Search page use these links where the
  monitor's panels send events of their own.
  """

  alias AlterneraProxyWeb.ProxyMonitor.FilterHelpers

  @doc """
  `/search?search_type=<type>&<filter_key>=<id>` with a custom range over
  the row's span, in the viewer's `timezone`. `row` needs `connected_at`
  and `disconnected_at`.
  """
  @spec path(String.t(), String.t(), String.t(), map(), String.t()) :: String.t()
  def path(search_type, filter_key, id, row, timezone) do
    from = Map.get(row, :connected_at) || DateTime.utc_now()
    to = DateTime.add(Map.get(row, :disconnected_at) || DateTime.utc_now(), 60, :second)

    query =
      URI.encode_query(%{
        "search_type" => search_type,
        filter_key => id,
        "time_range" => "custom",
        "date_from" => FilterHelpers.format_datetime_local(from, timezone),
        "date_to" => FilterHelpers.format_datetime_local(to, timezone)
      })

    "/search?" <> query
  end
end

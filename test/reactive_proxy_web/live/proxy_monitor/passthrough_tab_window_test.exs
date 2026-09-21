defmodule ReactiveProxyWeb.ProxyMonitor.PassthroughTabWindowTest do
  @moduledoc """
  The passthrough tab's custom range never parsed, so picking one silently
  showed the last hour. It also had two different windows inside it: the
  summary cards took a number of minutes while the host list took an absolute
  range, so even a working parse would have left the cards describing a
  different period from the table under them.

  A host entry is an aggregate with no recorded timestamp, so there is no id
  to bound the way the other tabs do. What can be said is that a LIVE entry is
  traffic happening now, and so belongs only while the selected window still
  reaches now.
  """

  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ReactiveProxyWeb.ListHelpers

  @table "#passthrough-hosts-table"
  @tab "/monitor?monitor_tab=passthrough"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Passthrough Window User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user)}
  end

  defp custom_range(from_offset, to_offset) do
    now = DateTime.utc_now()

    [
      {"monitor_tab", "passthrough"},
      {"time_range", "custom"},
      {"date_from", local_minute(now, from_offset)},
      {"date_to", local_minute(now, to_offset)}
    ]
    |> URI.encode_query()
  end

  defp local_minute(now, minutes) do
    now
    |> DateTime.add(minutes, :minute)
    |> DateTime.to_naive()
    |> NaiveDateTime.to_iso8601()
    |> String.slice(0, 16)
  end

  defp host_update(host) do
    {:passthrough_host_update,
     %{
       host: host,
       stats_type: "tls",
       timestamp: DateTime.utc_now(),
       metrics: %{connection_count: 1, request_count: 1, bytes_sent: 10, bytes_received: 20}
     }}
  end

  test "a live host joins the table while the range still reaches now", %{conn: conn} do
    {:ok, view, _html} = live(conn, @tab <> "&" <> custom_range(-60, 60))

    push_live(view, :passthrough_stats, [host_update("live.example.test")])

    assert visible_row_ids(view, @table) == ["host-live.example.test"]
  end

  test "a live host stays out of a range that has already ended", %{conn: conn} do
    # Yesterday, and exactly as long as the old fallback: under the duration
    # behaviour this was indistinguishable from "the last 60 minutes".
    {:ok, view, _html} = live(conn, @tab <> "&" <> custom_range(-24 * 60 - 60, -24 * 60))

    push_live(view, :passthrough_stats, [host_update("late.example.test")])

    assert visible_row_ids(view, @table) == []
  end

  test "a live host stays out of a range that has not started", %{conn: conn} do
    {:ok, view, _html} = live(conn, @tab <> "&" <> custom_range(60, 120))

    push_live(view, :passthrough_stats, [host_update("early.example.test")])

    assert visible_row_ids(view, @table) == []
  end
end

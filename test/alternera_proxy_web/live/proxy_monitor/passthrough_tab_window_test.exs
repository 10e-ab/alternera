defmodule AlterneraProxyWeb.ProxyMonitor.PassthroughTabWindowTest do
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

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxyWeb.ListHelpers

  alias AlterneraProxy.Proxy.PassthroughStatsCollector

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

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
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

  # A tunnel to `host` closing now: recorded in the collector, which the
  # reload reads, and the host update that prompts the reload.
  defp tunnel_closed(tenant, host, bytes_sent \\ 10, bytes_received \\ 20) do
    PassthroughStatsCollector.record_passthrough_request(tenant.id, %{
      type: :https_passthrough,
      host: host,
      bytes_sent: bytes_sent,
      bytes_received: bytes_received
    })

    # A call after the cast: the record is in before anything reads it.
    PassthroughStatsCollector.get_current_stats(tenant.id)

    {:passthrough_host_update,
     %{
       host: host,
       stats_type: :https_passthrough,
       timestamp: DateTime.utc_now(),
       metrics: %{type: :https_passthrough, host: host, bytes_sent: bytes_sent}
     }}
  end

  test "a live host joins the table while the range still reaches now", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, view, _html} = live(conn, @tab <> "&" <> custom_range(-60, 60))
    render_async(view, 5_000)

    push_live(view, :passthrough_stats, [tunnel_closed(tenant, "live.example.test")])

    assert visible_row_ids(view, @table) == ["host-live.example.test"]
  end

  test "a live host stays out of a range that has already ended", %{
    conn: conn,
    tenant: tenant
  } do
    # Yesterday, and exactly as long as the old fallback: under the duration
    # behaviour this was indistinguishable from "the last 60 minutes".
    {:ok, view, _html} = live(conn, @tab <> "&" <> custom_range(-24 * 60 - 60, -24 * 60))
    render_async(view, 5_000)

    push_live(view, :passthrough_stats, [tunnel_closed(tenant, "late.example.test")])

    assert visible_row_ids(view, @table) == []
  end

  test "a live host stays out of a range that has not started", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, view, _html} = live(conn, @tab <> "&" <> custom_range(60, 120))
    render_async(view, 5_000)

    push_live(view, :passthrough_stats, [tunnel_closed(tenant, "early.example.test")])

    assert visible_row_ids(view, @table) == []
  end

  # `and` takes a boolean on its left only: a tenant id there crashed the
  # LiveView on every periodic stats update, so the monitor remounted forever.
  test "a periodic stats update refreshes the tab without crashing it", %{conn: conn} do
    {:ok, view, _html} = live(conn, @tab)
    render_async(view, 5_000)

    send(
      view.pid,
      {:passthrough_stats_update, %{current: %{}, timestamp: DateTime.utc_now()}}
    )

    assert render(view) =~ "passthrough-hosts-table"
  end

  # A host update is one tunnel closing, not the host's total. Inserted as the
  # row, every new tunnel reset the row to that one tunnel's bytes.
  test "a live host update shows the range's total for the host", %{conn: conn, tenant: tenant} do
    host = "sum.example.test"
    tunnel_closed(tenant, host, 100, 1000)

    {:ok, view, _html} = live(conn, @tab)
    render_async(view, 5_000)

    push_live(view, :passthrough_stats, [
      tunnel_closed(tenant, host, 100, 1000),
      tunnel_closed(tenant, host, 100, 1000)
    ])

    row = row_text(view, "host-" <> host)
    assert row =~ "↑ 300 B"
    assert row =~ ~r/\b3\b/
  end

  # The tab holds totals only for the page it loaded: a host past it, given
  # its first live update, came in with that one tunnel's counts.
  test "a live update for a host past the first page shows its total", %{
    conn: conn,
    tenant: tenant
  } do
    # 20 hosts with more connections fill page 1 (most connections first).
    for n <- 1..20, _ <- 1..5, do: tunnel_closed(tenant, "busy-#{n}.example.test")
    for _ <- 1..4, do: tunnel_closed(tenant, "quiet.example.test", 100, 1000)

    {:ok, view, _html} = live(conn, @tab)
    render_async(view, 5_000)
    refute "host-quiet.example.test" in visible_row_ids(view, @table)

    # Two more tunnels: 6 connections, past every busy host's 5.
    push_live(view, :passthrough_stats, [
      tunnel_closed(tenant, "quiet.example.test", 100, 1000),
      tunnel_closed(tenant, "quiet.example.test", 100, 1000)
    ])

    assert hd(visible_row_ids(view, @table)) == "host-quiet.example.test"
    row = row_text(view, "host-quiet.example.test")
    assert row =~ "↑ 600 B"
    assert row =~ ~r/\b6\b/
  end

  defp row_text(view, row_id) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s(#{@table} [data-row-id="#{row_id}"]))
    |> LazyHTML.text()
  end
end

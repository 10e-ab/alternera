defmodule AlterneraProxyWeb.Features.MonitorWsSessionsTest do
  @moduledoc """
  The monitor's WebSocket Sessions tab, driven through its filter panel and
  pager the way a user does it, with the rows and the URL read back.

  Every URL assertion is exact, so a param that leaks through (or one the
  page forgets to write) fails the test. The monitor always carries its tab,
  time range and the two collapse flags, so those are merged into every
  expected URL.

  Text filters are debounced server-side for 300 ms, so their rows and their
  URL are awaited; the Status select applies at once.
  """

  use AlterneraProxyWeb.FeatureCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.Live.Shared.ExpansionIds
  alias Phoenix.LiveViewTest

  @page "/monitor?monitor_tab=websocket"
  @form "#ws-session-filter-form"
  @table "#websocket-sessions-stream"
  @base_params %{
    "monitor_tab" => "websocket",
    "time_range" => "60",
    "stats_collapsed" => "false",
    "monitor_filters_collapsed" => "false"
  }

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{current_tenant_id: tenant.id, timezone: "UTC", auto_pause_on_expand: false})

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # Newest first, so the rows read back in reverse order of creation.
  defp seed(tenant) do
    connection = create_inbound_connection(tenant)

    open =
      create_ws_session(tenant, %{
        upstream_url: "wss://chat.example.test/socket",
        upstream_host: "chat.example.test",
        inbound_connection_id: connection.id
      })

    closed =
      create_ws_session(tenant, %{
        upstream_url: "wss://chat.example.test/socket",
        upstream_host: "chat.example.test",
        status: "closed",
        disconnected_at: DateTime.utc_now()
      })

    feed =
      create_ws_session(tenant, %{
        upstream_url: "wss://feed.example.net/stream",
        upstream_host: "feed.example.net"
      })

    %{open: open, closed: closed, feed: feed, connection: connection}
  end

  describe "filter panel" do
    test "each field narrows the rows and is written to the URL", %{conn: conn, tenant: tenant} do
      s = seed(tenant)

      session = visit(conn, @page)
      assert rows(session) == ids(s, [:feed, :closed, :open])

      session =
        session
        |> within(@form, &fill_in(&1, "URL", with: "socket"))
        |> await_rows(@table, ids(s, [:closed, :open]))
        |> await_url(Map.put(@base_params, "ws_url", "socket"))

      session = within(session, @form, &select(&1, "Status", option: "Active"))
      assert rows(session) == ids(s, [:open])

      session =
        session
        |> within(@form, &fill_in(&1, "Upstream Host", with: "chat"))
        |> within(@form, &fill_in(&1, "Inbound Conn ID", with: s.connection.id))
        |> await_url(
          Map.merge(@base_params, %{
            "ws_url" => "socket",
            "ws_status" => "active",
            "upstream_host" => "chat",
            "inbound_connection_id" => s.connection.id
          })
        )

      assert rows(session) == ids(s, [:open])
    end

    test "a deep link shows the same rows and fills the fields in", %{
      conn: conn,
      tenant: tenant
    } do
      s = seed(tenant)

      session = visit(conn, @page <> "&ws_url=socket&ws_status=disconnected")
      assert rows(session) == ids(s, [:closed])

      session
      |> assert_has(~s(#{@form} input[name="filters[url]"][value="socket"]))
      |> assert_has(~s(#{@form} select[name="filters[status]"] option[selected]),
        text: "Disconnected"
      )
    end

    test "Clear brings every row back and drops the params", %{conn: conn, tenant: tenant} do
      s = seed(tenant)

      session =
        conn
        |> visit(@page <> "&ws_url=socket&ws_status=disconnected&upstream_host=chat")
        |> click_button(~s(#websocket-tab [aria-label="Clear Filters"]), "Clear")

      assert rows(session) == ids(s, [:feed, :closed, :open])
      assert_url(session, "/monitor", query_params: @base_params)
      assert_has(session, ~s(#{@form} input[name="filters[url]"][value=""]))
    end

    # `url` and `status` are the HTTP tab's keys, and every tab shares the
    # query string. Read here too, an HTTP URL filter followed the user onto
    # this tab and hid every session, and an HTTP status zeroed the stats.
    test "the HTTP tab's filters do not follow the user here", %{conn: conn, tenant: tenant} do
      s = seed(tenant)

      session =
        conn
        |> visit("/monitor?monitor_tab=http&url=orders&status=500")
        |> click_button(~s(#monitor-tabs button[phx-value-tab="websocket"]), "WebSocket Sessions")

      assert rows(session) == ids(s, [:feed, :closed, :open])
      assert_has(session, ~s(#{@form} input[name="filters[url]"][value=""]))
      assert total_sessions(session) == 3
    end
  end

  describe "pagination" do
    # Twenty per page: 22 matching sessions put exactly the two oldest on
    # page 2, with no gap and no overlap at the boundary.
    test "page 2 follows page 1 with no gap, survives a reload, and a filter change drops it",
         %{conn: conn, tenant: tenant} do
      matching = seed_chat(tenant, 22)
      create_ws_session(tenant, %{upstream_host: "feed.example.net"})

      newest_first = matching |> Enum.reverse() |> Enum.map(& &1.id)
      {page_one, page_two} = Enum.split(newest_first, 20)

      filtered = Map.put(@base_params, "upstream_host", "chat")

      session =
        conn
        |> visit(@page)
        |> within(@form, &fill_in(&1, "Upstream Host", with: "chat"))
        |> await_rows(@table, page_one)
        |> await_url(filtered)

      session = click_button(session, "Next")
      assert rows(session) == page_two

      paged = Map.put(filtered, "ws_page", "2")
      assert_url(session, "/monitor", query_params: paged)

      # The page is in the URL, so a reload lands on it.
      reloaded = visit(conn, "/monitor?" <> URI.encode_query(paged))
      assert rows(reloaded) == page_two
      assert_has(reloaded, "span", text: "Page 2")

      # Previous goes back to page 1 and drops the param.
      back = click_button(reloaded, "Previous")
      assert rows(back) == page_one
      assert_url(back, "/monitor", query_params: filtered)

      # A filter change re-queries from the top and drops it too.
      session = within(session, @form, &select(&1, "Status", option: "Active"))
      assert rows(session) == page_one
      assert_url(session, "/monitor", query_params: Map.put(filtered, "ws_status", "active"))
    end

    test "Clear drops the page along with the filters", %{conn: conn, tenant: tenant} do
      seed_chat(tenant, 22)

      session =
        conn
        |> visit(@page <> "&upstream_host=chat&ws_page=2")
        |> click_button(~s(#websocket-tab [aria-label="Clear Filters"]), "Clear")

      assert length(rows(session)) == 20
      assert_url(session, "/monitor", query_params: @base_params)
    end

    # The time range select once told the monitor about the time range alone,
    # and the monitor drops every filter key a tab's message leaves out: the
    # URL lost the filters, so a reload came back unfiltered.
    test "a time range change keeps the filters and drops the page", %{
      conn: conn,
      tenant: tenant
    } do
      seed_chat(tenant, 22)

      session = visit(conn, @page <> "&upstream_host=chat&ws_page=2")
      assert length(rows(session)) == 2

      LiveViewTest.render_change(
        LiveViewTest.element(session.view, "#ws-time-range"),
        %{"time_range" => "1440"}
      )

      assert length(rows(session)) == 20

      assert_url(session, "/monitor",
        query_params:
          Map.merge(@base_params, %{"upstream_host" => "chat", "time_range" => "1440"})
      )
    end

    test "a page past the end shows the last page", %{conn: conn, tenant: tenant} do
      matching = seed_chat(tenant, 22)
      page_two = matching |> Enum.take(2) |> Enum.reverse() |> Enum.map(& &1.id)

      session = conn |> visit(@page <> "&upstream_host=chat&ws_page=9") |> settle_path()

      assert rows(session) == page_two
      assert_has(session, "span", text: "Page 2")

      assert_url(session, "/monitor",
        query_params: Map.merge(@base_params, %{"upstream_host" => "chat", "ws_page" => "2"})
      )
    end

    test "Go to Page 1 returns from page 2 and drops the param", %{conn: conn, tenant: tenant} do
      seed_chat(tenant, 22)

      session = visit(conn, @page <> "&upstream_host=chat&ws_page=2")
      assert length(rows(session)) == 2

      # A live session arriving while on page 2 is counted, not shown, and
      # offers the way back to page 1 where it is.
      live = create_ws_session(tenant, %{upstream_host: "chat.example.test"})
      push_live(session.view, :websocket_sessions, [{:websocket_session_created, live}])
      assert length(rows(session)) == 2

      session = click_button(session, "Go to Page 1")

      assert hd(rows(session)) == live.id

      assert_url(session, "/monitor",
        query_params: Map.put(@base_params, "upstream_host", "chat")
      )
    end
  end

  describe "arriving from a connection" do
    # "WebSocket Sessions" on a connection opens this tab under a new filter,
    # so a page left in the URL from an earlier visit must not carry over.
    test "WebSocket Sessions starts on page 1", %{conn: conn, tenant: tenant} do
      connection = create_inbound_connection(tenant)

      for _n <- 1..22 do
        create_ws_session(tenant, %{inbound_connection_id: connection.id})
      end

      session =
        conn
        |> visit(
          "/monitor?monitor_tab=connections&connection_subtab=inbound&ws_page=2&connections_expanded=" <>
            connection.id
        )
        |> click_button(
          ~s(button[phx-click="show_traffic"][phx-value-tab="websocket"]),
          "WebSocket Sessions"
        )

      # The connection's expanded row stays in the URL for the way back.
      assert_url(session, "/monitor",
        query_params:
          Map.merge(@base_params, %{
            "inbound_connection_id" => connection.id,
            "connections_expanded" => ExpansionIds.to_param(MapSet.new([connection.id]))
          })
      )

      assert length(rows(session)) == 20
    end
  end

  describe "live sessions" do
    test "only a live session matching the filter is added", %{conn: conn, tenant: tenant} do
      session = visit(conn, @page <> "&upstream_host=chat")
      assert rows(session) == []

      match = create_ws_session(tenant, %{upstream_host: "chat.example.test"})
      miss = create_ws_session(tenant, %{upstream_host: "feed.example.net"})

      push_live(session.view, :websocket_sessions, [
        {:websocket_session_created, miss},
        {:websocket_session_created, match}
      ])

      assert rows(session) == [match.id]
    end
  end

  defp rows(session), do: visible_row_ids(session, @table)

  defp ids(sessions, keys), do: Enum.map(keys, &Map.fetch!(sessions, &1).id)

  # Oldest first.
  defp seed_chat(tenant, count) do
    for _n <- 1..count, do: create_ws_session(tenant, %{upstream_host: "chat.example.test"})
  end

  defp total_sessions(%PhoenixTest.Live{view: view}) do
    html = LiveViewTest.render(view)
    [[_, count]] = Regex.scan(~r/Total Sessions\s*<\/div>\s*<div[^>]*>\s*(\d+)/, html)
    String.to_integer(count)
  end

  # A text filter applies after its debounce, so its URL patch lands a while
  # after the keystroke. `assert_url/3` settles once; this settles until the
  # path matches, carrying the settled session forward so no patch is lost.
  defp await_url(session, query, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 3_000
    session = settle_path(session)

    try do
      assert_url(session, "/monitor", query_params: query)
    rescue
      error in ExUnit.AssertionError ->
        if System.monotonic_time(:millisecond) > deadline, do: reraise(error, __STACKTRACE__)
        Process.sleep(25)
        await_url(session, query, deadline)
    end
  end
end

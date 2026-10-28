defmodule AlterneraProxyWeb.Features.MonitorWsMessagesTest do
  @moduledoc """
  The monitor's WebSocket Messages tab, driven through its filter panel and
  pager the way a user does it, with the rows and the URL read back.

  Every URL assertion is exact, so a param that leaks through (or one the
  page forgets to write) fails the test. The monitor always carries its tab,
  time range and the two collapse flags, so those are merged into every
  expected URL.

  Text filters are debounced server-side for 300 ms, so their rows and their
  URL are awaited; the selects apply at once.
  """

  use AlterneraProxyWeb.FeatureCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.Live.Shared.ExpansionIds

  @page "/monitor?monitor_tab=websocket_messages"
  @form "#ws-message-filter-form"
  @table "#ws-messages-stream"
  @base_params %{
    "monitor_tab" => "websocket_messages",
    "time_range" => "60",
    "stats_collapsed" => "false",
    "monitor_filters_collapsed" => "false"
  }

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{current_tenant_id: tenant.id, timezone: "UTC", auto_pause_on_expand: false})

    chat = create_ws_session(tenant, %{upstream_url: "wss://chat.example.test/socket"})
    feed = create_ws_session(tenant, %{upstream_url: "wss://feed.example.net/stream"})

    {:ok, conn: log_in_user(conn, user), tenant: tenant, chat: chat, feed: feed}
  end

  # Newest first, so the rows read back in reverse order of creation.
  defp seed(%{tenant: tenant, chat: chat, feed: feed}) do
    hello = create_ws_message(tenant, chat, %{payload_text: "hello orders"})

    ack =
      create_ws_message(tenant, chat, %{
        direction: "server_to_client",
        payload_text: "ack orders"
      })

    ping = create_ws_message(tenant, feed, %{payload_text: "ping"})

    %{hello: hello, ack: ack, ping: ping}
  end

  describe "filter panel" do
    test "each field narrows the rows and is written to the URL", %{conn: conn} = context do
      m = seed(context)

      session = visit(conn, @page)
      assert rows(session) == ids(m, [:ping, :ack, :hello])

      session =
        session
        |> within(@form, &fill_in(&1, "URL", with: "socket"))
        |> await_rows(@table, ids(m, [:ack, :hello]))
        |> await_url(Map.put(@base_params, "msg_url", "socket"))

      session = within(session, @form, &select(&1, "Direction", option: "Server → Client"))
      assert rows(session) == ids(m, [:ack])

      session =
        session
        |> within(@form, &fill_in(&1, "Payload", with: "ack"))
        |> within(@form, &fill_in(&1, "Session ID", with: context.chat.id))
        |> await_url(
          Map.merge(@base_params, %{
            "msg_url" => "socket",
            "msg_direction" => "server_to_client",
            "payload" => "ack",
            "session_id" => context.chat.id
          })
        )

      assert rows(session) == ids(m, [:ack])
    end

    test "a deep link shows the same rows and fills the fields in", %{conn: conn} = context do
      m = seed(context)

      session =
        visit(conn, @page <> "&msg_url=socket&msg_direction=client_to_server&time_range=1440")

      assert rows(session) == ids(m, [:hello])

      session
      |> assert_has(~s(#{@form} input[name="ws_message_filters[url]"][value="socket"]))
      |> assert_has(~s(#{@form} select[name="ws_message_filters[direction]"] option[selected]),
        text: "Client → Server"
      )
      # The time range is the monitor's, read from the URL like the filters.
      |> assert_has(~s(#{@form} select[name="ws_message_filters[time_range]"] option[selected]),
        text: "Last 24 hours"
      )
    end

    test "Clear brings every row back and drops the params", %{conn: conn} = context do
      m = seed(context)

      session =
        conn
        |> visit(@page <> "&msg_url=socket&msg_direction=client_to_server&payload=hello")
        |> click_button(~s(#websocket-messages-tab [aria-label="Clear Filters"]), "Clear")

      assert rows(session) == ids(m, [:ping, :ack, :hello])
      assert_url(session, "/monitor", query_params: @base_params)
      assert_has(session, ~s(#{@form} input[name="ws_message_filters[url]"][value=""]))
    end

    # `url` and `direction` are the HTTP tab's keys, and every tab shares the
    # query string. Read here too, an HTTP URL filter followed the user onto
    # this tab and hid every message, and an HTTP direction of `forward` left
    # the list alone but turned away every live message.
    test "the HTTP tab's filters do not follow the user here", %{conn: conn} = context do
      m = seed(context)

      session =
        conn
        |> visit("/monitor?monitor_tab=http&url=orders&direction=forward")
        |> http_loaded()
        |> click_button(
          ~s(#monitor-tabs button[phx-value-tab="websocket_messages"]),
          "WebSocket Messages"
        )

      assert rows(session) == ids(m, [:ping, :ack, :hello])
      assert_has(session, ~s(#{@form} input[name="ws_message_filters[url]"][value=""]))

      live = create_ws_message(context.tenant, context.chat)

      push_live(session.view, :websocket_messages, [
        {:websocket_message_created, ws_message_broadcast_shape(live, context.chat)}
      ])

      assert hd(rows(session)) == live.id
    end
  end

  describe "pagination" do
    # Twenty per page: 22 matching messages put exactly the two oldest on
    # page 2, with no gap and no overlap at the boundary.
    test "page 2 follows page 1 with no gap, survives a reload, and a filter change drops it",
         %{conn: conn} = context do
      matching = seed_orders(context, 22)
      create_ws_message(context.tenant, context.chat, %{payload_text: "ping"})

      newest_first = matching |> Enum.reverse() |> Enum.map(& &1.id)
      {page_one, page_two} = Enum.split(newest_first, 20)

      filtered = Map.put(@base_params, "payload", "orders")

      session =
        conn
        |> visit(@page)
        |> within(@form, &fill_in(&1, "Payload", with: "orders"))
        |> await_rows(@table, page_one)
        |> await_url(filtered)

      session = click_button(session, "Next")
      assert rows(session) == page_two

      paged = Map.put(filtered, "ws_messages_page", "2")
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
      session = within(session, @form, &select(&1, "Type", option: "Text"))
      assert rows(session) == page_one
      assert_url(session, "/monitor", query_params: Map.put(filtered, "message_type", "text"))
    end

    test "Clear drops the page along with the filters", %{conn: conn} = context do
      seed_orders(context, 22)

      session =
        conn
        |> visit(@page <> "&payload=orders&ws_messages_page=2")
        |> click_button(~s(#websocket-messages-tab [aria-label="Clear Filters"]), "Clear")

      assert length(rows(session)) == 20
      assert_url(session, "/monitor", query_params: @base_params)
    end

    test "a time range change keeps the filters and drops the page", %{conn: conn} = context do
      seed_orders(context, 22)

      session = visit(conn, @page <> "&payload=orders&ws_messages_page=2")
      assert length(rows(session)) == 2

      session = within(session, @form, &select(&1, "Time Range", option: "Last 24 hours"))
      assert length(rows(session)) == 20

      assert_url(session, "/monitor",
        query_params: Map.merge(@base_params, %{"payload" => "orders", "time_range" => "1440"})
      )
    end

    test "a page past the end shows the last page", %{conn: conn} = context do
      matching = seed_orders(context, 22)
      page_two = matching |> Enum.take(2) |> Enum.reverse() |> Enum.map(& &1.id)

      session = conn |> visit(@page <> "&payload=orders&ws_messages_page=9") |> settle_path()

      assert rows(session) == page_two
      assert_has(session, "span", text: "Page 2")

      assert_url(session, "/monitor",
        query_params: Map.merge(@base_params, %{"payload" => "orders", "ws_messages_page" => "2"})
      )
    end

    test "Go to Page 1 returns from page 2 and drops the param", %{conn: conn} = context do
      seed_orders(context, 22)

      session = visit(conn, @page <> "&payload=orders&ws_messages_page=2")
      assert length(rows(session)) == 2

      # A live message arriving while on page 2 is counted, not shown, and
      # offers the way back to page 1 where it is.
      live = create_ws_message(context.tenant, context.chat, %{payload_text: "more orders"})

      push_live(session.view, :websocket_messages, [
        {:websocket_message_created, ws_message_broadcast_shape(live, context.chat)}
      ])

      assert length(rows(session)) == 2

      session = click_button(session, "Go to Page 1")

      assert hd(rows(session)) == live.id
      assert_url(session, "/monitor", query_params: Map.put(@base_params, "payload", "orders"))
    end
  end

  describe "arriving from a session" do
    # "View Messages" on a session opens this tab under a new filter, so a
    # page left in the URL from an earlier visit must not carry over.
    test "View Messages starts on page 1", %{conn: conn} = context do
      seed_orders(context, 22)

      session =
        conn
        |> visit(
          "/monitor?monitor_tab=websocket&ws_messages_page=2&websocket_expanded=" <>
            context.chat.id
        )
        |> click_button(~s(button[phx-click="view_ws_messages"]), "View Messages")

      assert_url(session, "/monitor",
        query_params:
          Map.merge(@base_params, %{
            "session_id" => context.chat.id,
            "websocket_expanded" => ExpansionIds.to_param(MapSet.new([context.chat.id]))
          })
      )

      assert length(rows(session)) == 20
    end
  end

  describe "live messages" do
    test "only a live message matching the filter is added", %{conn: conn} = context do
      session = visit(conn, @page <> "&msg_url=socket")
      assert rows(session) == []

      match = create_ws_message(context.tenant, context.chat)
      miss = create_ws_message(context.tenant, context.feed)

      push_live(session.view, :websocket_messages, [
        {:websocket_message_created, ws_message_broadcast_shape(miss, context.feed)},
        {:websocket_message_created, ws_message_broadcast_shape(match, context.chat)}
      ])

      assert rows(session) == [match.id]
    end
  end

  defp rows(session), do: visible_row_ids(session, @table)

  defp ids(messages, keys), do: Enum.map(keys, &Map.fetch!(messages, &1).id)

  # Oldest first.
  defp seed_orders(%{tenant: tenant, chat: chat}, count) do
    for _n <- 1..count, do: create_ws_message(tenant, chat, %{payload_text: "orders"})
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

  # The HTTP tab reads its first page in a task; leaving the tab before it
  # lands kills the task mid-query, which takes the test's sandboxed
  # connection with it. Wait for it before switching away.
  defp http_loaded(%PhoenixTest.Live{view: view} = session) do
    Phoenix.LiveViewTest.render_async(view, 5_000)
    session
  end
end

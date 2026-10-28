defmodule AlterneraProxyWeb.ProxyMonitor.WsMessagesTabLiveFilterTest do
  @moduledoc """
  Filters must apply to LIVE (broadcast) WebSocket messages, not just to the
  database query that populates the table.

  The tab offers direction, message type, session, URL, payload and size
  filters; the live predicate must cover all of them, or broadcast messages
  bypass whatever it forgets. Same user-visible bug as the HTTP tab's stale
  `filters_lowercase`, different mechanism.

  Messages are injected the way the recorder delivers them: a
  `{:stream_batch, :websocket_messages, batch}` message to the monitor
  LiveView, carrying the field set `WebSocketMessageBuffer` broadcasts.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  @tab "/monitor?monitor_tab=websocket_messages"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "WS Live Filter User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # Mirrors AlterneraProxy.Proxy.WebSocketMessageBuffer's broadcast shape.
  defp broadcast_message(view, overrides) do
    message =
      Map.merge(
        %{
          # UUIDv7 from the production generator: the tab's time range is a
          # floor on the id, and a random v4 id sits under it ~0.6% of the time.
          id: Uniq.UUID.uuid7(),
          session_id: Ecto.UUID.generate(),
          direction: "client_to_server",
          message_type: "text",
          payload_size: 100,
          payload_preview: "hello world",
          sequence_number: 1,
          timestamp: DateTime.utc_now(),
          is_truncated: false,
          is_masked: false,
          is_compressed: false,
          is_fragmented: false,
          opcode: 1,
          session: %{upstream_url: "wss://chat.example.test/socket"}
        },
        overrides
      )

    send(
      view.pid,
      {:stream_batch, :websocket_messages,
       %{messages: [{:websocket_message_created, message}], count: 1, dropped: 0}}
    )

    render(view)
    message
  end

  # The tab's filter panel posts under the ws_message_filters namespace.
  defp set_filter(view, filters) do
    view
    |> form("#ws-message-filter-form", %{"ws_message_filters" => filters})
    |> render_change()
  end

  describe "url filter" do
    test "a message whose session url does not match is not shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, @tab)
      render_async(view, 5_000)
      set_filter(view, %{"url" => "chat.example.test"})

      broadcast_message(view, %{
        payload_preview: "unmatched-url-marker",
        session: %{upstream_url: "wss://other.example.test/socket"}
      })

      refute render(view) =~ "unmatched-url-marker"
    end

    test "a message whose session url matches is shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, @tab)
      render_async(view, 5_000)
      set_filter(view, %{"url" => "chat.example.test"})

      broadcast_message(view, %{payload_preview: "matched-url-marker"})

      assert render(view) =~ "matched-url-marker"
    end

    # The row renders `strip_query_params/1`, so a match on the query string
    # would be invisible in the table. Same rule as the HTTP tab's URL filter.
    test "a term only in the session url's query string does not match", %{conn: conn} do
      {:ok, view, _html} = live(conn, @tab)
      render_async(view, 5_000)
      set_filter(view, %{"url" => "token"})

      broadcast_message(view, %{
        payload_preview: "query-only-marker",
        session: %{upstream_url: "wss://chat.example.test/socket?token=abc"}
      })

      refute render(view) =~ "query-only-marker"
    end

    test "the same session url still matches on its path", %{conn: conn} do
      {:ok, view, _html} = live(conn, @tab)
      render_async(view, 5_000)
      set_filter(view, %{"url" => "chat.example.test/socket"})

      broadcast_message(view, %{
        payload_preview: "path-marker",
        session: %{upstream_url: "wss://chat.example.test/socket?token=abc"}
      })

      assert render(view) =~ "path-marker"
    end
  end

  describe "payload filter" do
    test "a message whose payload does not match is not shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, @tab)
      render_async(view, 5_000)
      set_filter(view, %{"payload" => "subscribe"})

      broadcast_message(view, %{payload_preview: "unmatched-payload-marker"})

      refute render(view) =~ "unmatched-payload-marker"
    end

    test "a message whose payload matches is shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, @tab)
      render_async(view, 5_000)
      set_filter(view, %{"payload" => "subscribe"})

      broadcast_message(view, %{payload_preview: "subscribe matched-payload-marker"})

      assert render(view) =~ "matched-payload-marker"
    end
  end

  describe "size filters" do
    test "a message below size_min is not shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, @tab)
      render_async(view, 5_000)
      set_filter(view, %{"size_min" => "1KB"})

      broadcast_message(view, %{payload_size: 100, payload_preview: "too-small-marker"})

      refute render(view) =~ "too-small-marker"
    end

    test "a message above size_max is not shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, @tab)
      render_async(view, 5_000)
      set_filter(view, %{"size_max" => "1KB"})

      broadcast_message(view, %{payload_size: 5000, payload_preview: "too-big-marker"})

      refute render(view) =~ "too-big-marker"
    end

    test "a message inside the size range is shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, @tab)
      render_async(view, 5_000)
      set_filter(view, %{"size_min" => "1KB", "size_max" => "10KB"})

      broadcast_message(view, %{payload_size: 5000, payload_preview: "in-range-marker"})

      assert render(view) =~ "in-range-marker"
    end
  end

  describe "filters already covered before this fix" do
    test "direction filter still applies to live messages", %{conn: conn} do
      {:ok, view, _html} = live(conn, @tab)
      render_async(view, 5_000)
      set_filter(view, %{"direction" => "server_to_client"})

      broadcast_message(view, %{
        direction: "client_to_server",
        payload_preview: "wrong-direction-marker"
      })

      refute render(view) =~ "wrong-direction-marker"
    end

    test "message type filter still applies to live messages", %{conn: conn} do
      {:ok, view, _html} = live(conn, @tab)
      render_async(view, 5_000)
      set_filter(view, %{"message_type" => "binary"})

      broadcast_message(view, %{message_type: "text", payload_preview: "wrong-type-marker"})

      refute render(view) =~ "wrong-type-marker"
    end
  end
end

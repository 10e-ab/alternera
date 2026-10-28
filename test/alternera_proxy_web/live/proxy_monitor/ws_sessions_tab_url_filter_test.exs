defmodule AlterneraProxyWeb.ProxyMonitor.WsSessionsTabUrlFilterTest do
  @moduledoc """
  The WebSocket Sessions tab's URL filter matches the upstream URL's PATH, not
  its query string — the same rule the HTTP tab follows, for the same reason:
  the row renders `strip_query_params/1`, so a query-string hit shows a row
  with no visible trace of the search term.

  This tab runs the predicate THREE times over: an Ash query for the list, a
  raw Ecto query for the statistics panel, and an in-memory predicate for
  live-streamed sessions. All three must agree, or the list and its own
  session count contradict each other.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.WebSocketSession

  @tab "/monitor?monitor_tab=websocket"

  # `token` sits in the query string here — invisible in the rendered row.
  @query_only_url "wss://queryonly.example.test/socket?token=abc"
  # …and in the path here.
  @path_url "wss://pathmatch.example.test/token/socket"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "WS Session Filter User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_session(tenant, url, session_id) do
    uri = URI.parse(url)

    WebSocketSession
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      session_id: session_id,
      client_ip: "127.0.0.1",
      client_port: 12_345,
      upstream_url: url,
      upstream_host: uri.host,
      upstream_port: 443,
      protocol: "wss",
      connected_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # The statistics panel's "Total Sessions" card, which is fed by the raw Ecto
  # query rather than by the list.
  defp total_sessions(html) do
    [[_, count]] = Regex.scan(~r/Total Sessions\s*<\/div>\s*<div[^>]*>\s*(\d+)/, html)
    String.to_integer(count)
  end

  describe "the list query (Ash)" do
    test "a session whose term is only in the query string is not listed", %{
      conn: conn,
      tenant: tenant
    } do
      create_session(tenant, @query_only_url, "query-only-session")
      create_session(tenant, @path_url, "path-session")

      {:ok, view, _html} = live(conn, @tab <> "&ws_url=token")
      html = render_async(view, 5_000)

      assert html =~ "pathmatch.example.test"
      refute html =~ "queryonly.example.test"
    end

    test "both are listed when the filter matches their shared path segment", %{
      conn: conn,
      tenant: tenant
    } do
      create_session(tenant, @query_only_url, "query-only-session")
      create_session(tenant, @path_url, "path-session")

      {:ok, view, _html} = live(conn, @tab <> "&ws_url=socket")
      html = render_async(view, 5_000)

      assert html =~ "pathmatch.example.test"
      assert html =~ "queryonly.example.test"
    end
  end

  describe "the statistics query (Ecto)" do
    test "counts the same sessions the list shows", %{conn: conn, tenant: tenant} do
      for n <- 1..3, do: create_session(tenant, @query_only_url, "query-only-#{n}")
      create_session(tenant, @path_url, "path-session")

      {:ok, view, _html} = live(conn, @tab)
      unfiltered = render_async(view, 5_000)
      assert total_sessions(unfiltered) == 4

      # Only the path match survives — a stats query still reading the query
      # string would count all four and contradict the single listed row.
      {:ok, view, _html} = live(conn, @tab <> "&ws_url=token")
      filtered = render_async(view, 5_000)
      assert total_sessions(filtered) == 1
    end
  end

  describe "the live predicate (in memory)" do
    # Mirrors what ProxyMonitorLive forwards to the tab from StreamBuffer.
    # The session is created AFTER mount, so it reaches the view only through
    # this message and not through the initial list load.
    defp broadcast_session(view, tenant, url, session_id) do
      session = create_session(tenant, url, session_id)

      send(
        view.pid,
        {:stream_batch, :websocket_sessions,
         %{messages: [{:websocket_session_created, session}], count: 1, dropped: 0}}
      )

      render(view)
    end

    test "a live session matching only in the query string is not shown", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, @tab <> "&ws_url=token")
      render_async(view, 5_000)

      broadcast_session(view, tenant, @query_only_url, "live-query-only")

      refute render(view) =~ "queryonly.example.test"
    end

    test "a live session matching on its path is shown", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, @tab <> "&ws_url=token")
      render_async(view, 5_000)

      broadcast_session(view, tenant, @path_url, "live-path")

      assert render(view) =~ "pathmatch.example.test"
    end
  end
end

defmodule AlterneraProxyWeb.ProxyMonitor.WsViewMessagesNavigationTest do
  @moduledoc """
  "View Messages" on a WebSocket session must navigate via the URL: the
  messages tab and the session_id filter both belong in the query string so
  the filtered view survives reload and can be shared. The old handler
  switched tabs with a bare assign + send_update and left the URL on the
  sessions tab with no session_id param.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "WS Navigation User",
        current_tenant_id: tenant.id,
        timezone: "UTC"
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "View Messages patches the URL with the messages tab and session_id", %{conn: conn} do
    # A stale messages-tab filter in the URL must be replaced, not kept
    {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket&payload=stale-filter")
    render_async(view, 5_000)

    session_id = Ecto.UUID.generate()

    render_click(view, "view_ws_messages", %{"session-id" => session_id})

    path = assert_patch(view)
    assert path =~ "monitor_tab=websocket_messages"
    assert path =~ "session_id=#{session_id}"
    refute path =~ "stale-filter"

    # The messages tab mounts with the session filter applied from the URL
    assert has_element?(
             view,
             "#ws-message-filter-form input[name='ws_message_filters[session_id]'][value='#{session_id}']"
           )
  end
end

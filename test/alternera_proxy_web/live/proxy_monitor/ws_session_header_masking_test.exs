defmodule AlterneraProxyWeb.ProxyMonitor.WsSessionHeaderMaskingTest do
  @moduledoc """
  A WebSocket session's upgrade request headers and query params are masked
  on screen by the tenant's lists, as an HTTP exchange's are. Both the
  Sessions tab and the expanded row on the Messages tab showed them raw —
  typically an `Authorization` header or a session cookie. The session URL
  is shown without its query string, but a row's tooltip and the details'
  copy button carry it whole, so a masked param's value is replaced there
  too, on the monitor and on the Search page's WebSocket Sessions type.
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, not the per-test instance an async test gets, so the tenant's
  # mask lists have to be in the global one.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.WebSocketMessage
  alias AlterneraProxy.Proxy.WebSocketSession
  alias AlterneraProxy.SettingsCache

  @mask AlterneraProxy.Settings.default_mask_value()
  @secret_header "Bearer ws-sekrit"
  @secret_param "ws-tok-123"

  setup %{conn: conn} do
    tenant = create_tenant(%{mask_headers: ["authorization"], mask_query_params: ["token"]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    user =
      create_user(%{
        name: "WS Header Masking User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    session =
      WebSocketSession
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        session_id: "session-#{System.unique_integer([:positive])}",
        client_ip: "127.0.0.1",
        client_port: 12_345,
        upstream_url: "wss://app.example.test/sock?Token=#{@secret_param}&room=shown-param",
        upstream_host: "app.example.test",
        upstream_port: 443,
        protocol: "wss",
        connected_at: DateTime.utc_now(),
        headers: %{"Authorization" => @secret_header, "X-Visible" => "shown-header"},
        query_params: %{"Token" => @secret_param, "room" => "shown-param"}
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, session: session}
  end

  defp assert_masked(html) do
    refute html =~ @secret_header
    refute html =~ @secret_param
    assert html =~ @mask
    assert html =~ "shown-header"
    assert html =~ "shown-param"
  end

  test "the Sessions tab masks the expanded session", %{conn: conn, session: session} do
    {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket")
    render_async(view, 5_000)

    view
    |> element("[phx-click=toggle_expand][phx-value-id='#{session.id}']")
    |> render_click()

    assert_masked(render(view))
  end

  test "the Sessions tab's row tooltip does not carry a masked param", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket")
    render_async(view, 5_000)

    html = render(view)
    assert html =~ "app.example.test/sock"
    refute html =~ @secret_param
  end

  test "Search's WebSocket Sessions type masks the row and the expanded session",
       %{conn: conn, session: session} do
    {:ok, view, _html} =
      live(
        conn,
        "/search?search_type=websocket_sessions&time_range=60&upstream_host=app.example.test"
      )

    assert wait_for(view, &(&1 =~ "app.example.test/sock"))
    refute render(view) =~ @secret_param

    render_click(view, "toggle_expand", %{"id" => session.id})

    assert wait_for(view, &(&1 =~ "shown-header"))
    assert_masked(render(view))
  end

  defp wait_for(view, pred, tries \\ 200) do
    cond do
      pred.(render(view)) -> true
      tries == 0 -> false
      true -> Process.sleep(20) && wait_for(view, pred, tries - 1)
    end
  end

  test "the Messages tab masks the session shown with an expanded message",
       %{conn: conn, tenant: tenant, session: session} do
    message =
      WebSocketMessage
      |> Ash.Changeset.for_create(:create, %{
        session_id: session.id,
        direction: "client_to_server",
        message_type: "text",
        opcode: 1,
        payload_size: 5,
        payload_preview: "hello",
        payload_text: "hello",
        payload_storage_type: "inline_text",
        sequence_number: 1,
        timestamp: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket_messages")
    render_async(view, 5_000)

    view
    |> element("[phx-click=toggle_expand][phx-value-id='#{message.id}']")
    |> render_click()

    assert_masked(render(view))
  end
end

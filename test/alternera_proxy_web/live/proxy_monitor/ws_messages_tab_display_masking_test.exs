defmodule AlterneraProxyWeb.ProxyMonitor.WsMessagesTabDisplayMaskingTest do
  @moduledoc """
  A WebSocket payload is masked when it is SHOWN, from the stored full form
  — the same display-only rule the HTTP tab applies. The recorder used to
  mask at write time instead (`websocket_recorder_redaction_test.exs`), so
  the tab never had to; now that the stored payload is the full one, a row
  rendered without masking would show the value the tenant configured to
  hide.
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, not the per-test instance an async test gets, so the tenant's
  # patterns have to be in the global one.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.WebSocketMessage
  alias AlterneraProxy.Proxy.WebSocketSession
  alias AlterneraProxy.SettingsCache

  @tab "/monitor?monitor_tab=websocket_messages"
  @mask AlterneraProxy.Settings.default_mask_value()

  setup %{conn: conn} do
    tenant = create_tenant(%{mask_body_patterns: [~s("card":\\s*"[^"]*")]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    user =
      create_user(%{
        name: "WS Display Masking User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_session(tenant) do
    WebSocketSession
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      session_id: "session-#{System.unique_integer([:positive])}",
      client_ip: "127.0.0.1",
      client_port: 12_345,
      upstream_url: "wss://app.example.test/sock",
      upstream_host: "app.example.test",
      upstream_port: 443,
      protocol: "wss",
      connected_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_message(tenant, session, payload) do
    WebSocketMessage
    |> Ash.Changeset.for_create(:create, %{
      session_id: session.id,
      direction: "client_to_server",
      message_type: "text",
      opcode: 1,
      payload_size: byte_size(payload),
      payload_preview: payload,
      payload_text: payload,
      payload_storage_type: "inline_text",
      sequence_number: 1,
      timestamp: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  test "the stored payload is shown masked in the row and when expanded", %{
    conn: conn,
    tenant: tenant
  } do
    payload = ~s({"card": "4111-1111", "note": "lunch"})
    session = create_session(tenant)
    message = create_message(tenant, session, payload)

    {:ok, view, _html} = live(conn, @tab)
    html = render_async(view, 5_000)

    refute html =~ "4111-1111"
    assert html =~ @mask
    assert html =~ "lunch"

    html =
      view
      |> element("[phx-click=toggle_expand][phx-value-id='#{message.id}']")
      |> render_click()

    refute html =~ "4111-1111"
    assert html =~ @mask
  end
end

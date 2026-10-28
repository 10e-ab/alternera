defmodule AlterneraProxyWeb.SearchWebsocketDisplayMaskingTest do
  @moduledoc """
  The Search page's WebSocket Messages type shows payloads masked, from the
  stored full form, the way the monitor's tab does
  (`ws_messages_tab_display_masking_test.exs`): both render rows through
  `WebSocketMessageLoader.prepare_row/2`, so a value the tenant configured
  to hide is hidden in the table, in the expanded details and in the raw
  payload alike.
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, not the per-test instance an async test gets, so the tenant's
  # patterns have to be in the global one.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.SettingsCache

  @mask AlterneraProxy.Settings.default_mask_value()

  setup %{conn: conn} do
    tenant = create_tenant(%{mask_body_patterns: [~s("card":\\s*"[^"]*")]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    user =
      create_user(%{
        email: "search-ws-mask-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id,
        timezone: "UTC"
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "the stored payload is shown masked in the row and when expanded", %{
    conn: conn,
    tenant: tenant
  } do
    payload = ~s({"card": "4111-1111", "note": "lunch"})

    session =
      ListFixtures.create_ws_session(tenant, %{upstream_url: "wss://mask.example.test/sock"})

    message =
      ListFixtures.create_ws_message(tenant, session, %{
        payload_text: payload,
        payload_preview: payload
      })

    {:ok, view, _html} =
      live(conn, "/search?search_type=websocket_messages&payload=lunch&time_range=1440")

    await(view, &(&1 =~ "data-row-id=\"#{message.id}\""))
    html = render(view)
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

  defp await(view, pred, tries \\ 200) do
    cond do
      pred.(render(view)) -> :ok
      tries == 0 -> flunk("the row never appeared")
      true -> Process.sleep(20) && await(view, pred, tries - 1)
    end
  end
end

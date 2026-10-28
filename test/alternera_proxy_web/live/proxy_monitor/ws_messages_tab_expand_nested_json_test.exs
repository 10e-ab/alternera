defmodule AlterneraProxyWeb.ProxyMonitor.WsMessagesTabExpandNestedJsonTest do
  @moduledoc """
  "Expand nested" on a WebSocket message payload.

  The body hook in `app.js` reads `payload.content` from the
  `update_body_display` event. The tab's handler used to push the expanded
  text under `expanded_content`, so the click reached the server, the
  server did the work, and the hook found nothing to render. The event's
  key is the contract this test pins.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_ws_session: 1, create_ws_message: 3]

  @tab "/monitor?monitor_tab=websocket_messages"
  @component "#websocket-messages-tab"

  # A JSON payload whose `data` field is itself a JSON document in a string.
  @nested_payload ~s({"event":"order","data":"{\\"id\\":1,\\"tags\\":[\\"a\\",\\"b\\"]}"})

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "WS Expand Nested User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    session = create_ws_session(tenant)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, session: session}
  end

  # The params the Expand nested button carries (`phx-value-body-id`,
  # `phx-value-record-id`, `phx-value-record-type` in
  # `AlterneraDetailsView`), as LiveView delivers them.
  defp expand(view, body_id, record_id) do
    view
    |> with_target(@component)
    |> render_hook("expand_nested_json", %{
      "body-id" => body_id,
      "record-id" => record_id,
      "record-type" => "websocket_message"
    })
  end

  test "pushes the expanded payload under `content`", %{
    conn: conn,
    tenant: tenant,
    session: session
  } do
    message = create_ws_message(tenant, session, %{payload_text: @nested_payload})
    body_id = "ws-message-body-#{message.id}"

    {:ok, view, _html} = live(conn, @tab)
    render_async(view, 5_000)

    expand(view, body_id, message.id)

    assert_push_event(view, "update_body_display", %{
      "body_id" => ^body_id,
      "content" => content,
      "is_expanded" => true,
      "is_prettified" => true
    })

    # The nested string is a document now, not an escaped string.
    assert content =~ ~s("id": 1)
    assert content =~ ~s("tags": [)
    refute content =~ ~s(\\"id\\")
  end

  test "a missing message pushes nothing and does not crash the tab", %{
    conn: conn,
    tenant: tenant,
    session: session
  } do
    _present = create_ws_message(tenant, session, %{payload_text: @nested_payload})

    {:ok, view, _html} = live(conn, @tab)
    render_async(view, 5_000)

    expand(view, "ws-message-body-missing", Ecto.UUID.generate())

    refute_push_event(view, "update_body_display", %{"is_expanded" => true})
    assert Process.alive?(view.pid)
    assert has_element?(view, @component)
  end

  test "a payload that is not JSON pushes nothing", %{
    conn: conn,
    tenant: tenant,
    session: session
  } do
    message = create_ws_message(tenant, session, %{payload_text: "heartbeat"})

    {:ok, view, _html} = live(conn, @tab)
    render_async(view, 5_000)

    expand(view, "ws-message-body-#{message.id}", message.id)

    refute_push_event(view, "update_body_display", %{"is_expanded" => true})
    assert Process.alive?(view.pid)
  end
end

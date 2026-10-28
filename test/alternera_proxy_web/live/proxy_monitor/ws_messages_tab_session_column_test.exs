defmodule AlterneraProxyWeb.ProxyMonitor.WsMessagesTabSessionColumnTest do
  @moduledoc """
  The Session column has to tell two sessions apart.

  Session ids are UUIDv7, whose leading characters are the connect timestamp,
  so the sockets a browser opens together — an application socket and a
  live-reload socket, say — are identical there. Rendering a leading slice
  showed every one of them under the same id, and the interleaved rows of two
  sessions read as the traffic of one.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Proxy.WebSocketMessage
  alias AlterneraProxy.Proxy.WebSocketSession

  @tab "/monitor?monitor_tab=websocket_messages"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "WS Session Column User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # Both sockets open in the same millisecond, the way a browser opens them:
  # the ids agree through the timestamp and differ only in the random tail.
  defp create_session(tenant, path, at) do
    WebSocketSession
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      session_id: "session-#{System.unique_integer([:positive])}",
      client_ip: "127.0.0.1",
      client_port: 12_345,
      upstream_url: "wss://app.example.test#{path}",
      upstream_host: "app.example.test",
      upstream_port: 443,
      protocol: "wss",
      connected_at: at
    })
    |> Ash.Changeset.force_change_attribute(:id, uuid7_at(at))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # `UUIDv7.from_datetime/1` is a partition FLOOR — a zeroed tail, so two calls
  # for one instant collide. Keep its timestamp groups and randomise the rest,
  # which is what the generator produces for two sockets opened together.
  defp uuid7_at(at) do
    [time_high, time_low | _] = at |> UUIDv7.from_datetime() |> String.split("-")

    Enum.join([time_high, time_low, "7" <> hex(3), "8" <> hex(3), hex(12)], "-")
  end

  defp hex(n) do
    n |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower) |> binary_part(0, n)
  end

  defp create_message(tenant, session, sequence_number) do
    WebSocketMessage
    |> Ash.Changeset.for_create(:create, %{
      session_id: session.id,
      direction: "client_to_server",
      message_type: "text",
      opcode: 1,
      payload_size: 37,
      payload_preview: "heartbeat",
      sequence_number: sequence_number,
      timestamp: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # The rendered TEXT of the Session cells. The full id also sits in the cell's
  # title attribute, so matching the raw HTML would pass on any slice at all.
  defp session_cells(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find("span.cursor-help.font-mono")
    |> Enum.map(&(&1 |> Floki.text() |> String.trim()))
    |> Enum.reject(&(&1 == ""))
  end

  test "sessions opened in the same millisecond render distinct ids", %{
    conn: conn,
    tenant: tenant
  } do
    at = DateTime.utc_now()
    app_socket = create_session(tenant, "/live/websocket", at)
    live_reload_socket = create_session(tenant, "/phoenix/live_reload/socket/websocket", at)

    assert String.slice(app_socket.id, 0, 8) == String.slice(live_reload_socket.id, 0, 8),
           "precondition: ids minted together share their leading characters"

    create_message(tenant, app_socket, 1)
    create_message(tenant, live_reload_socket, 1)

    {:ok, view, _html} = live(conn, @tab)
    html = render_async(view, 5_000)

    cells = session_cells(html)

    assert length(cells) == 2
    assert Enum.uniq(cells) == cells
  end
end

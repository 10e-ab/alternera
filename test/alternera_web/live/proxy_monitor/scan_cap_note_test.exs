defmodule AlterneraWeb.ProxyMonitor.ScanCapNoteTest do
  @moduledoc """
  A filtered list that stopped at the tenant's row limit says which times it
  searched. WebSocket Messages counts those rows back from the end of the
  range: counting from now, a range that ended before the newest rows came
  out empty, whatever it held.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.ListFixtures
  import Alternera.TestHelpers
  import AlterneraWeb.ListHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Partition.UUIDv7

  # The lowest limit a tenant can set.
  @limit 1_000

  setup %{conn: conn} do
    tenant = create_tenant(%{monitor_max_scan_rows: @limit})
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})
    session = create_ws_session(tenant, %{upstream_url: "ws://example.test/feed"})
    message = create_ws_message(tenant, session, %{})

    {:ok, conn: log_in_user(conn, user), tenant: tenant, message: message}
  end

  # The message again, once for each of the times.
  defp repeat(message, times) do
    ids = Enum.map(times, &UUIDv7.from_datetime/1)

    Alternera.Repo.query!(
      """
      INSERT INTO websocket_messages
      SELECT (jsonb_populate_record(m, jsonb_build_object('id', ids.id))).*
      FROM websocket_messages m, unnest($1::text[]) AS ids(id)
      WHERE m.id = $2 AND m.tenant_id = $3
      """,
      [ids, Ecto.UUID.dump!(message.id), Ecto.UUID.dump!(message.tenant_id)]
    )

    ids
  end

  defp open(conn, params) do
    query =
      URI.encode_query(
        Map.merge(
          %{"monitor_tab" => "websocket_messages", "message_type" => "text"},
          params
        )
      )

    {:ok, view, _html} = live(conn, "/monitor?" <> query)
    render_async(view, 5_000)
    view
  end

  defp local(at), do: Calendar.strftime(at, "%Y-%m-%dT%H:%M")

  test "names the times it searched, to the second", %{conn: conn, message: message} do
    now = DateTime.utc_now()
    # One a second, so the newest thousand are the last 17 minutes.
    repeat(message, Enum.map(1..1_100, &DateTime.add(now, -&1, :second)))

    html = conn |> open(%{"time_range" => "60"}) |> render()

    assert html =~
             ~r/Searched [^,]*\d\d:\d\d:\d\d to [^,]*\d\d:\d\d:\d\d, the newest\s+1,000 rows/
  end

  test "a range that ended before the newest rows keeps its own", ctx do
    now = DateTime.utc_now()
    repeat(ctx.message, Enum.map(1..1_100, &DateTime.add(now, -&1, :second)))
    [old] = repeat(ctx.message, [DateTime.add(now, -10, :hour)])

    view =
      open(ctx.conn, %{
        "time_range" => "custom",
        "date_from" => local(DateTime.add(now, -12, :hour)),
        "date_to" => local(DateTime.add(now, -8, :hour))
      })

    assert visible_row_ids(view, "#ws-messages-stream") == [old]
    refute render(view) =~ "Searched "
  end
end

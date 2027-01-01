defmodule AlterneraWeb.ProxyMonitor.ConnectionsTabCloseEventTest do
  @moduledoc """
  A connection's close event when the database refused what it says: the row
  on screen must not stay open until the page is reloaded.
  """

  use AlterneraWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Alternera.ListFixtures
  import AlterneraWeb.ListHelpers
  import Alternera.TestHelpers

  @tab "/monitor?monitor_tab=connections"
  @table "#connections-stream-inbound"

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})
    {:ok, view, _html} = live(log_in_user(conn, user), @tab)
    render_async(view, 5_000)

    record = create_inbound_connection(tenant, %{target_host: "api.example.test"})
    open = inbound_connection_broadcast_shape(record)
    push_live(view, :inbound_connections, [{:inbound_open, open}])
    assert visible_row_ids(view, @table) == [to_string(record.id)]

    close = %{
      id: to_string(record.id),
      disconnected_at: DateTime.utc_now(),
      close_reason: "idle_timeout",
      total_request_count: nil,
      bytes_sent: 7,
      bytes_received: nil
    }

    %{view: view, record: record, close: close}
  end

  test "a row that is still open in the database shows its closing", ctx do
    assert has_element?(ctx.view, @table, "Active")
    push_live(ctx.view, :inbound_connections, [{:inbound_close, ctx.close}])

    assert visible_row_ids(ctx.view, @table) == [to_string(ctx.record.id)]
    assert has_element?(ctx.view, @table, "Closed")
  end

  test "a row that was never written leaves the list", ctx do
    from(c in "inbound_connections", where: c.id == type(^ctx.record.id, :binary_id))
    |> Alternera.Repo.delete_all()

    push_live(ctx.view, :inbound_connections, [{:inbound_close, ctx.close}])
    assert visible_row_ids(ctx.view, @table) == []
  end
end

defmodule AlterneraProxyWeb.ProxyMonitor.ConnectionsTabAliveWindowTest do
  @moduledoc """
  The Connections tab's time range selects connections that were ALIVE during
  the window, not connections that were OPENED during it.

  A connection's id is a UUIDv7, so it carries only the moment the connection
  was accepted. Filtering on the id alone dropped every connection that
  outlived the selected range — a pooled or tunnelled connection routinely
  does, which is most of what this tab is for.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Ecto.Query
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.InboundConnection
  alias AlterneraProxy.UUIDv7TestHelper

  @tab "/monitor?monitor_tab=connections&time_range=60"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Connections Window User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # The id is stamped from `connected_at` because that is what the window
  # filters on; leaving it to insert time would put every row inside the window.
  defp create_connection(tenant, host, connected_at, opts \\ []) do
    connection =
      InboundConnection
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        connection_id: "conn-#{System.unique_integer([:positive])}",
        connection_type: :https,
        client_ip: "127.0.0.1",
        client_port: 7777,
        target_host: host,
        target_port: 443,
        connected_at: connected_at
      })
      |> Ash.Changeset.force_change_attribute(
        :id,
        UUIDv7TestHelper.uuid7_from_datetime(connected_at)
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    case Keyword.get(opts, :disconnected_at) do
      nil ->
        connection

      %DateTime{} = at ->
        {1, _} =
          from(c in "inbound_connections",
            where: c.id == type(^connection.id, :binary_id),
            where: c.tenant_id == type(^tenant.id, :binary_id)
          )
          |> AlterneraProxy.Repo.update_all(set: [disconnected_at: DateTime.to_naive(at)])

        connection
    end
  end

  test "a connection still open from before the window is listed", %{conn: conn, tenant: tenant} do
    create_connection(tenant, "stillopen.example.test", hours_ago(3))

    {:ok, view, _html} = live(conn, @tab)
    html = render_async(view, 5_000)

    assert html =~ "stillopen.example.test"
  end

  test "a connection that closed inside the window is listed", %{conn: conn, tenant: tenant} do
    create_connection(tenant, "closedinside.example.test", hours_ago(3),
      disconnected_at: minutes_ago(5)
    )

    {:ok, view, _html} = live(conn, @tab)
    html = render_async(view, 5_000)

    assert html =~ "closedinside.example.test"
  end

  test "a connection that closed before the window is not listed", %{conn: conn, tenant: tenant} do
    create_connection(tenant, "closedbefore.example.test", hours_ago(3),
      disconnected_at: hours_ago(2)
    )

    {:ok, view, _html} = live(conn, @tab)
    html = render_async(view, 5_000)

    refute html =~ "closedbefore.example.test"
  end

  defp hours_ago(n), do: DateTime.add(DateTime.utc_now(), -n * 3600, :second)
  defp minutes_ago(n), do: DateTime.add(DateTime.utc_now(), -n * 60, :second)
end

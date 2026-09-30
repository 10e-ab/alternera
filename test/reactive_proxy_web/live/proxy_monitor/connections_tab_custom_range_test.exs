defmodule ReactiveProxyWeb.ProxyMonitor.ConnectionsTabCustomRangeTest do
  @moduledoc """
  The Connections tab's custom range is an ABSOLUTE window.

  It used to be collapsed to its length in minutes and re-anchored at "now",
  so picking a window that ended in the past silently showed the most recent
  connections instead of the ones inside the window. The datetime-local inputs
  also carry no offset, so the value has to be read in the viewer's timezone.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Proxy.InboundConnection

  setup %{conn: conn} do
    tenant = create_tenant()
    {:ok, conn: conn, tenant: tenant}
  end

  defp log_in_with_timezone(conn, tenant, timezone) do
    user =
      create_user(%{
        name: "Connections Range User",
        current_tenant_id: tenant.id,
        timezone: timezone,
        auto_pause_on_expand: false
      })

    log_in_user(conn, user)
  end

  # The id is stamped from `connected_at` because that is what the window
  # filters on; leaving it to insert time would put every row inside the window.
  defp create_connection(tenant, host, connected_at) do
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
    |> Ash.Changeset.force_change_attribute(:id, uuid_at(connected_at))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp hours_ago(n), do: DateTime.add(DateTime.utc_now(), -n * 3600, :second)

  defp local_input(%DateTime{} = dt, timezone) do
    dt
    |> DateTime.shift_zone!(timezone)
    |> Calendar.strftime("%Y-%m-%dT%H:%M")
  end

  defp custom_range_url(from_dt, to_dt, timezone) do
    "/monitor?" <>
      URI.encode_query(%{
        "monitor_tab" => "connections",
        "time_range" => "custom",
        "date_from" => local_input(from_dt, timezone),
        "date_to" => local_input(to_dt, timezone)
      })
  end

  test "a window that ends in the past lists what was alive in it, not what is recent", %{
    conn: conn,
    tenant: tenant
  } do
    conn = log_in_with_timezone(conn, tenant, "UTC")

    create_connection(tenant, "inwindow.example.test", hours_ago(5))
    create_connection(tenant, "afterwindow.example.test", hours_ago(1))

    {:ok, _view, html} = live(conn, custom_range_url(hours_ago(6), hours_ago(4), "UTC"))

    assert html =~ "inwindow.example.test"
    refute html =~ "afterwindow.example.test"
  end

  test "the window bounds are read in the viewer's timezone", %{conn: conn, tenant: tenant} do
    timezone = "Europe/Stockholm"
    conn = log_in_with_timezone(conn, tenant, timezone)

    create_connection(tenant, "inwindow.example.test", hours_ago(5))
    create_connection(tenant, "afterwindow.example.test", hours_ago(1))

    {:ok, _view, html} = live(conn, custom_range_url(hours_ago(6), hours_ago(4), timezone))

    assert html =~ "inwindow.example.test"
    refute html =~ "afterwindow.example.test"
  end

  test "a connection opened inside the window is listed", %{conn: conn, tenant: tenant} do
    conn = log_in_with_timezone(conn, tenant, "UTC")

    create_connection(tenant, "recent.example.test", hours_ago(1))

    {:ok, _view, html} = live(conn, custom_range_url(hours_ago(2), DateTime.utc_now(), "UTC"))

    assert html =~ "recent.example.test"
  end

  # A random UUIDv7 dated at `dt`: the timestamp prefix `from_datetime/1`
  # gives, the random bits of a fresh id. `from_datetime/1` alone is the
  # millisecond's lowest id, the same for every caller in that millisecond —
  # rows created back to back collide on the primary key, and the partitions
  # are shared by every async test.
  defp uuid_at(dt) do
    String.slice(UUIDv7.from_datetime(dt), 0, 14) <>
      String.slice(Ash.UUIDv7.generate(), 14..-1//1)
  end
end

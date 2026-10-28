defmodule AlterneraProxyWeb.ProxyMonitor.ConnectionsTabStatsTickTest do
  @moduledoc """
  The Connections tab re-reads its statistics panel on the monitor's stats
  tick, once the last read is 30s old (`StatsRefresh`).

  The panel is read from the database with every list load, and before the
  tick that was the only time: the cards stood still until the user reloaded.
  The tick reads the statistics alone, over the window and filters a list
  load would use at that moment, and leaves the list as it is.

  A tick carries its own time, so these tests send one from the future
  instead of waiting. Whether a read happened is observed through Repo
  telemetry: the statistics query is
  the only one the tab runs that averages anything ("avg("), and the event
  fires in the process that ran it, which tells this test's view from every
  other test's.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures

  alias AlterneraProxyWeb.ProxyMonitor.ConnectionsTab

  @tab "/monitor?monitor_tab=connections"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Stats Tick User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:alternera_proxy, :repo, :query],
      &__MODULE__.report_statistics_read/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    for _ <- 1..2, do: create_inbound_connection(tenant)

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  def report_statistics_read(_event, _measurements, %{query: query}, test_pid) do
    if is_binary(query) and String.contains?(query, "avg(") do
      send(test_pid, {:statistics_read, self()})
    end
  end

  # A card's value, matched whole: "2" must not pass for "12".
  defp card_value?(view, card, value) do
    has_element?(
      view,
      "#conn-stat-#{card} .text-2xl",
      Regex.compile!("\\A\\s*#{Regex.escape(value)}\\s*\\z")
    )
  end

  defp send_stats_tick(view, now_ms) do
    Phoenix.LiveView.send_update(view.pid, ConnectionsTab,
      id: "connections-tab",
      stats_tick: now_ms
    )

    render(view)
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  # Past the 30s the statistics are left alone for.
  defp later_ms, do: now_ms() + 31_000

  test "a tick shortly after the load reads nothing", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, @tab)
    render_async(view, 5_000)
    view_pid = view.pid

    assert card_value?(view, "active", "2")
    assert_received {:statistics_read, ^view_pid}

    create_inbound_connection(tenant)

    # Recorded after the load: not in the cards.
    assert card_value?(view, "active", "2")

    send_stats_tick(view, now_ms())
    send_stats_tick(view, now_ms() + 29_000)

    assert card_value?(view, "active", "2")
    refute_received {:statistics_read, ^view_pid}
  end

  test "a tick 30s after the load reads the statistics and only the statistics", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, view, _html} = live(conn, @tab)
    render_async(view, 5_000)
    view_pid = view.pid

    assert card_value?(view, "active", "2")
    assert_received {:statistics_read, ^view_pid}

    row = create_inbound_connection(tenant)

    send_stats_tick(view, later_ms())

    assert card_value?(view, "active", "3")
    assert_received {:statistics_read, ^view_pid}

    # A list reload would have brought the row in.
    refute has_element?(view, "[data-row-id='#{row.id}']")

    # That read is the new starting point: a tick that was due before it is
    # not due after it.
    send_stats_tick(view, now_ms())
    refute_received {:statistics_read, ^view_pid}
  end

  test "a tick reads nothing while the panel is collapsed", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, @tab <> "&stats_collapsed=true")
    render_async(view, 5_000)
    view_pid = view.pid

    # This tab reads its statistics with the list whether or not the panel
    # is open; only the tick is held back.
    refute has_element?(view, "#conn-stat-active")
    assert_received {:statistics_read, ^view_pid}

    create_inbound_connection(tenant)

    send_stats_tick(view, later_ms())

    refute_received {:statistics_read, ^view_pid}
  end

  test "a tick reads nothing while paused", %{conn: conn, tenant: tenant} do
    paused_at = DateTime.to_unix(DateTime.utc_now(), :millisecond)

    {:ok, view, _html} = live(conn, @tab <> "&paused_at=#{paused_at}")
    render_async(view, 5_000)
    view_pid = view.pid

    assert card_value?(view, "active", "2")
    assert_received {:statistics_read, ^view_pid}

    create_inbound_connection(tenant)

    send_stats_tick(view, later_ms())

    assert card_value?(view, "active", "2")
    refute_received {:statistics_read, ^view_pid}
  end
end

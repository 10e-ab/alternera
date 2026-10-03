defmodule ReactiveProxyWeb.ProxyMonitor.HttpTabStatisticsPanelTest do
  @moduledoc """
  The HTTP tab's statistics panel: four cards over the exchanges the list is
  showing (requests, errors, average response time, bytes).

  The figures come from the database and from nowhere else: read with each
  list load and when the panel is opened, and read again on the parent's
  stats tick once they are 30s old. Live rows do not move them.
  `HttpTabStatistics` has its own tests for the aggregate and for what the
  cards say, `StatsRefresh` for when a tick is due; these drive the panel
  through the mounted monitor. A tick carries its own time, so a test sends
  one from the future instead of waiting.

  Whether a database read happened is observed, not inferred: the aggregate
  is the only statement the monitor runs that averages anything, so "avg("
  identifies it. Repo telemetry fires in the process that ran the query,
  which is what lets a test tell its own view's reads from those of every
  other test running alongside.
  """

  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ReactiveProxy.ListFixtures
  import ReactiveProxyWeb.ListHelpers, only: [push_live: 3]

  alias ReactiveProxyWeb.ProxyMonitor.HttpTab

  @toggle_panel "#http-tab button[phx-click='toggle_stats_panel']"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Statistics User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:reactive_proxy, :repo, :query],
      &__MODULE__.report_statistics_read/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  def report_statistics_read(_event, _measurements, %{query: query}, test_pid) do
    if is_binary(query) and String.contains?(query, "avg(") do
      send(test_pid, {:statistics_read, self()})
    end
  end

  # A card's value, matched whole: "3" must not pass for "13" or "33.3%".
  defp card_value?(view, card, value) do
    has_element?(
      view,
      "#http-stat-#{card} .text-2xl",
      Regex.compile!("\\A\\s*#{Regex.escape(value)}\\s*\\z")
    )
  end

  # Four exchanges: two fail (one 5xx, one cut short), three carry a response
  # time averaging 2ms, and the bodies add up to exactly 1 KB.
  defp seed(tenant) do
    create_http_exchange(tenant, %{
      method: "POST",
      url: "https://orders.example.test/v1",
      response_time_us: 1_000,
      request_body_size: 100,
      response_body_size: 400
    })

    create_http_exchange(tenant, %{
      url: "https://orders.example.test/missing",
      status_code: 404,
      response_time_us: 2_000,
      response_body_size: 24
    })

    create_http_exchange(tenant, %{
      url: "https://billing.example.test/invoices",
      status_code: 503,
      response_time_us: 3_000
    })

    create_http_exchange(tenant, %{
      url: "https://billing.example.test/export",
      termination: :client_aborted,
      response_time_us: nil,
      response_body_size: 500
    })
  end

  # The parent's stats tick: every 5s in production, here with whatever time
  # the test wants it to carry.
  defp send_stats_tick(view, now_ms) do
    Phoenix.LiveView.send_update(view.pid, HttpTab, id: "http-tab", stats_tick: now_ms)

    render(view)
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  # Past the 30s the figures are left alone for.
  defp later_ms, do: now_ms() + 31_000

  # The parent's banner update. Same payload shape as
  # `maybe_notify_http_tab/2` in ProxyMonitorLive.
  defp send_stats_update(view, overrides) do
    stats =
      Map.merge(
        %{
          message_queue_len: 0,
          dropped_messages: 0,
          pending_updates: 0,
          rate_limit_stats: %{
            http: %{},
            websocket: %{},
            http_mode: :recording,
            websocket_mode: :recording
          }
        },
        overrides
      )

    Phoenix.LiveView.send_update(view.pid, HttpTab, id: "http-tab", stats_update: stats)

    render(view)
  end

  describe "the database baseline" do
    test "the cards show the figures for the listed exchanges on mount", %{
      conn: conn,
      tenant: tenant
    } do
      seed(tenant)

      {:ok, view, _html} = live(conn, "/monitor")

      assert card_value?(view, "requests", "4")
      assert has_element?(view, "#http-stat-requests", "Requests")
      assert has_element?(view, "#http-stat-requests", "in the selected range")

      assert card_value?(view, "errors", "50.0%")
      assert has_element?(view, "#http-stat-errors .text-amber-600")
      assert has_element?(view, "#http-stat-errors", "2 5xx or terminated early")

      assert card_value?(view, "avg-response", "2.0ms")
      assert has_element?(view, "#http-stat-avg-response", "Avg response")
      assert has_element?(view, "#http-stat-avg-response", "time to complete")

      assert card_value?(view, "data", "1.0 KB")
      assert has_element?(view, "#http-stat-data", "Data transferred")
      assert has_element?(view, "#http-stat-data", "request + response bodies")

      # The cards the panel had before it was about traffic.
      refute has_element?(view, "#http-stat-recording")
      refute has_element?(view, "#http-stat-connections")
      refute has_element?(view, "#http-stat-live-updates")
      refute has_element?(view, "#http-stat-live-list")
    end

    test "a tenant without traffic reads zero, not an error", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      assert card_value?(view, "requests", "0")
      assert card_value?(view, "errors", "-")
      refute has_element?(view, "#http-stat-errors .text-amber-600")
      assert card_value?(view, "avg-response", "-")
      assert card_value?(view, "data", "0 B")
    end

    test "another tenant's exchanges are not counted", %{conn: conn, tenant: tenant} do
      seed(tenant)

      other = create_tenant()

      for _ <- 1..3 do
        create_http_exchange(other, %{status_code: 500, response_body_size: 9_999})
      end

      {:ok, view, _html} = live(conn, "/monitor")

      assert card_value?(view, "requests", "4")
      assert card_value?(view, "errors", "50.0%")
      assert card_value?(view, "data", "1.0 KB")
    end

    test "a filter narrows the figures with the list", %{conn: conn, tenant: tenant} do
      seed(tenant)

      {:ok, view, _html} = live(conn, "/monitor")
      assert card_value?(view, "requests", "4")

      view
      |> form("#filter-form", %{"filters" => %{"url" => "orders"}})
      |> render_change()

      # The 200 and the 404: nothing failed, 1.5ms on average, 524 bytes.
      assert_eventually(fn -> assert card_value?(view, "requests", "2") end)
      assert card_value?(view, "errors", "0%")
      refute has_element?(view, "#http-stat-errors .text-amber-600")
      assert has_element?(view, "#http-stat-errors", "0 5xx or terminated early")
      assert card_value?(view, "avg-response", "1.5ms")
      assert card_value?(view, "data", "524 B")
    end

    test "a filter in the URL applies to the figures on mount", %{conn: conn, tenant: tenant} do
      seed(tenant)

      {:ok, view, _html} = live(conn, "/monitor?url=billing")

      assert card_value?(view, "requests", "2")
      assert card_value?(view, "errors", "100.0%")
      assert card_value?(view, "avg-response", "3.0ms")
    end

    test "a list reload reads them again", %{conn: conn, tenant: tenant} do
      seed(tenant)

      {:ok, view, _html} = live(conn, "/monitor")
      assert card_value?(view, "requests", "4")

      create_http_exchange(tenant, %{status_code: 500})

      view |> element("button[phx-click='refresh']") |> render_click()

      assert_eventually(fn -> assert card_value?(view, "requests", "5") end)
      assert card_value?(view, "errors", "60.0%")
    end
  end

  describe "live exchanges" do
    test "a recorded exchange that streams in does not move the cards", %{
      conn: conn,
      tenant: tenant
    } do
      seed(tenant)

      {:ok, view, _html} = live(conn, "/monitor")
      view_pid = view.pid

      assert card_value?(view, "requests", "4")
      assert_received {:statistics_read, ^view_pid}

      # Recorded and broadcast, as the recorder does it.
      record = create_http_exchange(tenant, %{status_code: 500, response_body_size: 1_024})
      push_live(view, :http_exchanges, [{:new_exchange, broadcast_shape(record)}])

      # In the list, not in the figures.
      assert has_element?(view, "[data-row-id='#{record.id}']")
      assert card_value?(view, "requests", "4")
      assert card_value?(view, "errors", "50.0%")
      assert card_value?(view, "data", "1.0 KB")
      refute_received {:statistics_read, ^view_pid}
    end
  end

  describe "the stats tick" do
    test "shortly after a read, reads nothing", %{conn: conn, tenant: tenant} do
      seed(tenant)

      {:ok, view, _html} = live(conn, "/monitor")
      view_pid = view.pid

      assert card_value?(view, "requests", "4")
      assert_received {:statistics_read, ^view_pid}

      create_http_exchange(tenant, %{status_code: 500})

      send_stats_tick(view, now_ms())
      send_stats_tick(view, now_ms() + 29_000)

      assert card_value?(view, "requests", "4")
      refute_received {:statistics_read, ^view_pid}
    end

    test "30s after the last read, reads the figures and only the figures", %{
      conn: conn,
      tenant: tenant
    } do
      seed(tenant)

      {:ok, view, _html} = live(conn, "/monitor")
      view_pid = view.pid

      assert card_value?(view, "requests", "4")
      assert_received {:statistics_read, ^view_pid}

      # Recorded, not broadcast: only a database read can show it.
      record = create_http_exchange(tenant, %{status_code: 500})

      send_stats_tick(view, later_ms())

      assert card_value?(view, "requests", "5")
      assert card_value?(view, "errors", "60.0%")
      assert_received {:statistics_read, ^view_pid}

      # A list reload would have brought the row in.
      refute has_element?(view, "[data-row-id='#{record.id}']")
      refute has_element?(view, "#http-tab[data-loading]")

      # That read is the new starting point: a tick that was due before it
      # is not due after it.
      send_stats_tick(view, now_ms())
      refute_received {:statistics_read, ^view_pid}
    end

    test "follows the filter in force", %{conn: conn, tenant: tenant} do
      seed(tenant)

      {:ok, view, _html} = live(conn, "/monitor?url=orders")
      assert card_value?(view, "requests", "2")

      create_http_exchange(tenant, %{url: "https://orders.example.test/v2"})
      create_http_exchange(tenant, %{url: "https://billing.example.test/v2"})

      send_stats_tick(view, later_ms())

      assert card_value?(view, "requests", "3")
    end

    test "reads nothing while the panel is collapsed", %{conn: conn, tenant: tenant} do
      seed(tenant)

      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http&stats_collapsed=true")
      view_pid = view.pid

      send_stats_tick(view, later_ms())

      refute_received {:statistics_read, ^view_pid}
    end

    test "reads nothing while paused", %{conn: conn, tenant: tenant} do
      seed(tenant)

      paused_at = DateTime.to_unix(DateTime.utc_now(), :millisecond)

      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http&paused_at=#{paused_at}")
      view_pid = view.pid

      assert card_value?(view, "requests", "4")
      assert_received {:statistics_read, ^view_pid}

      send_stats_tick(view, later_ms())

      assert card_value?(view, "requests", "4")
      refute_received {:statistics_read, ^view_pid}
    end
  end

  describe "a collapsed panel" do
    test "reads nothing until it is opened", %{conn: conn, tenant: tenant} do
      seed(tenant)

      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http&stats_collapsed=true")
      view_pid = view.pid

      refute has_element?(view, "#http-stat-requests")

      # A reload while collapsed does not read them either.
      view |> element("button[phx-click='refresh']") |> render_click()
      render(view)

      refute_received {:statistics_read, ^view_pid}

      view |> element(@toggle_panel) |> render_click()

      assert_eventually(fn -> assert card_value?(view, "requests", "4") end)
      assert card_value?(view, "errors", "50.0%")
      assert card_value?(view, "avg-response", "2.0ms")
      assert card_value?(view, "data", "1.0 KB")

      # Read once, by opening the panel: this is also what shows the probe
      # above would have seen a read, had there been one.
      assert_received {:statistics_read, ^view_pid}
      refute_received {:statistics_read, ^view_pid}
    end

    test "collapsing and reopening without a reload reads nothing again", %{
      conn: conn,
      tenant: tenant
    } do
      seed(tenant)

      {:ok, view, _html} = live(conn, "/monitor")
      view_pid = view.pid

      assert card_value?(view, "requests", "4")
      assert_received {:statistics_read, ^view_pid}

      view |> element(@toggle_panel) |> render_click()
      assert_eventually(fn -> refute has_element?(view, "#http-stat-requests") end)

      view |> element(@toggle_panel) |> render_click()
      assert_eventually(fn -> assert card_value?(view, "requests", "4") end)

      refute_received {:statistics_read, ^view_pid}
    end
  end

  describe "alerts" do
    test "still follow the parent's stats update, which reads no figures", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      view_pid = view.pid

      assert_received {:statistics_read, ^view_pid}

      refute has_element?(view, "#http-tab", "Live list is behind")
      refute has_element?(view, "#http-tab", "rows not shown in the live list")

      send_stats_update(view, %{dropped_messages: 3, message_queue_len: 1500})

      assert has_element?(view, "#http-tab", "Live list is behind - pause to let it catch up")

      assert has_element?(
               view,
               "#http-tab",
               "3 rows not shown in the live list (high load) - they are still recorded"
             )

      send_stats_update(view, %{
        rate_limit_stats: %{
          http: %{},
          websocket: %{},
          http_mode: :passthrough,
          websocket_mode: :recording
        }
      })

      assert has_element?(view, "#http-tab", "HTTP rate limit exceeded")
      refute has_element?(view, "#http-tab", "Live list is behind")

      refute_received {:statistics_read, ^view_pid}
    end
  end
end

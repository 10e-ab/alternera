defmodule AlterneraProxyWeb.ProxyMonitor.HttpTabStatisticsPanelTest do
  @moduledoc """
  The HTTP tab's statistics panel: four cards over the exchanges the list is
  showing (requests, errors, average response time, bytes).

  The figures come from the database and from nowhere else: read with each
  list load but a page turn, when the panel is opened, and again on the
  parent's stats tick once they are 30s old. Live rows do not move them.
  Every read runs in a task, so the list never waits for it.
  `HttpTabStatistics` has its own tests for the aggregate and for what the
  cards say, `StatsRefresh` for when a tick is due; these drive the panel
  through the mounted monitor. A tick carries its own time, so a test sends
  one from the future instead of waiting.

  Whether a database read happened is observed, not inferred: the aggregate
  is the only statement the monitor runs that averages anything, so "avg("
  identifies it. Repo telemetry fires in the process that ran the query, and
  a read's task names the view that started it as its first caller, which is
  what lets a test tell its own view's reads from those of every other test
  running alongside. The same event, fired once the query is done and before
  the task returns, is where a test holds a read back to look at the page
  while it is in flight.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures
  import AlterneraProxyWeb.ListHelpers, only: [push_live: 3]
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxyWeb.ProxyMonitor.HttpTab

  @toggle_panel "#http-tab button[phx-click='toggle_stats_panel']"
  @loading "#http-tab [data-stats-loading]"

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
      [:alternera_proxy, :repo, :query],
      &__MODULE__.report_statistics_read/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  def report_statistics_read(_event, _measurements, %{query: query}, test_pid) do
    if is_binary(query) and String.contains?(query, "avg(") do
      send(test_pid, {:statistics_read, self(), Process.get(:"$callers", [])})
    end
  end

  # How long a `render_async/2` waits for a read the view started: each is a
  # real query, and the 500 ms default ran out on a loaded CI runner and in
  # a full local suite (the filter test, after a stats tick). A slow read
  # still fails the test, at 5 s; nothing here measures its speed.
  @read_wait 5_000

  # The first page is read in a task and the figures' read starts only once it
  # has landed, so a fresh mount has two reads to wait for, one after the
  # other. `render_async/2` waits for the tasks running when it is called.
  defp await_reads(view) do
    render_async(view, @read_wait)
    render_async(view, @read_wait)
  end

  # How many times this view read the figures since this was last asked,
  # once every read it started has landed.
  defp statistics_reads(view) do
    await_reads(view)
    count_statistics_reads(view.pid, 0)
  end

  defp count_statistics_reads(view_pid, count) do
    receive do
      {:statistics_read, reader, callers} ->
        mine? = reader == view_pid or view_pid in callers
        count_statistics_reads(view_pid, if(mine?, do: count + 1, else: count))
    after
      0 -> count
    end
  end

  # From here on, a read this test's view starts stops just before its task
  # returns, announces itself and waits to be released.
  defp hold_statistics_reads do
    handler = {__MODULE__, :hold, make_ref()}

    :telemetry.attach(
      handler,
      [:alternera_proxy, :repo, :query],
      &__MODULE__.hold_statistics_read/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    handler
  end

  def hold_statistics_read(_event, _measurements, %{query: query}, test_pid) do
    if is_binary(query) and String.contains?(query, "avg(") and
         test_pid in Process.get(:"$callers", []) do
      send(test_pid, {:statistics_held, self()})

      receive do
        :release -> :ok
      after
        5_000 -> :ok
      end
    end
  end

  # Lets a held read go and waits until its task is gone, by which time its
  # result is in the view's mailbox.
  defp release(task) do
    ref = Process.monitor(task)
    send(task, :release)
    assert_receive {:DOWN, ^ref, :process, ^task, _reason}, 1_000
  end

  # Mounts the monitor and lets the first read land.
  defp open_monitor(conn, path \\ "/monitor") do
    {:ok, view, _html} = live(conn, path)
    await_reads(view)
    view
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
    test "the cards show the figures for the listed exchanges", %{conn: conn, tenant: tenant} do
      seed(tenant)

      view = open_monitor(conn)

      assert card_value?(view, "requests", "4")
      assert has_element?(view, "#http-stat-requests", "Requests")
      assert has_element?(view, "#http-stat-requests", "in the selected range")

      assert card_value?(view, "errors", "50.0%")
      assert has_element?(view, "#http-stat-errors .text-amber-600")
      assert has_element?(view, "#http-stat-errors", "2 5xx or terminated early")

      assert card_value?(view, "avg-response", "2.0 ms")
      assert has_element?(view, "#http-stat-avg-response", "Avg response")
      assert has_element?(view, "#http-stat-avg-response", "time to complete")

      assert card_value?(view, "data", "1.0 KB")
      assert has_element?(view, "#http-stat-data", "Data transferred")
      assert has_element?(view, "#http-stat-data", "request + response bodies")

      refute has_element?(view, @loading)

      # The cards the panel had before it was about traffic.
      refute has_element?(view, "#http-stat-recording")
      refute has_element?(view, "#http-stat-connections")
      refute has_element?(view, "#http-stat-live-updates")
      refute has_element?(view, "#http-stat-live-list")
    end

    test "a tenant without traffic reads zero, not an error", %{conn: conn} do
      view = open_monitor(conn)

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

      view = open_monitor(conn)

      assert card_value?(view, "requests", "4")
      assert card_value?(view, "errors", "50.0%")
      assert card_value?(view, "data", "1.0 KB")
    end

    test "a filter narrows the figures with the list", %{conn: conn, tenant: tenant} do
      seed(tenant)

      view = open_monitor(conn)
      assert card_value?(view, "requests", "4")

      view
      |> form("#filter-form", %{"filters" => %{"url" => "orders"}})
      |> render_change()

      # The 200 and the 404: nothing failed, 1.5ms on average, 524 bytes.
      assert_eventually(fn ->
        render_async(view, @read_wait)
        assert card_value?(view, "requests", "2")
      end)

      assert card_value?(view, "errors", "0%")
      refute has_element?(view, "#http-stat-errors .text-amber-600")
      assert has_element?(view, "#http-stat-errors", "0 5xx or terminated early")
      assert card_value?(view, "avg-response", "1.5 ms")
      assert card_value?(view, "data", "524 B")
    end

    test "a filter in the URL applies to the figures on mount", %{conn: conn, tenant: tenant} do
      seed(tenant)

      view = open_monitor(conn, "/monitor?url=billing")

      assert card_value?(view, "requests", "2")
      assert card_value?(view, "errors", "100.0%")
      assert card_value?(view, "avg-response", "3.0 ms")
    end

    test "a list reload reads them again", %{conn: conn, tenant: tenant} do
      seed(tenant)

      view = open_monitor(conn)
      assert card_value?(view, "requests", "4")

      create_http_exchange(tenant, %{status_code: 500})

      view |> element("button[phx-click='refresh']") |> render_click()

      assert_eventually(fn ->
        render_async(view, @read_wait)
        assert card_value?(view, "requests", "5")
      end)

      assert card_value?(view, "errors", "60.0%")
    end
  end

  describe "a read in flight" do
    test "does not hold the list back, and the cards read a dash until it lands", %{
      conn: conn,
      tenant: tenant
    } do
      seed(tenant)
      record = create_http_exchange(tenant, %{url: "https://orders.example.test/v3"})

      hold_statistics_reads()

      {:ok, view, _html} = live(conn, "/monitor")
      # Not render_async/2: it would wait for the held statistics read too.
      # The figures are read once the first page has landed.
      assert_receive {:statistics_held, task}, 5_000

      # The list is there; the figures are not, and say so rather than zero.
      assert has_element?(view, "[data-row-id='#{record.id}']")
      assert card_value?(view, "requests", "-")
      assert card_value?(view, "errors", "-")
      assert card_value?(view, "avg-response", "-")
      assert card_value?(view, "data", "-")
      assert has_element?(view, @loading)

      release(task)
      render_async(view, @read_wait)

      assert card_value?(view, "requests", "5")
      refute has_element?(view, @loading)
    end

    test "keeps the previous figures on the cards, dimmed", %{conn: conn, tenant: tenant} do
      seed(tenant)

      view = open_monitor(conn)
      assert card_value?(view, "requests", "4")

      create_http_exchange(tenant, %{status_code: 500})
      hold_statistics_reads()

      send_stats_tick(view, later_ms())
      assert_receive {:statistics_held, task}, 1_000

      assert card_value?(view, "requests", "4")
      assert has_element?(view, @loading)
      assert has_element?(view, "#http-tab .opacity-60 #http-stat-requests")

      release(task)
      render_async(view, @read_wait)

      assert card_value?(view, "requests", "5")
      refute has_element?(view, @loading)
    end

    test "is not joined by a second one from the tick", %{conn: conn, tenant: tenant} do
      seed(tenant)

      view = open_monitor(conn)
      assert statistics_reads(view) == 1

      hold_statistics_reads()

      send_stats_tick(view, later_ms())
      assert_receive {:statistics_held, task}, 1_000

      # Due by the clock, were it not for the read already on its way.
      send_stats_tick(view, later_ms() + 60_000)

      release(task)

      # A second read would be held too, unreleased, and this would time out
      # waiting for it.
      assert statistics_reads(view) == 1
    end

    test "that was superseded does not overwrite the newer figures", %{
      conn: conn,
      tenant: tenant
    } do
      seed(tenant)

      view = open_monitor(conn)
      assert card_value?(view, "requests", "4")

      hold_statistics_reads()

      # The first read is over everything, the second over the filter that
      # replaced it.
      send_stats_tick(view, later_ms())
      assert_receive {:statistics_held, unfiltered}, 1_000

      view
      |> form("#filter-form", %{"filters" => %{"url" => "orders"}})
      |> render_change()

      assert_receive {:statistics_held, filtered}, 1_000

      release(filtered)
      render_async(view, @read_wait)
      assert card_value?(view, "requests", "2")

      # The older read lands last and changes nothing.
      release(unfiltered)
      render(view)

      assert card_value?(view, "requests", "2")
      refute has_element?(view, @loading)
    end

    test "from before a collapsed list load does not stand in for the read on reopening", %{
      conn: conn,
      tenant: tenant
    } do
      seed(tenant)

      view = open_monitor(conn)
      assert statistics_reads(view) == 1

      handler = hold_statistics_reads()

      send_stats_tick(view, later_ms())
      assert_receive {:statistics_held, task}, 1_000

      view |> element(@toggle_panel) |> render_click()
      assert_eventually(fn -> refute has_element?(view, "#http-stat-requests") end)

      # Recorded, then loaded with the list while collapsed: the read in
      # flight predates it.
      create_http_exchange(tenant, %{status_code: 500})
      view |> element("button[phx-click='refresh']") |> render_click()
      render(view)

      :telemetry.detach(handler)
      release(task)
      render(view)

      # Whatever it brought, the list has been loaded since: opening the
      # panel reads again.
      view |> element(@toggle_panel) |> render_click()

      assert_eventually(fn ->
        render_async(view, @read_wait)
        assert card_value?(view, "requests", "5")
      end)
    end
  end

  describe "a read that fails" do
    # A failing aggregate or a crashing task cannot be provoked through the
    # mounted monitor, so the callback the result lands in is called with one.
    setup do
      raise_module_level(HttpTab, :error)

      started_at = System.monotonic_time(:millisecond) - 40

      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          tenant_id: "tenant-under-test",
          http_stats: %{requests: 4, errors: 2, avg_response_us: 2_000.0, bytes: 1_024},
          http_stats_cap_limit: 1_000_000,
          http_stats_loading: true,
          http_stats_started_at: started_at,
          http_stats_read_at: started_at - 60_000,
          http_stats_read_ms: 3
        }
      }

      {:ok, socket: socket, started_at: started_at}
    end

    test "with an error leaves no figures, is logged and is timed", %{socket: socket} do
      {result, log} =
        with_log(fn ->
          HttpTab.handle_async(:http_stats, {:ok, {{:error, :query_failed}, 123_456, 7}}, socket)
        end)

      assert {:noreply, socket} = result
      assert log =~ "Failed to load statistics for tenant tenant-under-test"
      assert log =~ "query_failed"

      assert socket.assigns.http_stats == nil
      assert socket.assigns.http_stats_cap_limit == nil
      assert socket.assigns.http_stats_loading == false
      assert socket.assigns.http_stats_read_at == 123_456
      assert socket.assigns.http_stats_read_ms == 7
    end

    test "by crashing leaves no figures, is logged and is timed", %{
      socket: socket,
      started_at: started_at
    } do
      {result, log} =
        with_log(fn -> HttpTab.handle_async(:http_stats, {:exit, :killed}, socket) end)

      assert {:noreply, socket} = result
      assert log =~ "Statistics read crashed for tenant tenant-under-test"
      assert log =~ "killed"

      assert socket.assigns.http_stats == nil
      assert socket.assigns.http_stats_cap_limit == nil
      assert socket.assigns.http_stats_loading == false
      assert socket.assigns.http_stats_read_at >= started_at + 40
      assert socket.assigns.http_stats_read_ms >= 40
    end

    test "after it was dropped is ignored, whatever it says", %{socket: socket} do
      dropped = Phoenix.Component.assign(socket, :http_stats_loading, false)

      {result, log} =
        with_log(fn -> HttpTab.handle_async(:http_stats, {:exit, :killed}, dropped) end)

      assert result == {:noreply, dropped}
      # The capture is node-wide: another test's HttpTab log can land in it,
      # so only this socket's tenant is refuted.
      refute log =~ "tenant-under-test"
    end

    test "shows as a dash on every card", %{conn: conn, tenant: tenant} do
      seed(tenant)

      view = open_monitor(conn)
      assert card_value?(view, "requests", "4")

      # `stats_update` merges whatever it is sent, which puts the tab in the
      # state a failed read leaves: no figures.
      send_stats_update(view, %{http_stats: nil, http_stats_cap_limit: nil})

      assert card_value?(view, "requests", "-")
      assert card_value?(view, "errors", "-")
      assert card_value?(view, "avg-response", "-")
      assert card_value?(view, "data", "-")
    end
  end

  describe "live exchanges" do
    test "a recorded exchange that streams in does not move the cards", %{
      conn: conn,
      tenant: tenant
    } do
      seed(tenant)

      view = open_monitor(conn)

      assert card_value?(view, "requests", "4")
      assert statistics_reads(view) == 1

      # Recorded and broadcast, as the recorder does it.
      record = create_http_exchange(tenant, %{status_code: 500, response_body_size: 1_024})
      push_live(view, :http_exchanges, [{:new_exchange, broadcast_shape(record)}])

      # In the list, not in the figures.
      assert has_element?(view, "[data-row-id='#{record.id}']")
      assert statistics_reads(view) == 0
      assert card_value?(view, "requests", "4")
      assert card_value?(view, "errors", "50.0%")
      assert card_value?(view, "data", "1.0 KB")
    end
  end

  describe "the stats tick" do
    test "shortly after a read, reads nothing", %{conn: conn, tenant: tenant} do
      seed(tenant)

      view = open_monitor(conn)

      assert card_value?(view, "requests", "4")
      assert statistics_reads(view) == 1

      create_http_exchange(tenant, %{status_code: 500})

      send_stats_tick(view, now_ms())
      send_stats_tick(view, now_ms() + 29_000)

      assert statistics_reads(view) == 0
      assert card_value?(view, "requests", "4")
    end

    test "30s after the last read, reads the figures and only the figures", %{
      conn: conn,
      tenant: tenant
    } do
      seed(tenant)

      view = open_monitor(conn)

      assert card_value?(view, "requests", "4")
      assert statistics_reads(view) == 1

      # Recorded, not broadcast: only a database read can show it.
      record = create_http_exchange(tenant, %{status_code: 500})

      send_stats_tick(view, later_ms())

      assert statistics_reads(view) == 1
      assert card_value?(view, "requests", "5")
      assert card_value?(view, "errors", "60.0%")

      # A list reload would have brought the row in.
      refute has_element?(view, "[data-row-id='#{record.id}']")
      refute has_element?(view, "#http-tab[data-loading]")

      # That read is the new starting point: a tick that was due before it
      # is not due after it.
      send_stats_tick(view, now_ms())
      assert statistics_reads(view) == 0
    end

    test "follows the filter in force", %{conn: conn, tenant: tenant} do
      seed(tenant)

      view = open_monitor(conn, "/monitor?url=orders")
      assert card_value?(view, "requests", "2")

      create_http_exchange(tenant, %{url: "https://orders.example.test/v2"})
      create_http_exchange(tenant, %{url: "https://billing.example.test/v2"})

      send_stats_tick(view, later_ms())
      render_async(view, @read_wait)

      assert card_value?(view, "requests", "3")
    end

    test "reads nothing while the panel is collapsed", %{conn: conn, tenant: tenant} do
      seed(tenant)

      view = open_monitor(conn, "/monitor?monitor_tab=http&stats_collapsed=true")

      send_stats_tick(view, later_ms())

      assert statistics_reads(view) == 0
    end

    test "reads nothing while paused", %{conn: conn, tenant: tenant} do
      seed(tenant)

      paused_at = DateTime.to_unix(DateTime.utc_now(), :millisecond)

      view = open_monitor(conn, "/monitor?monitor_tab=http&paused_at=#{paused_at}")

      assert card_value?(view, "requests", "4")
      assert statistics_reads(view) == 1

      send_stats_tick(view, later_ms())

      assert statistics_reads(view) == 0
      assert card_value?(view, "requests", "4")
    end
  end

  describe "a page change" do
    # Twenty rows to a page, so 22 exchanges make a second one.
    setup %{tenant: tenant} do
      for n <- 1..22 do
        create_http_exchange(tenant, %{url: "https://orders.example.test/#{n}"})
      end

      :ok
    end

    defp go_to_page(view, page) do
      view
      |> element("#http-tab button[phx-click='http_page_change'][phx-value-page='#{page}']")
      |> render_click()

      render(view)
    end

    test "keeps the figures and reads nothing", %{conn: conn, tenant: tenant} do
      view = open_monitor(conn)

      assert card_value?(view, "requests", "22")
      assert statistics_reads(view) == 1

      # Recorded since the read: a read on the page turn would count it.
      create_http_exchange(tenant, %{status_code: 500})

      go_to_page(view, 2)

      assert has_element?(view, "#http-tab", "Page 2")
      assert statistics_reads(view) == 0
      assert card_value?(view, "requests", "22")
      assert card_value?(view, "errors", "0%")

      go_to_page(view, 1)

      assert statistics_reads(view) == 0
      assert card_value?(view, "requests", "22")
    end

    test "the Go to Page 1 banner is a page change too", %{conn: conn, tenant: tenant} do
      view = open_monitor(conn)
      assert statistics_reads(view) == 1

      go_to_page(view, 2)

      # A live row while off page 1 raises the banner.
      record = create_http_exchange(tenant, %{url: "https://orders.example.test/new"})
      push_live(view, :http_exchanges, [{:new_exchange, broadcast_shape(record)}])

      view |> element("#http-tab button", "Go to Page 1") |> render_click()
      render(view)

      assert has_element?(view, "[data-row-id='#{record.id}']")
      assert statistics_reads(view) == 0
      assert card_value?(view, "requests", "22")
    end

    test "a filter change afterwards still reads", %{conn: conn, tenant: tenant} do
      view = open_monitor(conn)
      assert statistics_reads(view) == 1

      create_http_exchange(tenant, %{url: "https://billing.example.test/1"})

      go_to_page(view, 2)
      assert statistics_reads(view) == 0

      view
      |> form("#filter-form", %{"filters" => %{"url" => "orders"}})
      |> render_change()

      assert_eventually(fn -> assert statistics_reads(view) == 1 end)
      assert card_value?(view, "requests", "22")
    end

    test "does not turn a collapsed panel's figures stale", %{conn: conn} do
      view = open_monitor(conn)

      assert card_value?(view, "requests", "22")
      assert statistics_reads(view) == 1

      view |> element(@toggle_panel) |> render_click()
      assert_eventually(fn -> refute has_element?(view, "#http-stat-requests") end)

      go_to_page(view, 2)

      # Nothing about the figures changed, so opening the panel reads nothing.
      view |> element(@toggle_panel) |> render_click()
      assert_eventually(fn -> assert card_value?(view, "requests", "22") end)

      assert statistics_reads(view) == 0
    end

    test "reads when the last read failed", %{conn: conn} do
      view = open_monitor(conn)

      assert card_value?(view, "requests", "22")
      assert statistics_reads(view) == 1

      # The state a failed read leaves, put there through `stats_update`,
      # which merges whatever it is sent.
      send_stats_update(view, %{http_stats: nil})
      assert card_value?(view, "requests", "-")

      go_to_page(view, 2)

      assert statistics_reads(view) == 1
      assert card_value?(view, "requests", "22")
    end

    test "reads when the figures were never read", %{conn: conn} do
      view = open_monitor(conn)
      assert statistics_reads(view) == 1

      # Same route, for a tab that has no read on record.
      send_stats_update(view, %{http_stats_read_at: nil, http_stats_read_ms: nil})

      go_to_page(view, 2)

      assert statistics_reads(view) == 1
      assert card_value?(view, "requests", "22")
    end

    test "starts no second read beside one in flight", %{conn: conn} do
      hold_statistics_reads()

      {:ok, view, _html} = live(conn, "/monitor")
      # Not await_reads/1: it would wait for the held statistics read too.
      # The figures are read once the first page has landed.
      assert_receive {:statistics_held, task}, 5_000

      # Nothing read yet, which alone would make the page turn read.
      go_to_page(view, 2)

      release(task)

      assert statistics_reads(view) == 1
      assert card_value?(view, "requests", "22")
    end
  end

  describe "a collapsed panel" do
    test "reads nothing until it is opened", %{conn: conn, tenant: tenant} do
      seed(tenant)

      view = open_monitor(conn, "/monitor?monitor_tab=http&stats_collapsed=true")

      refute has_element?(view, "#http-stat-requests")

      # A reload while collapsed does not read them either.
      view |> element("button[phx-click='refresh']") |> render_click()
      render(view)

      assert statistics_reads(view) == 0

      view |> element(@toggle_panel) |> render_click()

      assert_eventually(fn ->
        render_async(view, @read_wait)
        assert card_value?(view, "requests", "4")
      end)

      assert card_value?(view, "errors", "50.0%")
      assert card_value?(view, "avg-response", "2.0 ms")
      assert card_value?(view, "data", "1.0 KB")

      # Read once, by opening the panel: this is also what shows the count
      # above would have seen a read, had there been one.
      assert statistics_reads(view) == 1
    end

    test "collapsing and reopening without a reload reads nothing again", %{
      conn: conn,
      tenant: tenant
    } do
      seed(tenant)

      view = open_monitor(conn)

      assert card_value?(view, "requests", "4")
      assert statistics_reads(view) == 1

      view |> element(@toggle_panel) |> render_click()
      assert_eventually(fn -> refute has_element?(view, "#http-stat-requests") end)

      view |> element(@toggle_panel) |> render_click()
      assert_eventually(fn -> assert card_value?(view, "requests", "4") end)

      assert statistics_reads(view) == 0
    end
  end

  describe "alerts" do
    test "still follow the parent's stats update, which reads no figures", %{conn: conn} do
      view = open_monitor(conn)
      assert statistics_reads(view) == 1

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

      assert statistics_reads(view) == 0
    end
  end
end

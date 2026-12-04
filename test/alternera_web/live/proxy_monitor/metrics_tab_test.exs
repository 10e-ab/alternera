defmodule AlterneraWeb.ProxyMonitor.MetricsTabTest do
  @moduledoc """
  Tests for MetricsTab LiveComponent in ProxyMonitor: the tab, its tiles and
  the live timeline. The timeline formatting, the node filter and the
  per-section cards are in `AlterneraWeb.ProxyMonitor.MetricsTabSectionsTest`;
  the two halves run side by side, sharing `AlterneraWeb.MetricsTabHelpers`.

  Feature 033 (T025) extends this file to cover what the rebuild is actually
  about, none of which was covered before:

    * tiles rendered from a seeded aggregate, including the real
      `latency_p50`/`latency_p99` the tab used to hardcode to 0;
    * a source badge on every section, so a multi-instance installation can
      tell snapshot-backed numbers from this node's live reads (FR-016a);
    * per-section empty states that distinguish "no data yet" from a measured
      zero, and never label a populated section as empty (FR-016);
    * `pool_stats_update` handling, including the `:no_update` path that must
      keep the last known aggregate instead of blanking it.
  """
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import AlterneraWeb.MetricsTabHelpers

  alias Alternera.Telemetry.PerformanceMetrics
  alias AlterneraWeb.ProxyMonitor.MetricsTab

  setup :setup_metrics_tab

  # ── existing coverage ─────────────────────────────────────────────────

  describe "metrics tab rendering" do
    test "renders metrics tab button in monitor", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor")
      render_async(view, 5_000)

      # Use specific selector for tab button
      assert has_element?(view, "[data-tab-item][phx-value-tab='metrics']")
    end

    test "switches to metrics tab when clicked", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor")
      render_async(view, 5_000)

      view
      |> element("[data-tab-item][phx-value-tab='metrics']")
      |> render_click()

      assert has_element?(view, "#metrics-tab")
    end

    test "can access metrics tab via URL param", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")
      render_async(view, 5_000)

      assert has_element?(view, "#metrics-tab")
    end
  end

  describe "metrics data display" do
    test "renders the HTTP/2 Connection Acquire tile beside HTTP/1.1 Pool Checkout", %{
      conn: conn,
      tenant: tenant
    } do
      seed_tenant_snapshot(tenant.id, populated_snapshot_attrs())

      html = render(mount_metrics_tab(conn))

      assert html =~ "HTTP/1.1 Pool Checkout"
      assert html =~ "HTTP/2 Connection Acquire"
    end

    test "displays pool statistics overview", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")
      render_async(view, 5_000)

      html = render(view)
      # Check for pool statistics section
      assert html =~ "Pool Statistics"
      assert html =~ "Total Pools"
      assert html =~ "Tenant Hosts"
    end

    test "displays current pool configuration", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")
      render_async(view, 5_000)

      html = render(view)
      # Check for pool configuration section
      assert html =~ "Current Pool Configuration"
      assert html =~ "HTTP/1.1 Settings"
      assert html =~ "HTTP/2 Settings"
    end

    test "displays HTTP/1.1 pool settings", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")
      render_async(view, 5_000)

      html = render(view)
      # Check for HTTP/1.1 settings
      assert html =~ "Pool Size"
      assert html =~ "Pool Timeout"
      assert html =~ "Idle Timeout"
    end

    test "displays HTTP/2 connection settings", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")
      render_async(view, 5_000)

      html = render(view)
      # Check for HTTP/2 settings (the legacy pool's queue/retry rows are gone)
      assert html =~ "Max Connections"
      assert html =~ "Busy Threshold"
      assert html =~ "Fallback to HTTP/1.1"
      refute html =~ "Queue Timeout"
    end

    test "displays pools by host section", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")
      render_async(view, 5_000)

      html = render(view)
      # Check for pools by host section
      assert html =~ "Pools by Host"
      # Empty state when no pools exist
      assert html =~ "No pools" or html =~ "Host"
    end
  end

  describe "metrics refresh" do
    test "has manual refresh button", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")
      render_async(view, 5_000)

      # Check for refresh button with phx-click="refresh_metrics"
      assert has_element?(view, "button[phx-click='refresh_metrics']")
    end

    test "refresh button updates metrics", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")
      render_async(view, 5_000)

      # Click refresh button
      view
      |> element("button[phx-click='refresh_metrics']")
      |> render_click()

      # Metrics should still be visible (not testing actual values)
      assert has_element?(view, "#metrics-tab")
    end
  end

  describe "fetch_metrics/0" do
    test "returns pool stats from PerformanceMetrics" do
      # Enable metrics if not already enabled
      PerformanceMetrics.enable()

      metrics = PerformanceMetrics.pool_stats()

      assert is_map(metrics)
      assert Map.has_key?(metrics, :database) or Map.has_key?(metrics, :outbound)
    end
  end

  # ── T025: tiles from a seeded aggregate ───────────────────────────────

  describe "tiles rendered from a seeded aggregate" do
    test "renders the measured p50 and p99, not the old hardcoded zeros", %{
      conn: conn,
      tenant: tenant
    } do
      seed_tenant_snapshot(tenant.id, populated_snapshot_attrs())

      html = render(mount_metrics_tab(conn))

      # Avg / P50 / P95 / P99 / Max are five DIFFERENT measured values.
      assert html =~ "350 ms"
      assert html =~ "120 ms"
      assert html =~ "900 ms"
      assert html =~ "1.50 s"
      assert html =~ "2.00 s"
    end

    test "renders traffic counters and the outcome split", %{conn: conn, tenant: tenant} do
      seed_tenant_snapshot(tenant.id, populated_snapshot_attrs())

      html = render(mount_metrics_tab(conn))

      assert html =~ "Traffic"
      assert html =~ "987"
      assert html =~ "900"
      assert html =~ "Peak Requests/sec"
    end

    test "renders '–' for a percentile the metric genuinely lacks", %{conn: conn, tenant: tenant} do
      seed_tenant_snapshot(tenant.id, populated_snapshot_attrs())

      html = render(mount_metrics_tab(conn))

      # The pool-checkout and handshake groups have no P99 sample; the tab
      # must say so rather than print a fabricated 0.
      assert html =~ "–"
    end

    test "renders installation-global front-door and recording numbers", %{
      conn: conn,
      tenant: tenant
    } do
      seed_tenant_snapshot(tenant.id, populated_snapshot_attrs())

      seed_system_snapshot(%{
        secure_handshakes: 17,
        secure_refusals: 3,
        reverse_accepts: 5,
        exchange_depth_min: 0,
        exchange_depth_avg: 2.0,
        exchange_depth_max: 11,
        recording_errors: 0
      })

      html = render(mount_metrics_tab(conn))

      assert html =~ "Front Doors"
      assert html =~ "Recording Pipeline"
      assert html =~ "17"
      assert html =~ "11"
      assert html =~ "node-a@127.0.0.1"
    end

    test "a pool that shed checkouts is not badged as an idle window", %{
      conn: conn,
      tenant: tenant
    } do
      # The database box lives inside the Recording Pipeline section, whose
      # state only counted buffer errors and depth. A pool timing out
      # checkouts while the buffers happen to be empty was badged "no activity
      # in this window" — the one window where something definitely happened.
      seed_tenant_snapshot(tenant.id, populated_snapshot_attrs())

      system = %{
        PerformanceMetrics.empty_system_metrics()
        | db_traffic_queue_timeouts: 4,
          db_traffic_pool_queue_max: 19,
          snapshot_count: 1
      }

      assert %{recording: :data} = MetricsTab.section_states(%{}, system)

      seed_system_snapshot(%{
        recording_errors: 0,
        exchange_depth_max: 0,
        db_traffic_queue_timeouts: 4,
        db_traffic_pool_queue_max: 19
      })

      html = render(mount_metrics_tab(conn))

      assert html =~ "DB Queue Timeouts (traffic)"
      assert html =~ "Traffic pool backlog (max)"
    end

    test "the mixed front-door cards tag every row with the population it describes", %{
      conn: conn,
      tenant: tenant
    } do
      # The Reverse Proxy and Admission cards draw from BOTH snapshot tables.
      # Scope used to live only in hand-written label prefixes and the
      # section's prose, and drifted behind the data twice; `stat_row`'s
      # required `scope` attr plus these chips are what stop it happening
      # again. The Secure Ingress card is uniform-installation but sits
      # BESIDE the chipped cards, where an unchipped row read as ambiguous —
      # so it is chipped too. Uniform cards in single-scope sections stay
      # chip-free.
      seed_tenant_snapshot(
        tenant.id,
        populated_snapshot_attrs(%{
          reverse_handshakes: 4,
          reverse_handshake_avg: 5_000.0,
          front_door_refusals: 2,
          tenant_quota_rejections: 1
        })
      )

      seed_system_snapshot(%{reverse_accepts: 9, reverse_handshake_refusals: 1})

      html = render(mount_metrics_tab(conn))

      # Four rows per mixed card plus the seven Secure Ingress rows.
      # Counting the data attribute, not the prose: the chip's wording is
      # copy, its scope is structure.
      assert count_matches(html, ~s(data-scope="tenant")) == 3
      assert count_matches(html, ~s(data-scope="installation")) == 12

      # The chips replaced the prefixes — a label must not restate the scope.
      refute html =~ "This tenant's"
    end

    test "uniform cards carry no scope chips", %{conn: conn, tenant: tenant} do
      seed_tenant_snapshot(tenant.id, populated_snapshot_attrs())
      seed_system_snapshot(%{secure_handshakes: 3})

      html = render(mount_metrics_tab(conn))

      # Every chip in the tab belongs to the Front Doors section (the two
      # mixed cards plus Secure Ingress, which sits beside them). Chipping
      # rows in single-scope sections is noise the section heading covers.
      assert count_matches(html, "data-scope=") == 15
    end
  end

  defp count_matches(html, needle) do
    html |> String.split(needle) |> length() |> Kernel.-(1)
  end

  # ── T025: source badges (FR-016a) ─────────────────────────────────────

  describe "source badges" do
    test "every aggregated section says it is snapshot-backed", %{conn: conn, tenant: tenant} do
      seed_tenant_snapshot(tenant.id, populated_snapshot_attrs())
      seed_system_snapshot(%{secure_handshakes: 1})

      view = mount_metrics_tab(conn)

      for section <- ~w(traffic speed pipelines front-doors outbound websocket recording) do
        assert has_element?(view, "#metrics-section-#{section} [data-source='aggregated']"),
               "expected an 'aggregated' source badge in the #{section} section"
      end
    end

    test "node-local sections are badged as this instance only", %{conn: conn} do
      view = mount_metrics_tab(conn)

      assert has_element?(view, "[data-source='live']")

      html = render(view)
      assert html =~ "aggregated"

      # The badge NAMES the node rather than saying the anonymous "this
      # instance". Behind a load balancer a sticky cookie picks the backend,
      # silently and differently per browser session, so a badge that will not
      # say which one cannot be acted on.
      assert html =~ "#{Node.self()}, live"
    end
  end

  # ── T025: per-section empty states (FR-016) ───────────────────────────

  describe "per-section empty states" do
    test "with no snapshots at all a section says 'No data yet' and shows no tiles", %{
      conn: conn
    } do
      html = render(mount_metrics_tab(conn))

      assert html =~ "No data yet"
      refute html =~ "Total Requests"
      refute html =~ "Peak Requests/sec"
    end

    test "a measured zero renders tiles, not the no-data state", %{conn: conn, tenant: tenant} do
      # A minute WAS recorded; every counter in it is genuinely zero.
      seed_tenant_snapshot(tenant.id, %{total_requests: 0, latency_samples: 0})

      html = render(mount_metrics_tab(conn))

      assert html =~ "no activity in this window"
      assert html =~ "Total Requests"
    end

    test "a populated section is never labelled empty", %{conn: conn, tenant: tenant} do
      seed_tenant_snapshot(tenant.id, populated_snapshot_attrs())

      view = mount_metrics_tab(conn)

      # The defect this replaces: "No data yet" beside measured values in the
      # very same section.
      traffic = element(view, "#metrics-section-traffic") |> render()
      assert traffic =~ "987"
      refute traffic =~ "No data yet"
      refute traffic =~ "no activity in this window"
    end
  end

  # ── T025: pool_stats_update broadcast handling ────────────────────────

  describe "pool_stats_update" do
    test "updates the live pool table and this node's live slice", %{conn: conn, tenant: tenant} do
      seed_tenant_snapshot(tenant.id, populated_snapshot_attrs())
      seed_system_snapshot(%{secure_handshakes: 1})

      view = mount_metrics_tab(conn)
      html = send_pool_stats_update(view, broadcast_payload(tenant.id, :no_update))

      assert html =~ "pool-host.example"
      # The card labels itself with the node from the BROADCAST PAYLOAD, not
      # with `Node.self()` — it renders that payload, so the payload's writer is
      # what it is honestly reporting.
      assert html =~ "live-node@127.0.0.1"
    end

    # The tick is sampled, folded and batched before it reaches the tab, so on
    # a loaded node it can land after a Refresh that read newer pools.
    test "a tick sampled before a Refresh does not put its older pools back", %{
      conn: conn,
      tenant: tenant
    } do
      view = mount_metrics_tab(conn)
      sampled_before = System.monotonic_time()

      view |> element("button[phx-click='refresh_metrics']") |> render_click()

      payload = Map.put(broadcast_payload(tenant.id, :no_update), :sampled_at, sampled_before)
      refute send_pool_stats_update(view, payload) =~ "pool-host.example"

      payload = Map.put(payload, :sampled_at, System.monotonic_time())
      assert send_pool_stats_update(view, payload) =~ "pool-host.example"
    end

    test ":no_update keeps the last known aggregate instead of blanking it", %{
      conn: conn,
      tenant: tenant
    } do
      seed_tenant_snapshot(tenant.id, populated_snapshot_attrs())

      view = mount_metrics_tab(conn)
      assert render(view) =~ "987"

      html = send_pool_stats_update(view, broadcast_payload(tenant.id, :no_update))

      assert html =~ "987"
      assert html =~ "350 ms"
    end

    test "a data-carrying broadcast does not collapse the range aggregate", %{
      conn: conn,
      tenant: tenant
    } do
      seed_tenant_snapshot(tenant.id, populated_snapshot_attrs())

      view = mount_metrics_tab(conn)

      # The live window covers the CURRENT MINUTE only; it must never replace
      # the tiles for the selected range.
      current_window =
        Map.merge(PerformanceMetrics.empty_aggregated_metrics(), %{
          total_requests: 3,
          snapshot_count: 1,
          interval_seconds: 60
        })

      html = send_pool_stats_update(view, broadcast_payload(tenant.id, current_window))

      assert html =~ "987"
    end

    test "renders the bytes held for pipeline bodies beside the stream budget", %{
      conn: conn,
      tenant: tenant
    } do
      view = mount_metrics_tab(conn)
      assert has_element?(view, "#held-bytes-budget", "Held for pipeline bodies")

      payload =
        Map.put(broadcast_payload(tenant.id, :no_update), :held_bytes_budget, %{
          limit_bytes: 268_435_456,
          held_bytes: 1_048_576,
          claims: 3
        })

      send_pool_stats_update(view, payload)

      assert has_element?(view, "#held-bytes-budget-held", "1.0 MB / 256.0 MB")
      assert has_element?(view, "#held-bytes-budget-claims", "3")
    end

    test "the held-bytes card shows the waiting line and the refusals by reason", %{
      conn: conn,
      tenant: tenant
    } do
      view = mount_metrics_tab(conn)

      payload =
        Map.put(broadcast_payload(tenant.id, :no_update), :held_bytes_budget, %{
          limit_bytes: 268_435_456,
          held_bytes: 1_048_576,
          claims: 3,
          waiting: 2,
          waited: 4,
          wait_ms_total: 6_000,
          wait_ms_max: 9_800,
          timed_out: 3,
          line_full: 1,
          refused: 0
        })

      send_pool_stats_update(view, payload)

      assert has_element?(view, "#held-bytes-budget-waiting", "2")
      assert has_element?(view, "#held-bytes-budget-waited", "avg 1.5 s, max 9.8 s")
      assert has_element?(view, "#held-bytes-budget-refused", "3 timed out, 1 line full")
    end

    test "the held-bytes budget reads off when its limit is 0", %{conn: conn, tenant: tenant} do
      view = mount_metrics_tab(conn)

      payload =
        Map.put(broadcast_payload(tenant.id, :no_update), :held_bytes_budget, %{
          limit_bytes: 0,
          held_bytes: 0,
          claims: 0
        })

      send_pool_stats_update(view, payload)

      assert has_element?(view, "#held-bytes-budget-held", "off")
      assert has_element?(view, "#held-bytes-budget-claims", "0")
    end
  end

  # ── live provisional timeline append ──────────────────────────────────
  #
  # Every 5s broadcast re-pushes the current minute as a provisional bucket,
  # so the chart's last point grows in real time instead of holding the value
  # it had when the timeline last loaded.

  describe "provisional timeline append" do
    test "a data-carrying broadcast appends a provisional bucket for the current minute", %{
      conn: conn,
      tenant: tenant
    } do
      view = mount_metrics_tab(conn)
      render_async(view)

      current_window =
        Map.merge(PerformanceMetrics.empty_aggregated_metrics(), %{
          total_requests: 3,
          snapshot_count: 1,
          latency_avg: 111_000.0,
          latency_p95: 222_000.0,
          latency_max: 333_000.0,
          latency_samples: 3
        })

      send_pool_stats_update(view, broadcast_payload(tenant.id, current_window))

      # Default graph is response_time.
      assert_push_event(view, "timeline:append", %{graph_type: "response_time", bucket: bucket})
      assert bucket.provisional == true
      assert bucket.avg == 111_000.0
      assert bucket.p95 == 222_000.0
      assert bucket.max == 333_000.0

      # Bucketed on the current minute's start.
      assert {:ok, t, 0} = DateTime.from_iso8601(bucket.t)
      assert t.second == 0
    end

    test ":no_update leaves the timeline alone", %{conn: conn, tenant: tenant} do
      view = mount_metrics_tab(conn)
      render_async(view)

      send_pool_stats_update(view, broadcast_payload(tenant.id, :no_update))

      refute_push_event(view, "timeline:append", %{graph_type: _, bucket: _}, settled())
    end

    test "a window with no latency samples never paints a 0 µs response time", %{
      conn: conn,
      tenant: tenant
    } do
      view = mount_metrics_tab(conn)
      render_async(view)

      # Structurally non-empty window (WS frames ticked) but zero latency
      # samples: a provisional response-time point of 0µs would be a lie.
      current_window =
        Map.merge(PerformanceMetrics.empty_aggregated_metrics(), %{
          ws_messages_c2u: 40,
          snapshot_count: 1
        })

      send_pool_stats_update(view, broadcast_payload(tenant.id, current_window))

      refute_push_event(
        view,
        "timeline:append",
        %{graph_type: "response_time", bucket: _},
        settled()
      )
    end

    test "recording_depth appends from the live depth gauges", %{conn: conn, tenant: tenant} do
      view = mount_metrics_tab(conn)
      render_async(view)

      view
      |> element(~s{button[phx-value-graph="recording_depth"]})
      |> render_click()

      render_async(view)

      send_pool_stats_update(view, broadcast_payload(tenant.id, :no_update))

      # The payload's own values are in the PATTERN, not asserted after a
      # match-anything bind. The tab subscribes to real `:pool_stats`
      # broadcasts, so a live 5s tick can land during the wait carrying this
      # machine's actual numbers; a loose `bucket: bucket` accepts that foreign
      # event and then fails on the fields. Matching the values makes
      # `assert_push_event` skip it and keep waiting for ours.
      assert_push_event(view, "timeline:append", %{
        graph_type: "recording_depth",
        bucket: %{exchange: 6, ws_message: 0} = bucket
      })

      assert bucket.provisional == true
    end

    # ── Feature 035: the state-backed series tick from live state ───────

    test "queue_pressure appends the peak of each live queue gauge", %{
      conn: conn,
      tenant: tenant
    } do
      view = select_graph(conn, "queue_pressure")

      send_pool_stats_update(view, broadcast_payload(tenant.id, :no_update))

      assert_push_event(view, "timeline:append", %{
        graph_type: "queue_pressure",
        bucket:
          %{inbound: 2, outbound_http1: 4, outbound_http2_streams: 17, db_traffic: 8} = bucket
      })

      assert bucket.provisional == true
    end

    test "pools appends live and registered counts from the summary", %{
      conn: conn,
      tenant: tenant
    } do
      view = select_graph(conn, "pools")

      send_pool_stats_update(view, broadcast_payload(tenant.id, :no_update))

      assert_push_event(view, "timeline:append", %{
        graph_type: "pools",
        bucket: %{http1_live: 2, http1_registered: 3, http2_live: 1, http2_registered: 1}
      })
    end

    test "stream_budget appends active, budget and the reference line", %{
      conn: conn,
      tenant: tenant
    } do
      view = select_graph(conn, "stream_budget")

      send_pool_stats_update(view, broadcast_payload(tenant.id, :no_update))

      assert_push_event(view, "timeline:append", %{
        graph_type: "stream_budget",
        bucket: %{active: 7, budget: 100, initial: 100}
      })
    end

    test "held_memory appends the budget's bytes, limit and line", %{conn: conn, tenant: tenant} do
      view = select_graph(conn, "held_memory")

      payload =
        Map.put(broadcast_payload(tenant.id, :no_update), :held_bytes_budget, %{
          limit_bytes: 2_048,
          held_bytes: 512,
          claims: 2,
          waiting: 3
        })

      send_pool_stats_update(view, payload)

      assert_push_event(view, "timeline:append", %{
        graph_type: "held_memory",
        bucket: %{held: 512, limit: 2_048, waiting: 3, refused: nil}
      })
    end

    test "memory_window appends RAM and the adaptive window", %{conn: conn, tenant: tenant} do
      view = select_graph(conn, "memory_window")

      send_pool_stats_update(view, broadcast_payload(tenant.id, :no_update))

      assert_push_event(view, "timeline:append", %{
        graph_type: "memory_window",
        bucket: %{memory_available: 1_048_576, h2_window: 65_535}
      })
    end

    test "memory_window skips the pre-first-poll sentinel", %{conn: conn, tenant: tenant} do
      view = select_graph(conn, "memory_window")

      payload =
        put_in(
          broadcast_payload(tenant.id, :no_update).memory_pressure,
          %{window_bytes: 65_535, available_bytes: 0, total_bytes: 0}
        )

      send_pool_stats_update(view, payload)

      # A point at 0 bytes available would read as a node that ran out of RAM.
      # Refute THAT bucket specifically: a real `:pool_stats` broadcast can land
      # during the wait carrying this machine's actual RAM, and refuting every
      # memory_window append fails on it while saying nothing about the sentinel.
      refute_push_event(view, "timeline:append", %{bucket: %{memory_available: 0}}, settled())
    end

    defp select_graph(conn, graph) do
      view = mount_metrics_tab(conn)
      render_async(view)

      view
      |> element(~s{button[phx-value-graph="#{graph}"]})
      |> render_click()

      render_async(view)
      view
    end

    test "no provisional append while paused", %{conn: conn, tenant: tenant} do
      view = mount_metrics_tab(conn)
      render_async(view)

      Phoenix.LiveView.send_update(view.pid, MetricsTab,
        id: "metrics-tab",
        refresh: true,
        paused_at: DateTime.utc_now()
      )

      render_async(view)

      current_window =
        Map.merge(PerformanceMetrics.empty_aggregated_metrics(), %{
          total_requests: 3,
          snapshot_count: 1
        })

      send_pool_stats_update(view, broadcast_payload(tenant.id, current_window))

      refute_push_event(view, "timeline:append", %{graph_type: _, bucket: _}, settled())
    end

    test "a flushed minute appends the bucket merged across every node that wrote it", %{
      conn: conn,
      tenant: tenant
    } do
      minute =
        DateTime.utc_now()
        |> DateTime.add(-3 * 60, :second)
        |> Map.merge(%{second: 0, microsecond: {0, 6}})

      # Two nodes, each on its own flush clock, wrote the same minute.
      local =
        seed_tenant_snapshot(tenant.id, %{
          node: "node-a@127.0.0.1",
          snapshot_at: DateTime.add(minute, 10, :second),
          latency_samples: 3,
          latency_avg: 100_000.0,
          latency_p95: 200_000.0,
          latency_max: 300_000.0
        })

      seed_tenant_snapshot(tenant.id, %{
        node: "node-b@127.0.0.1",
        snapshot_at: DateTime.add(minute, 40, :second),
        latency_samples: 1,
        latency_avg: 500_000.0,
        latency_p95: 900_000.0,
        latency_max: 1_200_000.0
      })

      view = mount_metrics_tab(conn)
      render_async(view)

      # The broadcast carries the flushing node's row alone, and without its
      # sample counts — appending it as-is would paint one node's numbers over
      # the minute, or nothing at all.
      Phoenix.LiveView.send_update(view.pid, MetricsTab,
        id: "metrics-tab",
        new_snapshot: %{
          tenant_id: tenant.id,
          snapshot_at: local.snapshot_at,
          interval_seconds: 60,
          total_requests: 3,
          latency_avg: 100_000.0,
          latency_p95: 200_000.0,
          latency_max: 300_000.0
        }
      )

      render_async(view)

      t = DateTime.to_iso8601(minute)

      # Pinned on the minute: the global PerformanceMetrics may flush a minute
      # of its own while the test runs.
      assert_push_event(view, "timeline:append", %{
        graph_type: "response_time",
        bucket: %{t: ^t} = bucket
      })

      refute Map.get(bucket, :provisional)
      assert bucket.avg == 200_000.0
      assert bucket.p95 == 900_000.0
      assert bucket.max == 1_200_000.0
    end
  end

  describe "timeline window flags" do
    test "a live window is marked so the chart advances it every minute", %{conn: conn} do
      view = mount_metrics_tab(conn)
      render_async(view)

      assert_push_event(view, "timeline:init", %{live: true, paused: false})
    end

    test "pausing reaches the tab and freezes the window", %{conn: conn} do
      view = mount_metrics_tab(conn)
      render_async(view)

      # The metrics tab has no pause button of its own — the control lives on
      # the row-listing tabs — so drive the root event. Pausing is the
      # transition that used to be skipped: without it the tab never learned
      # the anchor and the chart kept scrolling.
      render_click(view, "toggle_pause", %{})
      render_async(view)

      assert_push_event(view, "timeline:init", %{live: true, paused: true})
    end

    test "switching graph marks the cached window live too", %{conn: conn} do
      view = mount_metrics_tab(conn)
      render_async(view)

      view
      |> element("[phx-click='switch_timeline_graph'][phx-value-graph='requests_per_sec']")
      |> render_click()

      render_async(view)

      assert_push_event(view, "timeline:init", %{
        graph_type: "requests_per_sec",
        live: true,
        paused: false
      })
    end

    test "a custom range is pinned, not marked live", %{conn: conn} do
      view = mount_pinned_metrics_tab(conn)
      render_async(view)

      assert_push_event(view, "timeline:init", %{live: false})
    end

    test "zooming pins the window it selected", %{conn: conn} do
      view = mount_metrics_tab(conn)
      render_async(view)

      # What the chart's drag-select pushes: an absolute UTC window.
      now = DateTime.utc_now()

      render_hook(view, "timeline_zoom", %{
        "from" => DateTime.to_iso8601(DateTime.add(now, -30, :minute)),
        "to" => DateTime.to_iso8601(DateTime.add(now, -20, :minute))
      })

      render_async(view)

      # A live window here would be dragged back to now by the first append
      # after the zoom, taking the selected minutes off the left edge.
      assert_push_event(view, "timeline:init", %{live: false})
    end

    test "the current minute is not appended to a pinned window", %{conn: conn, tenant: tenant} do
      view = mount_pinned_metrics_tab(conn)
      render_async(view)

      current_window =
        Map.merge(PerformanceMetrics.empty_aggregated_metrics(), %{
          total_requests: 3,
          snapshot_count: 1,
          latency_avg: 111_000.0,
          latency_p95: 222_000.0,
          latency_max: 333_000.0,
          latency_samples: 3
        })

      send_pool_stats_update(view, broadcast_payload(tenant.id, current_window))

      refute_push_event(view, "timeline:append", %{graph_type: _, bucket: _}, settled())
    end

    test "the window carries the viewer's timezone, not the browser's", %{
      conn: conn,
      tenant: tenant
    } do
      user = create_user(%{current_tenant_id: tenant.id, timezone: "Europe/Stockholm"})

      view =
        conn
        |> log_in_user(user)
        |> mount_metrics_tab()

      render_async(view)

      assert_push_event(view, "timeline:init", %{timezone: "Europe/Stockholm"})
    end
  end

  # ── T025: timeline bucket formatting ──────────────────────────────────

  describe "timeline zoom out" do
    # What the chart's drag-select pushes: an absolute UTC window.
    defp zoom(view, from_minutes_ago, to_minutes_ago) do
      now = DateTime.utc_now()

      render_hook(view, "timeline_zoom", %{
        "from" => DateTime.to_iso8601(DateTime.add(now, -from_minutes_ago, :minute)),
        "to" => DateTime.to_iso8601(DateTime.add(now, -to_minutes_ago, :minute))
      })

      render_async(view)
    end

    defp zoom_out(view) do
      view |> element("#metrics-tab [data-timeline-unzoom]") |> render_click()
      render_async(view)
    end

    defp live_view_loaded(conn) do
      view = mount_metrics_tab(conn)
      render_async(view)
      # The mount's own window is live; consume it so the assertions below
      # only see what zooming and zooming out push.
      assert_push_event(view, "timeline:init", %{live: true})
      view
    end

    test "there is nothing to zoom out of before a zoom", %{conn: conn} do
      view = live_view_loaded(conn)

      refute has_element?(view, "#metrics-tab [data-timeline-unzoom]")
    end

    test "zoom out puts back the preset window the zoom left", %{conn: conn} do
      view = live_view_loaded(conn)

      zoom(view, 30, 20)
      assert_push_event(view, "timeline:init", %{live: false})
      assert has_element?(view, "#metrics-tab [data-timeline-unzoom]")

      zoom_out(view)

      # Back on the preset, the window follows the clock again.
      assert_push_event(view, "timeline:init", %{live: true})
      refute has_element?(view, "#metrics-tab [data-timeline-unzoom]")
      assert has_element?(view, "#metrics-time-range-form option[value='60'][selected]")
    end

    test "zoom outs step back one zoom at a time", %{conn: conn} do
      view = live_view_loaded(conn)

      zoom(view, 50, 10)
      assert_push_event(view, "timeline:init", %{live: false, from: first_from})
      zoom(view, 40, 30)
      assert_push_event(view, "timeline:init", %{live: false, from: second_from})
      refute first_from == second_from

      zoom_out(view)
      assert_push_event(view, "timeline:init", %{live: false, from: ^first_from})
      assert has_element?(view, "#metrics-tab [data-timeline-unzoom]")

      zoom_out(view)
      assert_push_event(view, "timeline:init", %{live: true})
      refute has_element?(view, "#metrics-tab [data-timeline-unzoom]")
    end

    test "picking a range from the select forgets the zooms", %{conn: conn} do
      view = live_view_loaded(conn)

      zoom(view, 30, 20)
      assert has_element?(view, "#metrics-tab [data-timeline-unzoom]")

      view
      |> element("#metrics-time-range-form")
      |> render_change(%{"time_range" => "15"})

      refute has_element?(view, "#metrics-tab [data-timeline-unzoom]")
    end
  end
end

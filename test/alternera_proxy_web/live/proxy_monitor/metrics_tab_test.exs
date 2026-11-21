defmodule AlterneraProxyWeb.ProxyMonitor.MetricsTabTest do
  @moduledoc """
  Tests for MetricsTab LiveComponent in ProxyMonitor.

  Feature 033 (T025) extends this file to cover what the rebuild is actually
  about, none of which was covered before:

    * tiles rendered from a seeded aggregate, including the real
      `latency_p50`/`latency_p99` the tab used to hardcode to 0;
    * a source badge on every section, so a multi-instance installation can
      tell snapshot-backed numbers from this node's live reads (FR-016a);
    * per-section empty states that distinguish "no data yet" from a measured
      zero, and never label a populated section as empty (FR-016);
    * `pool_stats_update` handling, including the `:no_update` path that must
      keep the last known aggregate instead of blanking it;
    * `format_snapshots_as_buckets/2` for all six timeline series plus the
      unknown-key behavior (it used to silently reshape anything unknown as
      requests/sec).
  """
  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.ListFixtures
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.StreamBuffer
  alias AlterneraProxy.Telemetry.PerformanceMetrics
  alias AlterneraProxy.Telemetry.PerformanceMetricSnapshot
  alias AlterneraProxy.Telemetry.PipelineMetricSnapshot
  alias AlterneraProxy.Telemetry.SystemMetricSnapshot
  alias AlterneraProxy.UUIDv7TestHelper
  alias AlterneraProxyWeb.ProxyMonitor.MetricsTab

  setup %{conn: conn} do
    # Create a test user with tenant using TestHelpers
    # Avoid "Metrics" in tenant name to prevent selector confusion
    tenant = create_tenant()

    user =
      create_user(%{
        current_tenant_id: tenant.id
      })

    conn = log_in_user(conn, user)

    # `PerformanceMetrics` is a global GenServer, not sandboxed: left enabled it
    # keeps sampling the accept workers every 500ms for the rest of the suite,
    # and that sample is a call into whatever holds the AcceptWorkerSupervisor
    # name. It killed the readiness probe test's stand-in supervisor. Disabled
    # is the default, so hand it back that way.
    on_exit(&PerformanceMetrics.disable/0)

    {:ok, conn: conn, user: user, tenant: tenant}
  end

  # ── seeding ───────────────────────────────────────────────────────────
  #
  # Range reads filter on the UUIDv7 `id`, whose timestamp is the WRITE
  # instant, and their `to_time` argument is `:utc_datetime` — so a row
  # written in the current second sits above an upper bound truncated to that
  # second. Seeded rows therefore get an id pinned to their `snapshot_at`,
  # which is also how a real snapshot looks by the time anyone reads it.

  @seed_offset_seconds 120

  # A snapshot whose every percentile is distinguishable from avg and max, so
  # a hardcoded 0 (or a p95 copied into p50) cannot pass.
  defp seed_tenant_snapshot(tenant_id, attrs) do
    {at, attrs} = seed_time(attrs)

    PerformanceMetricSnapshot
    |> Ash.Changeset.for_create(:create, attrs, tenant: tenant_id)
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7TestHelper.uuid7_from_datetime(at))
    |> Ash.create!(authorize?: false)
  end

  defp seed_system_snapshot(attrs) do
    {at, attrs} = seed_time(Map.put_new(attrs, :node, "node-a@127.0.0.1"))

    SystemMetricSnapshot
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7TestHelper.uuid7_from_datetime(at))
    |> Ash.create!(authorize?: false)
  end

  defp seed_time(attrs) do
    at =
      Map.get(attrs, :snapshot_at) ||
        DateTime.add(DateTime.utc_now(), -@seed_offset_seconds, :second)

    {at, attrs |> Map.put(:snapshot_at, at) |> Map.put_new(:interval_seconds, 60)}
  end

  defp populated_snapshot_attrs(overrides \\ %{})

  defp populated_snapshot_attrs(overrides) do
    %{
      total_requests: 987,
      http1_requests: 900,
      http2_requests: 87,
      max_requests_per_second: 33,
      responses_2xx: 900,
      responses_3xx: 40,
      responses_4xx: 45,
      responses_5xx: 2,
      latency_avg: 350_000.0,
      latency_p50: 120_000.0,
      latency_p95: 900_000.0,
      latency_p99: 1_500_000.0,
      latency_max: 2_000_000.0,
      latency_samples: 987,
      checkout_avg: 4_000.0,
      checkout_p50: 3_000.0,
      checkout_p95: 7_000.0,
      checkout_max: 9_000.0,
      checkout_samples: 500
    }
    |> Map.merge(overrides)
  end

  defp mount_metrics_tab(conn) do
    PerformanceMetrics.enable()
    {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")
    render_async(view, 5_000)
    view
  end

  # A window the operator pinned: an explicit range that ended in the past.
  defp mount_pinned_metrics_tab(conn) do
    PerformanceMetrics.enable()
    now = DateTime.utc_now()

    params = [
      monitor_tab: "metrics",
      time_range: "custom",
      date_from: local_input(DateTime.add(now, -120, :minute)),
      date_to: local_input(DateTime.add(now, -60, :minute))
    ]

    {:ok, view, _html} = live(conn, ~p"/monitor?#{params}")
    render_async(view, 5_000)
    view
  end

  defp local_input(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%dT%H:%M")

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
    defp broadcast_payload(tenant_id, perf_metrics) do
      %{
        tenant_id: tenant_id,
        timestamp: DateTime.utc_now(),
        pools: [
          %{
            host: "pool-host.example",
            port: 443,
            http1_count: 2,
            http1_registered: 3,
            http2_count: 1,
            http2_registered: 1,
            total_pools: 3
          }
        ],
        summary: %{
          total_http1_pools: 2,
          total_http1_registered: 3,
          total_http2_pools: 1,
          total_http2_registered: 1,
          total_hosts: 1
        },
        pool_config: Defaults.pool_defaults(),
        perf_metrics: perf_metrics,
        stream_budget: %{
          active_streams: 7,
          budget: 100,
          initial: 100,
          tenant_count: 1,
          reclaimed: 0
        },
        memory_pressure: %{
          window_bytes: 65_535,
          available_bytes: 1_048_576,
          total_bytes: 2_097_152
        },
        instance_health: instance_health_payload(),
        system: %{
          node: "live-node@127.0.0.1",
          secure_handshakes: 4,
          secure_refusals: 0,
          reverse_accepts: 1,
          reverse_handshakes: 1,
          reverse_handshake_refusals: 0,
          reverse_unattributed_refusals: 0,
          admission_rejected: 0,
          accept_worker_rejected: 0,
          plaintext_refusals: 0,
          client_cert_refusals: 0,
          recording_errors: 0,
          depth: %{
            exchange: %{min: 0, avg: 1.5, max: 6},
            ws_message: %{min: 0, avg: 0.0, max: 0},
            ws_session: %{min: 0, avg: 0.0, max: 0},
            test_execution: %{min: 0, avg: 0.0, max: 0}
          },
          queues: %{
            inbound: %{min: 0, avg: 0.5, max: 2},
            outbound_http1: %{min: 0, avg: 1.0, max: 4},
            outbound_http2_streams: %{min: 0, avg: 9.0, max: 17},
            db_main: %{min: 0, avg: 0.0, max: 0},
            db_traffic: %{min: 0, avg: 2.0, max: 8}
          }
        }
      }
    end

    # The 5s live slice for the instance-health card (036). Values are chosen to
    # be recognisable in rendered HTML rather than realistic.
    defp instance_health_payload(overrides \\ %{}) do
      Map.merge(
        %{
          node: to_string(Node.self()),
          cpu: %{
            normal: 12.4,
            dirty_cpu: 3.1,
            dirty_io: 0.2,
            load_per_core: 0.41,
            cpu_count: 10
          },
          memory: %{
            total: 354_644_949,
            processes: 36_041_840,
            binary: 19_255_824,
            ets: 15_008_592,
            ceiling_bytes: 1_000_000_000,
            ceiling_source: :container
          },
          ports: %{count: 40, limit: 1_048_576, sockets: 24, connections: 15, ratio: 1.6},
          processes: %{count: 597, limit: 1_048_576},
          reductions: %{per_second: 1_234_567, per_request: 24_321, requests: 2_000}
        },
        overrides
      )
    end

    defp send_pool_stats_update(view, payload) do
      silence_live_pool_stats(view, payload.tenant_id)

      Phoenix.LiveView.send_update(view.pid, MetricsTab,
        id: "metrics-tab",
        pool_stats_update: payload
      )

      render(view)
    end

    # The view subscribes from its own process, so it reaches the
    # application's StreamBuffer rather than this test's isolated one, and
    # `PerformanceMetrics` sends it the node's real pool stats every 5 s. One
    # handled between a test's `send_update/3` and its render replaces the
    # payload: the held-bytes budget reads the node's real limit ("0 B /
    # 8.0 GB" on a dev machine) instead of "off" (CI, 2026-10-15). Pausing
    # the stream for this view stops new batches; each render pings the view,
    # so two of them drain a batch already in its mailbox and the
    # `send_update/3` the view makes to itself on handling it.
    defp silence_live_pool_stats(view, tenant_id) do
      stream = AlterneraProxy.StreamTypes.pool_stats(tenant_id)

      # A fresh process resolves `StreamBuffer` to the application's instance;
      # this one would reach the test's.
      Task.async(fn -> StreamBuffer.update_pause_state(view.pid, stream, true) end)
      |> Task.await()

      render(view)
      render(view)
    end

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

      refute_push_event(view, "timeline:append", %{graph_type: _, bucket: _})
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

      refute_push_event(view, "timeline:append", %{graph_type: "response_time", bucket: _})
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
      refute_push_event(view, "timeline:append", %{bucket: %{memory_available: 0}})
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

      refute_push_event(view, "timeline:append", %{graph_type: _, bucket: _})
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

      refute_push_event(view, "timeline:append", %{graph_type: _, bucket: _})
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

  describe "format_snapshots_as_buckets/2" do
    # A bucket is stamped with the minute its row's interval started in, never
    # with the row's own stamp: nodes flush on their own clocks.
    defp minute_iso(%DateTime{microsecond: {_, precision}} = at),
      do: DateTime.to_iso8601(%{at | second: 0, microsecond: {0, precision}})

    test "requests_per_sec derives the average rate and carries the peak", %{tenant: tenant} do
      snapshot =
        seed_tenant_snapshot(tenant.id, %{
          total_requests: 120,
          max_requests_per_second: 9,
          interval_seconds: 60
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("requests_per_sec", [snapshot])
      assert bucket.avg == 2.0
      assert bucket.peak == 9
      # The bucket is the minute the row's interval started in.
      assert bucket.t == minute_iso(snapshot.snapshot_at)
    end

    test "response_time carries avg, p95 and max in microseconds", %{tenant: tenant} do
      # A latency only exists alongside the samples it was computed from, so
      # seed both — the sample count is what tells a real 0 from an unmeasured one.
      snapshot =
        seed_tenant_snapshot(tenant.id, %{
          latency_samples: 7,
          latency_avg: 350_000.0,
          latency_p95: 900_000.0,
          latency_max: 2_000_000.0
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("response_time", [snapshot])
      assert bucket.avg == 350_000.0
      assert bucket.p95 == 900_000.0
      assert bucket.max == 2_000_000.0
    end

    test "response_time reports nil, not zero, for a minute it never timed", %{tenant: tenant} do
      # A tenant that relayed WebSocket frames but served no HTTP request still
      # gets a snapshot row — and the row stores 0, not NULL, for the latency it
      # never sampled. Reporting that 0 draws a 0µs floor for a measurement that
      # did not happen.
      snapshot =
        seed_tenant_snapshot(tenant.id, %{
          latency_samples: 0,
          latency_avg: 0.0,
          latency_p95: 0.0,
          latency_max: 0.0
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("response_time", [snapshot])
      assert bucket.avg == nil
      assert bucket.p95 == nil
      assert bucket.max == nil
    end

    test "ssl_handshake gates each leg on its own sample count", %{tenant: tenant} do
      # Client TLS was terminated; nothing was dialed upstream. The upstream
      # numbers must not come back as an impossibly fast 0µs handshake.
      snapshot =
        seed_tenant_snapshot(tenant.id, %{
          ssl_handshake_samples: 4,
          ssl_handshake_avg: 12_000.0,
          ssl_handshake_p95: 20_000.0,
          upstream_handshake_samples: 0,
          upstream_handshake_avg: 0.0,
          upstream_handshake_p95: 0.0
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("ssl_handshake", [snapshot])
      assert bucket.avg == 12_000.0
      assert bucket.p95 == 20_000.0
      assert bucket.upstream_avg == nil
      assert bucket.upstream_p95 == nil
    end

    test "proxy_overhead carries each stage's avg and p95", %{tenant: tenant} do
      snapshot =
        seed_tenant_snapshot(tenant.id, %{
          total_requests: 40,
          overhead_auth_avg: 120.0,
          overhead_auth_p95: 300.0,
          overhead_routing_avg: 450.0,
          overhead_routing_p95: 900.0,
          overhead_test_matching_avg: 15.0,
          overhead_test_matching_p95: 40.0
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("proxy_overhead", [snapshot])

      # Buckets are stamped with the minute the row falls in (rows from
      # several nodes merge on it), not the row's own interval start.
      minute = %{snapshot.snapshot_at | second: 0, microsecond: {0, 6}}

      assert bucket == %{
               t: DateTime.to_iso8601(minute),
               auth: 120.0,
               pipelines: 450.0,
               tests: 15.0,
               auth_p95: 300.0,
               pipelines_p95: 900.0,
               tests_p95: 40.0
             }
    end

    test "proxy_overhead reports nil, not zero, for a minute with no requests",
         %{tenant: tenant} do
      # The overhead columns have no sample count of their own and store 0.0
      # for a minute nothing was timed; the request count is the gate.
      snapshot =
        seed_tenant_snapshot(tenant.id, %{
          total_requests: 0,
          overhead_auth_avg: 0.0,
          overhead_auth_p95: 0.0,
          overhead_routing_avg: 0.0,
          overhead_routing_p95: 0.0,
          overhead_test_matching_avg: 0.0,
          overhead_test_matching_p95: 0.0
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("proxy_overhead", [snapshot])

      for key <- ~w(auth pipelines tests auth_p95 pipelines_p95 tests_p95)a do
        assert Map.fetch!(bucket, key) == nil, "#{key} should be nil"
      end
    end

    test "errors_refusals splits upstream 5xx from front-door refusals", %{tenant: tenant} do
      snapshot =
        seed_tenant_snapshot(tenant.id, %{responses_5xx: 7, front_door_refusals: 4})

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("errors_refusals", [snapshot])
      assert bucket.errors_5xx == 7
      assert bucket.refusals == 4
    end

    test "websocket_throughput rates both directions together", %{tenant: tenant} do
      snapshot =
        seed_tenant_snapshot(tenant.id, %{
          interval_seconds: 60,
          ws_messages_c2u: 60,
          ws_messages_u2c: 120,
          ws_bytes_c2u: 6_000,
          ws_bytes_u2c: 6_000
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("websocket_throughput", [snapshot])
      assert bucket.messages_per_sec == 3.0
      assert bucket.bytes_per_sec == 200.0
    end

    test "ssl_handshake carries avg and p95", %{tenant: tenant} do
      snapshot =
        seed_tenant_snapshot(tenant.id, %{
          ssl_handshake_samples: 3,
          ssl_handshake_avg: 12_000.0,
          ssl_handshake_p95: 30_000.0
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("ssl_handshake", [snapshot])
      assert bucket.avg == 12_000.0
      assert bucket.p95 == 30_000.0
    end

    test "recording_depth reads the system table as one series per buffer" do
      snapshot =
        seed_system_snapshot(%{
          exchange_depth_min: 1,
          exchange_depth_avg: 4.0,
          exchange_depth_max: 11,
          ws_message_depth_min: 0,
          ws_message_depth_avg: 0.0,
          ws_message_depth_max: 2,
          ws_session_depth_min: 3,
          ws_session_depth_avg: 4.0,
          ws_session_depth_max: 5,
          test_execution_depth_min: 2,
          test_execution_depth_avg: 8.0,
          test_execution_depth_max: 9
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("recording_depth", [snapshot])
      # One value per buffer: that buffer's deepest second in the minute. The
      # quiet buffers must NOT dilute the busy one — that was the old fold.
      assert bucket.exchange == 11
      assert bucket.ws_message == 2
      assert bucket.ws_session == 5
      assert bucket.test_execution == 9
      refute Map.has_key?(bucket, :min)
      refute Map.has_key?(bucket, :avg)
      refute Map.has_key?(bucket, :max)
      assert bucket.t == minute_iso(snapshot.snapshot_at)
    end

    test "recording_depth peaks survive a buffer being idle" do
      # The old fold took min-across-buffers and mean-of-averages, so one idle
      # buffer pinned the floor to zero and three quiet ones hid a saturated
      # queue. Per-buffer series must report the busy one at full height.
      snapshot =
        seed_system_snapshot(%{
          exchange_depth_min: 0,
          exchange_depth_avg: 0.0,
          exchange_depth_max: 0,
          ws_message_depth_min: 0,
          ws_message_depth_avg: 0.0,
          ws_message_depth_max: 4800,
          ws_session_depth_min: 0,
          ws_session_depth_avg: 0.0,
          ws_session_depth_max: 0,
          test_execution_depth_min: 0,
          test_execution_depth_avg: 0.0,
          test_execution_depth_max: 0
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("recording_depth", [snapshot])
      assert bucket.ws_message == 4800
      assert bucket.exchange == 0
    end

    test "peak_depth_by_buffer/1 reduces the live depth map to one value per buffer" do
      live_depth = %{
        exchange: %{min: 1, avg: 4.0, max: 11},
        ws_message: %{min: 0, avg: 0.0, max: 2}
      }

      assert MetricsTab.peak_depth_by_buffer(live_depth) == %{
               exchange: 11,
               ws_message: 2,
               ws_session: 0,
               test_execution: 0
             }
    end

    test "an empty snapshot list yields no buckets" do
      for graph <- ~w(requests_per_sec response_time errors_refusals websocket_throughput
                      ssl_handshake proxy_overhead recording_depth queue_pressure pools stream_budget
                      memory_window) do
        assert MetricsTab.format_snapshots_as_buckets(graph, []) == []
      end
    end

    # ── Feature 035 (contracts/timeline_buckets.md) ─────────────────────

    test "queue_pressure carries the deepest each queue got in the minute" do
      snapshot =
        seed_system_snapshot(%{
          inbound_queue_avg: 0.5,
          inbound_queue_max: 3,
          outbound_http1_queue_avg: 1.0,
          outbound_http1_queue_max: 7,
          outbound_http2_streams_avg: 20.0,
          outbound_http2_streams_max: 41,
          db_main_pool_queue_max: 2,
          db_traffic_pool_queue_max: 5
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("queue_pressure", [snapshot])
      assert bucket.inbound == 3
      assert bucket.outbound_http1 == 7
      assert bucket.outbound_http2_streams == 41
      assert bucket.db_main == 2
      assert bucket.db_traffic == 5
      assert bucket.t == minute_iso(snapshot.snapshot_at)
    end

    test "queue_pressure reports a quiet minute as a measured zero" do
      snapshot = seed_system_snapshot(%{})

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("queue_pressure", [snapshot])
      assert bucket.inbound == 0
      assert bucket.db_traffic == 0
    end

    test "memory_window plots RAM and the adaptive window from the interval minimums" do
      snapshot =
        seed_system_snapshot(%{
          memory_available_min: 6_000_000_000,
          memory_available_avg: 6_500_000_000.0,
          memory_total_bytes: 34_359_738_368,
          h2_window_bytes_min: 2_097_152,
          h2_window_bytes_max: 4_194_304
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("memory_window", [snapshot])
      assert bucket.memory_available == 6_000_000_000
      assert bucket.h2_window == 2_097_152
    end

    test "memory_window gaps an unsampled minute instead of drawing zero" do
      # 0 here would read as "no RAM left" and "the window collapsed".
      snapshot = seed_system_snapshot(%{})

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("memory_window", [snapshot])
      assert is_nil(bucket.memory_available)
      assert is_nil(bucket.h2_window)
    end

    test "pools carries live and registered counts per protocol", %{tenant: tenant} do
      snapshot =
        seed_tenant_snapshot(tenant.id, %{
          pool_http1_live_avg: 3.0,
          pool_http1_live_max: 4,
          pool_http1_registered_max: 6,
          pool_http2_live_avg: 1.0,
          pool_http2_live_max: 1,
          pool_http2_registered_max: 2
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("pools", [snapshot])
      assert bucket.http1_live == 3.0
      assert bucket.http1_registered == 6
      assert bucket.http2_live == 1.0
      assert bucket.http2_registered == 2
    end

    test "stream_budget plots active, the low-water budget and the reference line",
         %{tenant: tenant} do
      snapshot =
        seed_tenant_snapshot(tenant.id, %{
          stream_budget_active_avg: 40.0,
          stream_budget_active_max: 80,
          stream_budget_min: 5_000,
          stream_budget_initial: 10_000
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("stream_budget", [snapshot])
      assert bucket.active == 80
      assert bucket.budget == 5_000
      assert bucket.initial == 10_000
    end

    test "stream_budget gaps a minute with no budget samples", %{tenant: tenant} do
      snapshot = seed_tenant_snapshot(tenant.id, %{total_requests: 5})

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("stream_budget", [snapshot])
      # 0 would read as "budget exhausted" — the opposite of "not measured".
      assert is_nil(bucket.budget)
    end

    # Multi-node merging is a property of the formatter, and two rows for the
    # SAME tenant-minute cannot be seeded here: the harness derives the row id
    # from the timestamp, so they collide on the primary key. Real nodes each
    # generate their own UUIDv7 and never collide. The column names these rows
    # use are pinned by the seeded single-row tests above.
    defp node_row(node, attrs) do
      Map.merge(%{snapshot_at: ~U[2026-08-30 12:34:00.000000Z], node: node}, attrs)
    end

    test "two nodes reporting the same minute merge into one cluster bucket" do
      node_a =
        node_row("node-a@127.0.0.1", %{
          pool_http1_live_avg: 2.0,
          pool_http1_registered_max: 3,
          pool_http2_live_avg: 1.0,
          pool_http2_registered_max: 1
        })

      node_b =
        node_row("node-b@127.0.0.1", %{
          pool_http1_live_avg: 5.0,
          pool_http1_registered_max: 6,
          pool_http2_live_avg: 0.0,
          pool_http2_registered_max: 2
        })

      # Counts are cluster totals — two points stacked on one timestamp would
      # read as a sawtooth that never happened.
      assert [bucket] = MetricsTab.format_snapshots_as_buckets("pools", [node_a, node_b])
      assert bucket.http1_live == 7.0
      assert bucket.http1_registered == 9
      assert bucket.http2_registered == 3
    end

    test "the merged budget is the most constrained node, not the average" do
      roomy =
        node_row("node-a@127.0.0.1", %{
          stream_budget_active_max: 10,
          stream_budget_min: 9_000,
          stream_budget_initial: 10_000
        })

      constrained =
        node_row("node-b@127.0.0.1", %{
          stream_budget_active_max: 30,
          stream_budget_min: 1_250,
          stream_budget_initial: 10_000
        })

      assert [bucket] =
               MetricsTab.format_snapshots_as_buckets("stream_budget", [roomy, constrained])

      assert bucket.active == 40
      assert bucket.budget == 1_250
      assert bucket.initial == 10_000
    end

    # The tenant series have the same problem, and their rows are not stamped
    # on a shared minute: `snapshot_at` is each node's own interval start, so
    # two nodes' rows for one minute differ by the seconds between their flush
    # timers. Merging is by the minute the row falls in, not by equal stamps.
    defp tenant_node_row(node, second, attrs) do
      Map.merge(
        %{
          snapshot_at: %{~U[2026-08-30 12:34:00.000000Z] | second: second},
          node: node,
          interval_seconds: 60
        },
        attrs
      )
    end

    test "requests_per_sec sums the nodes' rates and peaks for one minute" do
      a =
        tenant_node_row("node-a@127.0.0.1", 10, %{total_requests: 120, max_requests_per_second: 9})

      b =
        tenant_node_row("node-b@127.0.0.1", 40, %{total_requests: 60, max_requests_per_second: 4})

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("requests_per_sec", [a, b])
      # 2/s + 1/s. Each rate is its own row's count over its own interval.
      assert bucket.avg == 3.0
      # Summed, not the max: a peak below the minute's average is no peak.
      assert bucket.peak == 13
      assert bucket.t == "2026-08-30T12:34:00.000000Z"
    end

    test "response_time weights the average by samples and plots the worst node's p95" do
      a =
        tenant_node_row("node-a@127.0.0.1", 10, %{
          latency_samples: 3,
          latency_avg: 100_000.0,
          latency_p95: 200_000.0,
          latency_max: 300_000.0
        })

      b =
        tenant_node_row("node-b@127.0.0.1", 40, %{
          latency_samples: 1,
          latency_avg: 500_000.0,
          latency_p95: 900_000.0,
          latency_max: 1_200_000.0
        })

      # A node that served nothing writes zeros, not NULLs; with no samples
      # it must weigh nothing and must not pull the p95 or the max.
      idle =
        tenant_node_row("node-c@127.0.0.1", 50, %{
          latency_samples: 0,
          latency_avg: 0.0,
          latency_p95: 0.0,
          latency_max: 0.0
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("response_time", [a, b, idle])
      # (3 × 100ms + 1 × 500ms) / 4, not the plain mean of 300ms.
      assert bucket.avg == 200_000.0
      assert bucket.p95 == 900_000.0
      assert bucket.max == 1_200_000.0
    end

    test "proxy_overhead weights each stage by requests and merges one minute" do
      a =
        tenant_node_row("node-a@127.0.0.1", 10, %{
          total_requests: 3,
          overhead_auth_avg: 100.0,
          overhead_routing_avg: 200.0,
          overhead_test_matching_avg: 300.0
        })

      b =
        tenant_node_row("node-b@127.0.0.1", 40, %{
          total_requests: 1,
          overhead_auth_avg: 500.0,
          overhead_routing_avg: 600.0,
          overhead_test_matching_avg: 700.0
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("proxy_overhead", [a, b])
      # (3 × 100 + 1 × 500) / 4, one bucket for the minute, not one per node.
      assert bucket.auth == 200.0
      assert bucket.pipelines == 300.0
      assert bucket.tests == 400.0
      assert bucket.t == "2026-08-30T12:34:00.000000Z"
    end

    test "response_time stays nil when no node timed the minute" do
      a = tenant_node_row("node-a@127.0.0.1", 10, %{latency_samples: 0, latency_avg: 0.0})
      b = tenant_node_row("node-b@127.0.0.1", 40, %{latency_samples: 0, latency_avg: 0.0})

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("response_time", [a, b])
      assert bucket.avg == nil
      assert bucket.p95 == nil
      assert bucket.max == nil
    end

    test "errors_refusals sums both counts across the nodes in a minute" do
      a = tenant_node_row("node-a@127.0.0.1", 10, %{responses_5xx: 7, front_door_refusals: 4})
      b = tenant_node_row("node-b@127.0.0.1", 40, %{responses_5xx: 2, front_door_refusals: 1})

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("errors_refusals", [a, b])
      assert bucket.errors_5xx == 9
      assert bucket.refusals == 5
    end

    test "websocket_throughput sums the nodes' rates for one minute" do
      a =
        tenant_node_row("node-a@127.0.0.1", 10, %{
          ws_messages_c2u: 60,
          ws_messages_u2c: 120,
          ws_bytes_c2u: 6_000,
          ws_bytes_u2c: 6_000
        })

      # A node that booted mid-minute flushed a shorter interval: its rate is
      # its count over ITS seconds, not over the other node's.
      b =
        tenant_node_row("node-b@127.0.0.1", 40, %{
          interval_seconds: 30,
          ws_messages_c2u: 30,
          ws_messages_u2c: 0,
          ws_bytes_c2u: 3_000,
          ws_bytes_u2c: 0
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("websocket_throughput", [a, b])
      assert bucket.messages_per_sec == 4.0
      assert bucket.bytes_per_sec == 300.0
    end

    test "ssl_handshake weights each leg by its own samples and plots the worst p95" do
      a =
        tenant_node_row("node-a@127.0.0.1", 10, %{
          ssl_handshake_samples: 1,
          ssl_handshake_avg: 10_000.0,
          ssl_handshake_p95: 10_000.0,
          upstream_handshake_samples: 0,
          upstream_handshake_avg: 0.0,
          upstream_handshake_p95: 0.0
        })

      b =
        tenant_node_row("node-b@127.0.0.1", 40, %{
          ssl_handshake_samples: 3,
          ssl_handshake_avg: 30_000.0,
          ssl_handshake_p95: 50_000.0,
          upstream_handshake_samples: 2,
          upstream_handshake_avg: 8_000.0,
          upstream_handshake_p95: 9_000.0
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("ssl_handshake", [a, b])
      assert bucket.avg == 25_000.0
      assert bucket.p95 == 50_000.0
      # Node A dialled nothing: its 0µs is not a handshake and weighs nothing.
      assert bucket.upstream_avg == 8_000.0
      assert bucket.upstream_p95 == 9_000.0
    end

    test "rows from different minutes stay separate buckets, oldest first" do
      later = tenant_node_row("node-a@127.0.0.1", 5, %{responses_5xx: 1})
      earlier = %{later | snapshot_at: ~U[2026-08-30 12:33:59.000000Z], responses_5xx: 2}

      assert [first, second] =
               MetricsTab.format_snapshots_as_buckets("errors_refusals", [later, earlier])

      assert {first.t, first.errors_5xx} == {"2026-08-30T12:33:00.000000Z", 2}
      assert {second.t, second.errors_5xx} == {"2026-08-30T12:34:00.000000Z", 1}
    end

    # The node-scoped series have the same multi-node problem as the tenant
    # ones: every node writes its own row per minute.
    defp system_node_row(node, attrs) do
      Map.merge(%{snapshot_at: ~U[2026-08-30 12:34:00.000000Z], node: node}, attrs)
    end

    test "queue_pressure totals each queue across the nodes in a minute" do
      a =
        system_node_row("node-a@127.0.0.1", %{
          inbound_queue_max: 3,
          outbound_http1_queue_max: 2,
          db_traffic_pool_queue_max: 4
        })

      b =
        system_node_row("node-b@127.0.0.1", %{
          inbound_queue_max: 5,
          outbound_http1_queue_max: 0,
          db_traffic_pool_queue_max: 1
        })

      # A backlog is work waiting; the cluster's backlog is the sum of them.
      assert [bucket] = MetricsTab.format_snapshots_as_buckets("queue_pressure", [a, b])
      assert bucket.inbound == 8
      assert bucket.outbound_http1 == 2
      assert bucket.db_traffic == 5
    end

    test "recording_depth totals each buffer across the nodes in a minute" do
      a = system_node_row("node-a@127.0.0.1", %{exchange_depth_max: 10, ws_message_depth_max: 1})
      b = system_node_row("node-b@127.0.0.1", %{exchange_depth_max: 4, ws_message_depth_max: 0})

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("recording_depth", [a, b])
      assert bucket.exchange == 14
      assert bucket.ws_message == 1
    end

    test "held_memory adds the nodes' budgets and counts every refusal" do
      a =
        system_node_row("node-a@127.0.0.1", %{
          held_memory_held_max: 300,
          held_memory_held_avg: 200.0,
          held_memory_limit_min: 1_000,
          held_memory_waiting_max: 4,
          held_memory_timed_out: 2,
          held_memory_line_full: 1
        })

      b =
        system_node_row("node-b@127.0.0.1", %{
          held_memory_held_max: 100,
          held_memory_limit_min: 1_000,
          held_memory_waiting_max: 1,
          held_memory_refused: 3
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("held_memory", [a, b])
      assert bucket.held == 400
      assert bucket.limit == 2_000
      assert bucket.waiting == 5
      assert bucket.refused == 6
    end

    test "held_memory takes a node's peak when it flushed twice in a minute, not their sum" do
      first =
        system_node_row("node-a@127.0.0.1", %{
          held_memory_held_max: 300,
          held_memory_limit_min: 1_000,
          held_memory_waiting_max: 4,
          held_memory_timed_out: 2
        })

      second =
        system_node_row("node-a@127.0.0.1", %{
          held_memory_held_max: 500,
          held_memory_limit_min: 800,
          held_memory_waiting_max: 1,
          held_memory_timed_out: 1
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("held_memory", [first, second])
      assert bucket.held == 500
      assert bucket.limit == 800
      assert bucket.waiting == 4
      # Refusals are each row's own interval: they add up.
      assert bucket.refused == 3
    end

    test "held_memory gaps a minute with the budget off instead of drawing zero" do
      off = system_node_row("node-a@127.0.0.1", %{})

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("held_memory", [off])
      assert is_nil(bucket.held)
      assert is_nil(bucket.limit)
      assert bucket.refused == 0
    end

    test "memory_window reports the most constrained node, never the sum" do
      roomy =
        system_node_row("node-a@127.0.0.1", %{
          memory_available_min: 8_000_000_000,
          h2_window_bytes_min: 4_194_304
        })

      squeezed =
        system_node_row("node-b@127.0.0.1", %{
          memory_available_min: 900_000_000,
          h2_window_bytes_min: 524_288
        })

      # Free RAM does not add up across machines — 8.9 GB available is true of
      # no node, and the node that is actually struggling is the story.
      assert [bucket] = MetricsTab.format_snapshots_as_buckets("memory_window", [roomy, squeezed])
      assert bucket.memory_available == 900_000_000
      assert bucket.h2_window == 524_288
    end

    test "a node with no budget samples does not erase another node's" do
      measured = node_row("node-a@127.0.0.1", %{stream_budget_min: 7_500})
      unmeasured = node_row("node-b@127.0.0.1", %{total_requests: 3})

      assert [bucket] =
               MetricsTab.format_snapshots_as_buckets("stream_budget", [measured, unmeasured])

      assert bucket.budget == 7_500
    end

    # ── Feature 036: instance health ────────────────────────────────────
    #
    # These use plain maps rather than `seed_system_snapshot/1` for the same
    # reason the 035 multi-node tests do: the seed helper derives the row's
    # primary key from `snapshot_at`, so two nodes' rows for the SAME minute
    # collide on the PK and the second insert never lands. Real nodes each mint
    # their own UUIDv7 and never collide. The column names are pinned by the
    # single-row seeded tests elsewhere in this block.

    test "cpu buckets take the busiest node, and stay nil when nobody measured" do
      busy =
        system_node_row("node-a@127.0.0.1", %{
          cpu_normal_avg: 30.0,
          cpu_dirty_cpu_avg: 12.0,
          cpu_dirty_io_avg: 3.0,
          load_per_core_avg: 0.4
        })

      busier =
        system_node_row("node-b@127.0.0.1", %{
          cpu_normal_avg: 55.0,
          cpu_dirty_cpu_avg: 4.0,
          cpu_dirty_io_avg: 1.0,
          load_per_core_avg: 1.7
        })

      # A percentage does not add up across machines — 85% busy is true of no
      # node — and the node that is pegged is the one worth seeing.
      assert [bucket] = MetricsTab.format_snapshots_as_buckets("cpu", [busy, busier])
      assert bucket.normal == 55.0
      assert bucket.dirty_cpu == 12.0
      assert bucket.dirty_io == 3.0
      assert bucket.load_per_core == 1.7
      assert bucket.t == DateTime.to_iso8601(~U[2026-08-30 12:34:00.000000Z])

      assert Enum.sort(Map.keys(bucket)) ==
               Enum.sort([:t, :normal, :dirty_cpu, :dirty_io, :load_per_core])

      # A node that reported nothing must not erase the node that did.
      silent = system_node_row("node-a@127.0.0.1", %{cpu_normal_avg: nil, load_per_core_avg: nil})

      measured =
        system_node_row("node-b@127.0.0.1", %{cpu_normal_avg: 42.0, load_per_core_avg: 2.5})

      assert [partial] = MetricsTab.format_snapshots_as_buckets("cpu", [silent, measured])
      assert partial.normal == 42.0
      assert partial.load_per_core == 2.5

      # Nobody measured: a gap, not a 0% floor the machine never sat at.
      other_silent =
        system_node_row("node-b@127.0.0.1", %{cpu_normal_avg: nil, load_per_core_avg: nil})

      assert [none] = MetricsTab.format_snapshots_as_buckets("cpu", [silent, other_silent])
      assert is_nil(none.normal)
      assert is_nil(none.dirty_cpu)
      assert is_nil(none.dirty_io)
      assert is_nil(none.load_per_core)
    end

    test "reductions buckets add the nodes' rates and divide the sums per request" do
      # 60M over 60s and 30M over 30s: 1M/s each, so the cluster runs 2M/s.
      a =
        system_node_row("node-a@127.0.0.1", %{
          reductions: 60_000_000,
          requests: 2_900,
          interval_seconds: 60
        })

      b =
        system_node_row("node-b@127.0.0.1", %{
          reductions: 30_000_000,
          requests: 100,
          interval_seconds: 30
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("reductions", [a, b])
      assert bucket.per_second == 2_000_000
      # The sums divided — 90M over 3,000 — not the mean of the nodes' ratios,
      # which the quiet node's 300k would drag to 160k.
      assert bucket.per_request == 30_000
      assert bucket.t == DateTime.to_iso8601(~U[2026-08-30 12:34:00.000000Z])
      assert Enum.sort(Map.keys(bucket)) == [:per_request, :per_second, :t]
    end

    test "reductions per request is nil below the request floor" do
      floor = PerformanceMetrics.reductions_min_requests()

      quiet =
        system_node_row("node-a@127.0.0.1", %{
          reductions: 6_000_000,
          requests: floor - 1,
          interval_seconds: 60
        })

      # The rate is still a reading; only the per-request division is not.
      assert [bucket] = MetricsTab.format_snapshots_as_buckets("reductions", [quiet])
      assert bucket.per_second == 100_000
      assert is_nil(bucket.per_request)

      at_floor = %{quiet | requests: floor}
      assert [counted] = MetricsTab.format_snapshots_as_buckets("reductions", [at_floor])
      assert counted.per_request == round(6_000_000 / floor)
    end

    test "reductions from rows that predate the columns are a gap, not an idle cluster" do
      # The columns default to 0, so a row written before them reads 0
      # reductions — and a running node never does no work at all.
      old_a = system_node_row("node-a@127.0.0.1", %{reductions: 0, requests: 0})
      old_b = system_node_row("node-b@127.0.0.1", %{reductions: 0, requests: 0})

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("reductions", [old_a, old_b])
      assert is_nil(bucket.per_second)
      assert is_nil(bucket.per_request)
    end

    test "beam_memory buckets sum across nodes and omit the ceiling" do
      a =
        system_node_row("node-a@127.0.0.1", %{
          beam_memory_total_max: 500_000_000,
          beam_memory_processes_max: 200_000_000,
          beam_memory_binary_max: 60_000_000,
          beam_memory_ets_max: 30_000_000,
          memory_ceiling_bytes: 4_000_000_000
        })

      b =
        system_node_row("node-b@127.0.0.1", %{
          beam_memory_total_max: 300_000_000,
          beam_memory_processes_max: 100_000_000,
          beam_memory_binary_max: 20_000_000,
          beam_memory_ets_max: 5_000_000,
          memory_ceiling_bytes: 8_000_000_000
        })

      # Runtime memory IS additive across nodes: every byte is really held.
      assert [bucket] = MetricsTab.format_snapshots_as_buckets("beam_memory", [a, b])
      assert bucket.total == 800_000_000
      assert bucket.processes == 300_000_000
      assert bucket.binary == 80_000_000
      assert bucket.ets == 35_000_000
      assert bucket.t == DateTime.to_iso8601(~U[2026-08-30 12:34:00.000000Z])

      # The ceiling is recorded per minute but NOT plotted: a multi-gigabyte
      # limit beside a few hundred megabytes of heap owns the axis and flattens
      # every line that moves. It is read off the Instance Health card, where a
      # single reading sits against a single limit.
      assert Map.keys(bucket) |> Enum.sort() == [:binary, :ets, :processes, :t, :total]
    end

    test "ports_processes buckets sum counts across nodes and omit the limits" do
      a =
        system_node_row("node-a@127.0.0.1", %{
          port_count_max: 400,
          port_limit: 65_536,
          socket_ports_max: 310,
          process_count_max: 12_000,
          process_limit: 262_144
        })

      b =
        system_node_row("node-b@127.0.0.1", %{
          port_count_max: 150,
          port_limit: 32_768,
          socket_ports_max: 90,
          process_count_max: 8_000,
          process_limit: 131_072
        })

      assert [bucket] = MetricsTab.format_snapshots_as_buckets("ports_processes", [a, b])
      assert bucket.ports == 550
      assert bucket.sockets == 400
      assert bucket.processes == 20_000
      assert bucket.t == DateTime.to_iso8601(~U[2026-08-30 12:34:00.000000Z])

      # The limits are stored per minute but deliberately NOT plotted: they sit
      # orders of magnitude above the counts (a ~1M process limit against ~900
      # live processes), so sharing an axis with them flattens every line that
      # moves. Headroom is read off the Instance Health card instead.
      assert Map.keys(bucket) |> Enum.sort() == [:ports, :processes, :sockets, :t]
    end

    test "an unknown graph key raises instead of silently reshaping as req/sec" do
      # The old default clause returned requests/sec buckets for ANY key, so a
      # typo produced a plausible-looking wrong chart.
      assert_raise ArgumentError, ~r/unknown timeline graph type/, fn ->
        MetricsTab.format_snapshots_as_buckets("does_not_exist", [])
      end
    end
  end

  describe "page-wide node filter" do
    # Two rows for the SAME minute cannot be seeded (the harness derives the row
    # id from snapshot_at, so they collide on the primary key), so these use
    # distinct minutes — which is also what makes the filtering visible as a
    # change in bucket count.
    defp seed_two_node_history do
      a =
        seed_system_snapshot(%{
          node: "node-a@127.0.0.1",
          snapshot_at: minutes_ago(6),
          inbound_queue_max: 3,
          secure_handshakes: 3
        })

      b =
        seed_system_snapshot(%{
          node: "node-b@127.0.0.1",
          snapshot_at: minutes_ago(4),
          inbound_queue_max: 9,
          secure_handshakes: 40
        })

      MapSet.new([a, b], &DateTime.to_iso8601(&1.snapshot_at))
    end

    # The fixture's minutes, and only those. `PerformanceMetrics` is a global
    # singleton that persists a real snapshot for THIS machine's node on its own
    # connection — outside the sandbox, so the row is committed and visible to
    # the test's query. A tick landing mid-test adds a third minute to the
    # window, and an exact bucket count then fails on a row the test never
    # seeded: CI saw 3 against this fixture's 2. Same root cause as the foreign
    # `timeline:append` handled in `assert_provisional_append/5` below, one layer
    # down — there it was which message you read, here it is which rows the
    # window holds.
    defp seeded_buckets(buckets, seeded) do
      Enum.filter(buckets, &MapSet.member?(seeded, &1.t))
    end

    defp minutes_ago(n) do
      DateTime.utc_now()
      |> DateTime.add(-n * 60, :second)
      |> Map.merge(%{second: 0, microsecond: {0, 0}})
    end

    defp pick_node(view, node) do
      view
      |> element(~s{form[phx-change="switch_metrics_node"]})
      |> render_change(%{"node" => node})
    end

    test "offers every node that wrote a row in the window", %{conn: conn} do
      seed_two_node_history()

      view = mount_metrics_tab(conn)
      render_async(view)

      # No graph selection first: the node list comes from the system table,
      # not from whichever series happens to be charted, or a page-wide control
      # would appear and vanish as the operator flipped graphs.
      assert has_element?(view, ~s{[data-timeline-node-filter]})
      assert has_element?(view, ~s{option[value="node-a@127.0.0.1"]})
      assert has_element?(view, ~s{option[value="node-b@127.0.0.1"]})
    end

    test "lives in the filter panel, not in the timeline header", %{conn: conn} do
      seed_two_node_history()

      view = mount_metrics_tab(conn)
      render_async(view)

      # The timeline component is shared with the search page; a page-wide
      # filter rendered inside it would follow the chart around.
      assert has_element?(view, ~s{[data-palette-section="Filters"] #metrics-node-form})
    end

    test "narrows the chart to the selected node's rows", %{conn: conn} do
      seeded = seed_two_node_history()

      view = mount_metrics_tab(conn)
      render_async(view)

      view |> element(~s{button[phx-value-graph="queue_pressure"]}) |> render_click()
      render_async(view)

      # Pin the graph: the tab's initial load pushes the DEFAULT series first,
      # and an unqualified match would assert against that empty chart.
      assert_push_event(view, "timeline:data", %{graph_type: "queue_pressure", buckets: both})
      assert length(seeded_buckets(both, seeded)) == 2

      pick_node(view, "node-b@127.0.0.1")
      render_async(view)

      assert_push_event(view, "timeline:data", %{graph_type: "queue_pressure", buckets: [only]})
      assert only.inbound == 9
    end

    test "narrows the aggregated tiles, not just the chart", %{conn: conn} do
      seed_two_node_history()

      view = mount_metrics_tab(conn)
      render_async(view)

      # Scoped to the section: the whole-page HTML carries base64 session
      # tokens, so a bare `=~ "43"` matches noise and never fails.
      assert front_doors(view) =~ "43"

      pick_node(view, "node-b@127.0.0.1")
      render_async(view)

      # node-b's 40 alone — a page-wide filter that moved only the chart would
      # leave the cluster total standing under a single node's name.
      assert front_doors(view) =~ "40"
      refute front_doors(view) =~ "43"
    end

    # The Front doors section alone, up to the section that follows it.
    defp front_doors(view) do
      [_, rest] = String.split(render(view), ~s{data-metrics-section="front_doors"}, parts: 2)
      [section | _] = String.split(rest, ~s{data-metrics-section=}, parts: 2)
      section
    end

    test "is hidden when a single node wrote every row", %{conn: conn} do
      seed_system_snapshot(%{
        node: "node-a@127.0.0.1",
        snapshot_at: minutes_ago(5),
        inbound_queue_max: 3
      })

      view = mount_metrics_tab(conn)
      render_async(view)

      # A single-node installation should not carry a control that can only
      # ever have one answer.
      refute has_element?(view, ~s{[data-timeline-node-filter]})
    end

    test "an unknown node from the URL falls back to showing every node", %{conn: conn} do
      seeded = seed_two_node_history()

      view = mount_metrics_tab(conn)
      render_async(view)

      view |> element(~s{button[phx-value-graph="queue_pressure"]}) |> render_click()
      render_async(view)

      assert_push_event(view, "timeline:data", %{graph_type: "queue_pressure", buckets: _})

      pick_node(view, "node-gone@127.0.0.1")
      render_async(view)

      # Filtering to a node that wrote nothing would render an empty page with
      # no way back other than knowing to reset the filter. Both seeded nodes
      # still charting is what "every node" means here; a filter that took the
      # unknown name literally leaves none of them.
      assert_push_event(view, "timeline:data", %{graph_type: "queue_pressure", buckets: buckets})
      assert length(seeded_buckets(buckets, seeded)) == 2
    end
  end

  describe "node filter vs. the node-local live sections" do
    # These sections read THIS node's ETS and registries. They cannot be
    # filtered to another instance, so the page has to say so rather than show
    # one node's numbers under another node's filter.

    defp seed_history_including_this_node do
      seed_system_snapshot(%{
        node: to_string(Node.self()),
        snapshot_at: minutes_ago(6),
        inbound_queue_max: 3
      })

      seed_system_snapshot(%{
        node: "node-far@127.0.0.1",
        snapshot_at: minutes_ago(4),
        inbound_queue_max: 9
      })
    end

    test "the live sections keep rendering, relabelled, under a foreign node",
         %{conn: conn} do
      seed_history_including_this_node()

      view = mount_metrics_tab(conn)
      render_async(view)

      refute has_element?(view, ~s{[data-live-excluded]})
      assert has_element?(view, ~s{[data-source="live"]})

      pick_node(view, "node-far@127.0.0.1")
      render_async(view)

      # Still present — an operator who picked another node for history usually
      # still wants their own pools visible; that comparison is why they opened
      # the picker. Hiding would also read as "no pools".
      assert has_element?(view, ~s{[data-source="live"]})
      assert has_element?(view, ~s{[data-live-excluded]})
      assert has_element?(view, ~s{[data-live-scope-note]})
      assert render(view) =~ "not filtered"
    end

    test "the excluded badge names this node, not the selected one", %{conn: conn} do
      seed_history_including_this_node()

      view = mount_metrics_tab(conn)
      render_async(view)

      pick_node(view, "node-far@127.0.0.1")
      render_async(view)

      # The whole point of the relabel: say WHOSE numbers these are. Naming the
      # selected node would restate the lie the badge exists to prevent.
      assert render(view) =~ to_string(Node.self())
    end

    test "the live values keep full contrast — dimming them would assert stale",
         %{conn: conn} do
      seed_history_including_this_node()

      view = mount_metrics_tab(conn)
      render_async(view)

      pick_node(view, "node-far@127.0.0.1")
      render_async(view)

      # These readings are live and correct; they are simply about a different
      # machine than the filter names. `opacity-*` / `text-gray-400` on the
      # section would say "stale or degraded", which is a different falsehood.
      # This is the obvious wrong fix a later change will drift back to.
      html = render(view)
      section = live_section_html(html)

      refute section =~ "opacity-50"
      refute section =~ "opacity-60"
      refute section =~ "opacity-75"
    end

    test "selecting this node restores the unfiltered live badge", %{conn: conn} do
      seed_history_including_this_node()

      view = mount_metrics_tab(conn)
      render_async(view)

      pick_node(view, "node-far@127.0.0.1")
      render_async(view)
      assert has_element?(view, ~s{[data-live-excluded]})

      pick_node(view, to_string(Node.self()))
      render_async(view)

      refute has_element?(view, ~s{[data-live-excluded]})
      refute has_element?(view, ~s{[data-live-scope-note]})
    end

    # Everything between the Adaptive Systems header and the Pool Statistics
    # header — enough to tell a muted frame from muted numbers.
    defp live_section_html(html) do
      [_, rest] = String.split(html, "Adaptive Systems", parts: 2)
      [section | _] = String.split(rest, "Pool Statistics", parts: 2)
      section
    end
  end

  describe "timeline series selector" do
    test "offers every series", %{conn: conn} do
      view = mount_metrics_tab(conn)

      for {key, _label, _icon} <- MetricsTab.timeline_graphs() do
        assert has_element?(view, "button[phx-value-graph='#{key}']"),
               "expected the timeline selector to offer #{key}"
      end

      assert length(MetricsTab.timeline_graphs()) == 17
    end

    test "every series names its lines in the legend", %{conn: conn} do
      # The legend is rendered per graph in the chart component, which is a
      # separate registration step from the graph list itself — the four 035
      # series shipped without one until this test existed. An unlabelled
      # multi-line chart is unreadable: the colours mean nothing on their own.
      view = mount_metrics_tab(conn)
      render_async(view)

      for {key, label, _icon} <- MetricsTab.timeline_graphs(), key != "requests" do
        view
        |> element(~s{button[phx-value-graph="#{key}"]})
        |> render_click()

        render_async(view)

        assert has_element?(view, ~s{button[data-series="0"]}),
               "#{label} (#{key}) renders no legend"
      end
    end

    test "every series has a caption and a scope" do
      for {key, _label, _icon} <- MetricsTab.timeline_graphs() do
        assert MetricsTab.timeline_caption(key), "#{key} has no caption"
        assert MetricsTab.timeline_scope(key) in [:tenant, :installation]
      end
    end

    test "proxy_overhead follows TLS Handshake, describes the tenant and has a legend",
         %{conn: conn} do
      graphs = MetricsTab.timeline_graphs()
      index = Enum.find_index(graphs, &(elem(&1, 0) == "ssl_handshake"))

      assert {"proxy_overhead", "Proxy Overhead", _icon} = Enum.at(graphs, index + 1)

      caption = MetricsTab.timeline_caption("proxy_overhead")
      assert is_binary(caption) and caption != ""
      assert MetricsTab.timeline_scope("proxy_overhead") == :tenant

      view = mount_metrics_tab(conn)
      render_async(view)

      view
      |> element(~s{button[phx-value-graph="proxy_overhead"]})
      |> render_click()

      render_async(view)

      for series <- ~w(0 1 2) do
        assert has_element?(view, ~s{button[data-series="#{series}"]}),
               "proxy_overhead has no legend entry for series #{series}"
      end

      refute has_element?(view, ~s{button[data-series="3"]})
    end

    test "the 035 series are registered with the scope their signal lives at" do
      keys = Enum.map(MetricsTab.timeline_graphs(), &elem(&1, 0))

      for key <- ~w(queue_pressure pools stream_budget memory_window) do
        assert key in keys, "expected the timeline selector to offer #{key}"
      end

      # RAM, the adaptive window and the queues belong to the node; pools and
      # the stream budget are asked per tenant.
      assert MetricsTab.timeline_scope("queue_pressure") == :installation
      assert MetricsTab.timeline_scope("memory_window") == :installation
      assert MetricsTab.timeline_scope("pools") == :tenant
      assert MetricsTab.timeline_scope("stream_budget") == :tenant
    end

    test "the picker offers the instance-health graphs" do
      graphs = MetricsTab.timeline_graphs()

      # Appended after the 035 series, in this order — the picker reads as a
      # progression from traffic to the machine underneath it. Reductions sit
      # beside CPU: both say how hard the node worked.
      assert [
               {"cpu", "CPU", _},
               {"reductions", "Reductions", _},
               {"beam_memory", "Runtime Memory", _},
               {"ports_processes", "Ports / Processes", _}
             ] = Enum.take(graphs, -4)

      # All of them read per-node columns from the system table: they describe
      # the installation, never the selected tenant.
      for key <- ~w(cpu reductions beam_memory ports_processes) do
        assert MetricsTab.timeline_scope(key) == :installation,
               "#{key} must be installation-scoped"

        caption = MetricsTab.timeline_caption(key)
        assert is_binary(caption) and caption != "", "#{key} has no caption"
      end
    end

    test "the timeline chip says which population the selected graph describes", %{conn: conn} do
      view = mount_metrics_tab(conn)
      render_async(view)

      # Default graph (response_time) is tenant-scoped.
      assert has_element?(view, ~s{[data-timeline-scope="tenant"]})
      refute has_element?(view, ~s{[data-timeline-scope="installation"]})

      view
      |> element(~s{button[phx-value-graph="recording_depth"]})
      |> render_click()

      render_async(view)

      # Recording depth reads the shared buffers — every tenant's rows.
      assert has_element?(view, ~s{[data-timeline-scope="installation"]})
      refute has_element?(view, ~s{[data-timeline-scope="tenant"]})
    end

    test "switching series keeps the tab rendering", %{conn: conn} do
      view = mount_metrics_tab(conn)

      view
      |> element("button[phx-value-graph='recording_depth']")
      |> render_click()

      assert has_element?(view, "#metrics-tab")
    end
  end

  describe "instance health live section (036)" do
    defp push_health(view, tenant, overrides) do
      payload =
        Map.put(
          broadcast_payload(tenant.id, :no_update),
          :instance_health,
          instance_health_payload(overrides)
        )

      send_pool_stats_update(view, payload)
    end

    # Push an instance-health payload and read the card back, retrying when a
    # real `PerformanceMetrics` tick got there first.
    #
    # Same interference the note on assert_provisional_append/4 describes, on
    # the RENDER side: the singleton broadcasts this machine's own health to
    # every `:pool_stats` subscriber, and that message can be processed
    # between our `send_update` and the `render` after it. The card then shows
    # the runner's real CPU and memory instead of the fixture, and an
    # assertion on a fixture value fails. CI caught it on "CPU with no reading
    # yet", where the runner's CPU is available and the fixture's is not.
    # Re-pushing is safe — the payload is idempotent, so a retry costs only
    # the race.
    defp health_html(view, tenant, overrides, marker, tries \\ 5) do
      html = push_health(view, tenant, overrides)

      cond do
        html =~ marker ->
          html

        tries > 1 ->
          health_html(view, tenant, overrides, marker, tries - 1)

        true ->
          flunk("""
          the instance-health card never rendered #{inspect(marker)} — a real
          PerformanceMetrics broadcast won every retry.
          """)
      end
    end

    defp pick_graph(view, graph) do
      view
      |> element(~s{button[phx-value-graph="#{graph}"]})
      |> render_click()
    end

    # `assert_push_event/3` takes the FIRST matching message, and it is not
    # necessarily the one this test caused. `PerformanceMetrics` is a global
    # singleton that broadcasts real pool stats — this machine's instance
    # health included — every 5s to every tenant with a `:pool_stats`
    # subscriber, and a test LiveView subscribes through the GLOBAL
    # StreamBuffer: `server_name/0` reads the process dictionary, which a
    # spawned view does not inherit from the test process. A tick landing
    # mid-test pushes its own provisional bucket, and the assertion then reads
    # the machine instead of the payload under test — CI caught it with
    # sockets 22 against this fixture's 24. Skip the foreign appends.
    defp assert_provisional_append(view, graph, key, expected, tries \\ 5) do
      assert_push_event(view, "timeline:append", %{graph_type: ^graph, bucket: bucket})

      cond do
        Map.get(bucket, key) == expected ->
          assert bucket.provisional == true

        tries > 0 ->
          assert_provisional_append(view, graph, key, expected, tries - 1)

        true ->
          flunk("""
          no timeline:append for #{graph} carried #{key}=#{inspect(expected)}.
          Last bucket seen: #{inspect(bucket)}
          """)
      end
    end

    test "the card reports CPU, memory and ports for this node", %{conn: conn, tenant: tenant} do
      view = mount_metrics_tab(conn)
      render_async(view)

      html = health_html(view, tenant, %{}, "12.4")

      assert html =~ "Instance Health"
      # Named, because behind a load balancer "this instance" is not something
      # an operator can act on.
      assert html =~ to_string(Node.self())

      assert html =~ "12.4"
      assert html =~ "3.1"
      assert html =~ "0.41"
      assert html =~ "container limit"
      assert html =~ "1.6"

      # The port count is not a connection count, and the card has to say so —
      # a TLS connection holds more than one port, so a healthy proxy sits
      # above a 1:1 ratio and would otherwise read as leaking. Matched against
      # whitespace-collapsed HTML: the template formatter is free to wrap the
      # sentence, and a line break mid-phrase is not a missing sentence.
      assert String.replace(html, ~r/\s+/, " ") =~ "more than one port"
    end

    test "the card reports the reduction rate and the cost per request", %{
      conn: conn,
      tenant: tenant
    } do
      view = mount_metrics_tab(conn)
      render_async(view)

      # Read from the render health_html/4 vetted, not a fresh one: a real
      # tick landing in between would put this machine's figures on screen.
      card = view |> health_html(tenant, %{}, "24.3k") |> LazyHTML.from_fragment()

      line = card |> LazyHTML.query("#instance-health-reductions") |> LazyHTML.text()
      assert line =~ "1.2M/s"
      assert line =~ "24.3k"
      assert Enum.empty?(LazyHTML.query(card, "#instance-health-reductions-pending"))
    end

    test "below the request floor the card shows the rate and says why per request is missing",
         %{conn: conn, tenant: tenant} do
      view = mount_metrics_tab(conn)
      render_async(view)

      overrides = %{reductions: %{per_second: 3_456_789, per_request: nil, requests: 12}}
      card = view |> health_html(tenant, overrides, "3.5M") |> LazyHTML.from_fragment()

      assert card |> LazyHTML.query("#instance-health-reductions") |> LazyHTML.text() =~ "3.5M/s"

      assert card |> LazyHTML.query("#instance-health-reductions-pending") |> LazyHTML.text() =~
               "#{PerformanceMetrics.reductions_min_requests()} requests"
    end

    test "with collection off the card shows no reductions line", %{conn: conn, tenant: tenant} do
      view = mount_metrics_tab(conn)
      render_async(view)

      # The CPU figure is the marker that the fixture, not a real tick, is on
      # screen.
      card = view |> health_html(tenant, %{reductions: nil}, "12.4") |> LazyHTML.from_fragment()
      assert Enum.empty?(LazyHTML.query(card, "#instance-health-reductions"))
    end

    test "a host ceiling is labelled as the host's, not a container's", %{
      conn: conn,
      tenant: tenant
    } do
      view = mount_metrics_tab(conn)
      render_async(view)

      assert health_html(
               view,
               tenant,
               %{
                 memory: %{
                   total: 1_000,
                   processes: 100,
                   binary: 100,
                   ets: 100,
                   ceiling_bytes: 8_000_000_000,
                   ceiling_source: :host
                 }
               },
               "host total"
             ) =~ "host total"
    end

    test "CPU with no reading yet says so instead of drawing 0 %", %{conn: conn, tenant: tenant} do
      view = mount_metrics_tab(conn)
      render_async(view)

      pick_graph(view, "cpu")
      render_async(view)

      assert health_html(view, tenant, %{cpu: %{available: false}}, "unavailable") =~
               "unavailable"

      # And no provisional point drawn from it: 0 % would claim an idle node
      # for a minute that was never measured. The node's own health sampler
      # may push a real reading meanwhile (CI saw 98.4 %), so only a point
      # made of the unavailable reading counts.
      for normal <- [nil, 0, +0.0] do
        refute_push_event(view, "timeline:append", %{
          graph_type: "cpu",
          bucket: %{normal: ^normal}
        })
      end
    end

    test "each instance-health graph appends a provisional current-minute point", %{
      conn: conn,
      tenant: tenant
    } do
      view = mount_metrics_tab(conn)
      render_async(view)

      for {graph, key, expected} <- [
            {"cpu", :normal, 12.4},
            {"reductions", :per_request, 24_321},
            {"beam_memory", :binary, 19_255_824},
            {"ports_processes", :sockets, 24}
          ] do
        pick_graph(view, graph)
        render_async(view)

        push_health(view, tenant, %{})

        assert_provisional_append(view, graph, key, expected)
      end
    end

    test "under a foreign node the card stays but its provisional point does not", %{
      conn: conn,
      tenant: tenant
    } do
      seed_history_including_this_node()

      view = mount_metrics_tab(conn)
      render_async(view)

      pick_node(view, "node-far@127.0.0.1")
      render_async(view)

      pick_graph(view, "beam_memory")
      render_async(view)

      push_health(view, tenant, %{})

      # The card describes THIS node's runtime and cannot be filtered to
      # another one, so it keeps rendering — relabelled, not hidden.
      html = render(view)
      assert html =~ "Instance Health"
      assert html =~ "not filtered"

      # But its numbers must not be appended to a chart that is showing a
      # different machine.
      refute_push_event(view, "timeline:append", %{graph_type: "beam_memory"})
    end
  end

  # ── Hosts: per-host summary of recorded connections ───────────────────

  describe "hosts summary" do
    test "lists one row per host with connections, bytes each way and protocols", %{
      conn: conn,
      tenant: tenant
    } do
      create_outbound_connection(tenant, %{
        host: "api.example.test",
        pool_type: :streaming_h2_holder,
        bytes_sent: 2_048,
        bytes_received: 1_048_576
      })

      create_outbound_connection(tenant, %{host: "api.example.test", bytes_sent: 1_024})

      create_inbound_connection(tenant, %{
        connection_type: :passthrough,
        target_host: "vault.example.test",
        bytes_sent: 512,
        bytes_received: 256
      })

      view = mount_metrics_tab(conn)
      render_async(view)

      assert has_element?(view, "#metrics-section-hosts [data-source='recorded']")
      assert has_element?(view, "#hosts-summary-table")

      api = element(view, "#hosts-summary-table [data-row-id='api.example.test']") |> render()
      assert api =~ "api.example.test"
      # Two connections; 3 KB sent to the host, 1 MB back from it.
      assert api =~ ">2<" or api =~ "2\n"
      assert api =~ "3.0 KB"
      assert api =~ "1.0 MB"
      assert api =~ "data-protocol=\"http1\""
      assert api =~ "data-protocol=\"http2\""
      assert api =~ "data-protocol=\"tls\""

      # A tunnel row is already host-facing: 512 B to the host, 256 B back.
      vault = element(view, "#hosts-summary-table [data-row-id='vault.example.test']") |> render()
      assert vault =~ ~r/512 B.*256 B/s
      assert vault =~ "data-protocol=\"passthrough\""
      refute vault =~ "data-protocol=\"tls\""
    end

    test "with nothing recorded the section says so instead of drawing an empty table", %{
      conn: conn
    } do
      view = mount_metrics_tab(conn)
      render_async(view)

      assert element(view, "#metrics-section-hosts") |> render() =~
               "No connections have been recorded in this window."

      refute has_element?(view, "#hosts-summary-table")
    end

    test "the search narrows the rows and lands in the URL", %{conn: conn, tenant: tenant} do
      create_outbound_connection(tenant, %{host: "api.example.test"})
      create_outbound_connection(tenant, %{host: "cdn.example.test"})

      view = mount_metrics_tab(conn)
      render_async(view)

      view
      |> form("#metrics-summary-search-form")
      |> render_change(%{"summary_host" => "cdn"})

      assert has_element?(view, "#hosts-summary-table [data-row-id='cdn.example.test']")
      refute has_element?(view, "#hosts-summary-table [data-row-id='api.example.test']")
      assert_patch(view) =~ "summary_host=cdn"
    end

    test "the search and sort are read back from the URL", %{conn: conn, tenant: tenant} do
      create_outbound_connection(tenant, %{host: "api.example.test", bytes_sent: 10})
      create_outbound_connection(tenant, %{host: "zzz.example.test", bytes_sent: 1})

      PerformanceMetrics.enable()

      {:ok, view, _html} =
        live(
          conn,
          ~p"/monitor?monitor_tab=metrics&summary_host=example&summary_sort=host&summary_sort_dir=asc"
        )

      render_async(view, 5_000)

      render_async(view)

      assert has_element?(view, "#metrics-summary-search-form input[value='example']")

      hosts =
        view
        |> element("#hosts-summary-table")
        |> render()
        |> then(&Regex.scan(~r/id="([a-z]+\.example\.test)"/, &1))
        |> Enum.map(fn [_, host] -> host end)

      assert hosts == ["api.example.test", "zzz.example.test"]
    end

    test "a failed read is a read error, not an empty table", %{conn: conn} do
      # The read cannot be made to fail through the page, so the async result
      # is handed to the component directly.
      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          host_summary: [],
          host_summary_loaded?: false,
          host_summary_failed?: false,
          summary_search: "",
          summary_page: 1,
          pools_per_page: 10
        }
      }

      {:noreply, failed} =
        MetricsTab.handle_async(:load_host_summary, {:ok, {:error, :boom}}, socket)

      assert failed.assigns.host_summary_failed?
      assert failed.assigns.host_summary_loaded?

      # A later successful read clears the flag.
      {:noreply, recovered} =
        MetricsTab.handle_async(:load_host_summary, {:ok, {:ok, []}}, failed)

      refute recovered.assigns.host_summary_failed?

      # And the page draws the two states apart: nothing recorded is the
      # dashed empty state, never the error one.
      view = mount_metrics_tab(conn)
      render_async(view)
      refute has_element?(view, "#metrics-section-hosts [data-host-summary-error]")
      refute has_element?(view, "#metrics-section-hosts [data-host-summary-stale]")
    end

    test "the section's states, in the order the template draws them" do
      row = %{host: "api.example.test"}

      # No tenant beats everything: no read is ever started in that mount.
      assert MetricsTab.host_summary_state(nil, [], false, false) == :no_tenant
      assert MetricsTab.host_summary_state(nil, [row], true, true) == :no_tenant

      assert MetricsTab.host_summary_state("t", [], false, false) == :reading
      assert MetricsTab.host_summary_state("t", [], true, true) == :failed
      assert MetricsTab.host_summary_state("t", [], true, false) == :empty
      assert MetricsTab.host_summary_state("t", [row], true, true) == :stale
      assert MetricsTab.host_summary_state("t", [row], true, false) == :rows
    end

    test "under a filter naming another node the section says it is not filtered", %{
      conn: conn,
      tenant: tenant
    } do
      create_outbound_connection(tenant, %{host: "api.example.test"})
      seed_system_snapshot(%{node: "node-a@127.0.0.1", secure_handshakes: 1})
      seed_system_snapshot(%{node: "node-b@127.0.0.1", secure_handshakes: 1})

      view = mount_metrics_tab(conn)
      render_async(view)

      refute has_element?(view, "#metrics-section-hosts [data-recorded-excluded]")

      view
      |> element("#metrics-node-form")
      |> render_change(%{"node" => "node-b@127.0.0.1"})

      render_async(view)

      assert has_element?(view, "#metrics-section-hosts [data-recorded-excluded]")
      assert has_element?(view, "#metrics-section-hosts [data-recorded-scope-note]")
      # The rows stay: the table covers every instance and says so.
      assert has_element?(view, "#hosts-summary-table [data-row-id='api.example.test']")
    end
  end

  # ── Pipelines section ─────────────────────────────────────────────────

  describe "pipelines section" do
    defp seed_pipeline_snapshot(tenant_id, pipeline_id, attrs) do
      at = DateTime.add(DateTime.utc_now(), -@seed_offset_seconds, :second)

      attrs =
        Map.merge(
          %{
            pipeline_id: pipeline_id,
            node: to_string(Node.self()),
            snapshot_at: at,
            interval_seconds: 60,
            matched: 0,
            failed: 0,
            executions_written: 0,
            request_avg: 0.0,
            request_p95: 0.0,
            response_avg: 0.0,
            response_p95: 0.0
          },
          attrs
        )

      PipelineMetricSnapshot
      |> Ash.Changeset.for_create(:create, attrs)
      |> Ash.Changeset.force_change_attribute(:id, UUIDv7TestHelper.uuid7_from_datetime(at))
      |> Ash.create!(authorize?: false, tenant: tenant_id)
    end

    defp pipeline_tenant_attrs(overrides \\ %{}) do
      Map.merge(
        %{
          total_requests: 200,
          latency_samples: 200,
          pipeline_exchanges: 50,
          pipeline_match_avg: 120.0,
          pipeline_match_p95: 300.0,
          pipeline_request_avg: 4_500.0,
          pipeline_request_p95: 9_000.0,
          pipeline_response_avg: 2_500_000.0,
          pipeline_response_p95: 3_000_000.0,
          pipeline_outbound_avg: 2_200_000.0,
          pipeline_outbound_p95: 2_800_000.0,
          pipeline_reductions_avg: 12_345.0,
          pipeline_reductions_p95: 1_240_000.0,
          pipeline_executions_written: 7
        },
        overrides
      )
    end

    defp pipelines_section(view), do: view |> element("#metrics-section-pipelines") |> render()

    defp tile(view, name),
      do:
        view |> element("#metrics-section-pipelines [data-pipelines-tile='#{name}']") |> render()

    defp table_row_ids(view) do
      view
      |> element("#pipelines-metrics-table")
      |> render()
      |> then(&Regex.scan(~r/data-row-id="([0-9a-f-]{36})"/, &1))
      |> Enum.map(fn [_, id] -> id end)
    end

    test "sits between Speed and Front Doors", %{conn: conn} do
      html = render(mount_metrics_tab(conn))

      positions =
        for section <- ~w(speed pipelines front_doors) do
          {index, _} = :binary.match(html, ~s{data-metrics-section="#{section}"})
          index
        end

      assert positions == Enum.sort(positions)
    end

    test "with no snapshots at all it says 'No data yet' and shows no tiles", %{conn: conn} do
      view = mount_metrics_tab(conn)
      section = pipelines_section(view)

      assert section =~ "No data yet"
      assert has_element?(view, "#metrics-section-pipelines [data-source='aggregated']")
      refute has_element?(view, "#metrics-section-pipelines [data-pipelines-tile]")
    end

    test "a window where no pipeline applied says no activity", %{conn: conn, tenant: tenant} do
      seed_tenant_snapshot(tenant.id, populated_snapshot_attrs())

      view = mount_metrics_tab(conn)
      section = pipelines_section(view)

      assert section =~ "no activity in this window"
      refute section =~ "No data yet"
      assert has_element?(view, "#metrics-section-pipelines [data-pipelines-tile='exchanges']")
    end

    test "the tiles show the seeded pipeline figures", %{conn: conn, tenant: tenant} do
      seed_tenant_snapshot(tenant.id, pipeline_tenant_attrs())

      view = mount_metrics_tab(conn)
      section = pipelines_section(view)

      refute section =~ "No data yet"
      refute section =~ "no activity in this window"

      assert tile(view, "exchanges") =~ "Exchanges with pipelines"
      assert tile(view, "exchanges") =~ ">50<"
      assert tile(view, "exchanges") =~ "25.0 % of requests"

      assert tile(view, "match") =~ "120 µs"
      assert tile(view, "match") =~ "300 µs"
      assert tile(view, "request") =~ "4.5 ms"
      assert tile(view, "request") =~ "9.0 ms"
      assert tile(view, "response") =~ "2.50 s"
      assert tile(view, "response") =~ "3.00 s"
      assert tile(view, "outbound") =~ "2.20 s"
      assert tile(view, "outbound") =~ "2.80 s"
      # A count, not a time.
      assert tile(view, "reductions") =~ "12.3k"
      assert tile(view, "reductions") =~ "1.2M"

      assert tile(view, "executions") =~ "Executions written"
      assert tile(view, "executions") =~ ">7<"
    end

    test "the table names each pipeline and marks one the tenant no longer has", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline =
        AlterneraProxy.PipelineFactory.insert_pipeline(%{
          tenant_id: tenant.id,
          name: "Checkout rewrite"
        })

      gone_id = Ecto.UUID.generate()

      seed_tenant_snapshot(tenant.id, pipeline_tenant_attrs())

      seed_pipeline_snapshot(tenant.id, pipeline.id, %{
        matched: 30,
        failed: 2,
        executions_written: 4,
        request_avg: 1_500.0,
        request_p95: 2_000.0,
        response_avg: 800.0,
        response_p95: 950.0,
        reductions_avg: 9_400.0,
        reductions_p95: 21_000.0,
        async_failed: 3
      })

      seed_pipeline_snapshot(tenant.id, gone_id, %{matched: 5})

      view = mount_metrics_tab(conn)
      render_async(view)

      assert has_element?(view, "#pipelines-metrics-table")
      # Most matched first.
      assert table_row_ids(view) == [pipeline.id, gone_id]

      row =
        view
        |> element("#pipelines-metrics-table [data-row-id='#{pipeline.id}']")
        |> render()

      assert row =~ "Checkout rewrite"

      # One value per column.
      for {col, value} <- [
            {"request-avg", "1.5 ms"},
            {"request-p95", "2.0 ms"},
            {"response-avg", "800 µs"},
            {"response-p95", "950 µs"},
            {"reductions-avg", "9.4k"},
            {"reductions-p95", "21.0k"},
            # Its Async scopes' failed runs, apart from its 2 failed.
            {"async-failed", "3"},
            {"failed", "2"}
          ] do
        assert view
               |> element(
                 "#pipelines-metrics-table [data-row-id='#{pipeline.id}'] [data-col-id='#{col}']"
               )
               |> render() =~ value
      end

      gone =
        view
        |> element("#pipelines-metrics-table [data-row-id='#{gone_id}']")
        |> render()

      assert gone =~ "Deleted pipeline #{String.slice(gone_id, 0, 8)}"
    end

    test "with no per-pipeline rows the table shows its empty state", %{
      conn: conn,
      tenant: tenant
    } do
      seed_tenant_snapshot(tenant.id, pipeline_tenant_attrs())

      view = mount_metrics_tab(conn)
      render_async(view)

      assert has_element?(view, "#metrics-section-pipelines [data-pipelines-empty]")
      refute has_element?(view, "#pipelines-metrics-table")
    end

    test "the search narrows the rows and lands in the URL", %{conn: conn, tenant: tenant} do
      checkout =
        AlterneraProxy.PipelineFactory.insert_pipeline(%{tenant_id: tenant.id, name: "Checkout"})

      auth = AlterneraProxy.PipelineFactory.insert_pipeline(%{tenant_id: tenant.id, name: "Auth"})

      seed_tenant_snapshot(tenant.id, pipeline_tenant_attrs())
      seed_pipeline_snapshot(tenant.id, checkout.id, %{matched: 3})
      seed_pipeline_snapshot(tenant.id, auth.id, %{matched: 9})

      view = mount_metrics_tab(conn)
      render_async(view)

      view
      |> form("#metrics-pipelines-search-form")
      |> render_change(%{"pipelines_name" => "check"})

      assert table_row_ids(view) == [checkout.id]
      assert_patch(view) =~ "pipelines_name=check"
    end

    test "sorting by a column lands in the URL", %{conn: conn, tenant: tenant} do
      checkout =
        AlterneraProxy.PipelineFactory.insert_pipeline(%{tenant_id: tenant.id, name: "Checkout"})

      auth = AlterneraProxy.PipelineFactory.insert_pipeline(%{tenant_id: tenant.id, name: "Auth"})

      seed_tenant_snapshot(tenant.id, pipeline_tenant_attrs())
      seed_pipeline_snapshot(tenant.id, checkout.id, %{matched: 3})
      seed_pipeline_snapshot(tenant.id, auth.id, %{matched: 9})

      view = mount_metrics_tab(conn)
      render_async(view)

      assert table_row_ids(view) == [auth.id, checkout.id]

      view
      |> element("[phx-click='sort_pipelines'][phx-value-field='name']")
      |> render_click(%{"direction" => "desc"})

      assert table_row_ids(view) == [checkout.id, auth.id]
      patch = assert_patch(view)
      assert patch =~ "pipelines_sort=name"
      assert patch =~ "pipelines_sort_dir=desc"
    end

    test "the search and sort are read back from the URL", %{conn: conn, tenant: tenant} do
      checkout =
        AlterneraProxy.PipelineFactory.insert_pipeline(%{
          tenant_id: tenant.id,
          name: "Checkout A"
        })

      other =
        AlterneraProxy.PipelineFactory.insert_pipeline(%{
          tenant_id: tenant.id,
          name: "Checkout B"
        })

      auth = AlterneraProxy.PipelineFactory.insert_pipeline(%{tenant_id: tenant.id, name: "Auth"})

      seed_tenant_snapshot(tenant.id, pipeline_tenant_attrs())
      seed_pipeline_snapshot(tenant.id, checkout.id, %{matched: 9})
      seed_pipeline_snapshot(tenant.id, other.id, %{matched: 1})
      seed_pipeline_snapshot(tenant.id, auth.id, %{matched: 5})

      PerformanceMetrics.enable()

      {:ok, view, _html} =
        live(
          conn,
          ~p"/monitor?monitor_tab=metrics&pipelines_name=checkout&pipelines_sort=matched&pipelines_sort_dir=asc"
        )

      render_async(view, 5_000)

      render_async(view)

      assert has_element?(view, "#metrics-pipelines-search-form input[value='checkout']")
      assert table_row_ids(view) == [other.id, checkout.id]
    end

    test "the Stage overhead Pipelines card says it is the pre-upstream part", %{
      conn: conn,
      tenant: tenant
    } do
      seed_tenant_snapshot(tenant.id, populated_snapshot_attrs())

      speed = mount_metrics_tab(conn) |> element("#metrics-section-speed") |> render()

      assert speed =~ "Pipeline time before the upstream call only"
    end

    test "the Timeouts column shows each pipeline's total, split in its title", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline =
        AlterneraProxy.PipelineFactory.insert_pipeline(%{tenant_id: tenant.id, name: "Slow"})

      seed_tenant_snapshot(tenant.id, pipeline_tenant_attrs())

      seed_pipeline_snapshot(tenant.id, pipeline.id, %{
        matched: 4,
        step_timeouts: [
          %{
            "step_id" => "lookup",
            "plugin" => "request",
            "phase" => "request",
            "stopped_by" => "killed",
            "count" => 2
          },
          %{
            "step_id" => "transform",
            "plugin" => "script",
            "phase" => "response_body",
            "stopped_by" => "stopped",
            "count" => 1
          }
        ]
      })

      view = mount_metrics_tab(conn)
      render_async(view)

      cell =
        view
        |> element(
          "#pipelines-metrics-table [data-row-id='#{pipeline.id}'] [data-col-id='timeouts']"
        )
        |> render()

      assert cell =~ ~r/>\s*3\s*</
      assert cell =~ "Killed by the watchdog: 2 · stopped at its timeout: 1"
    end

    test "the Step timeouts block lists killed and stopped steps in words", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline =
        AlterneraProxy.PipelineFactory.insert_pipeline(%{tenant_id: tenant.id, name: "Slow"})

      seed_tenant_snapshot(tenant.id, pipeline_tenant_attrs())

      seed_pipeline_snapshot(tenant.id, pipeline.id, %{
        matched: 4,
        step_timeouts: [
          %{
            "step_id" => "lookup",
            "plugin" => "request",
            "phase" => "request",
            "stopped_by" => "killed",
            "count" => 2
          },
          %{
            "step_id" => "transform",
            "plugin" => "script",
            "phase" => "response_body",
            "stopped_by" => "stopped",
            "count" => 1
          }
        ]
      })

      view = mount_metrics_tab(conn)
      render_async(view)

      assert has_element?(view, "#metrics-step-timeouts")
      refute has_element?(view, "#metrics-step-timeouts-more")

      killed_id = "step-timeout-#{pipeline.id}-lookup-request-request-killed"
      stopped_id = "step-timeout-#{pipeline.id}-transform-script-response_body-stopped"

      assert has_element?(
               view,
               "#metrics-step-timeouts-table tr#" <> killed_id <> "[data-stopped-by='killed']"
             )

      assert has_element?(
               view,
               "#metrics-step-timeouts-table tr#" <> stopped_id <> "[data-stopped-by='stopped']"
             )

      killed = view |> element("#" <> killed_id) |> render()
      assert killed =~ "Slow"
      assert killed =~ "Killed by the watchdog"
      assert killed =~ ~r/>\s*2\s*</

      stopped = view |> element("#" <> stopped_id) |> render()
      assert stopped =~ "Stopped at its timeout"
      assert stopped =~ "response body"
      assert stopped =~ ~r/>\s*1\s*</

      # Most first.
      rows =
        view
        |> element("#metrics-step-timeouts-table")
        |> render()
        |> then(&Regex.scan(~r/id="(step-timeout-[^"]+)"/, &1))
        |> Enum.map(fn [_, id] -> id end)

      assert rows == [killed_id, stopped_id]
    end

    test "with no step timeouts the Step timeouts block is absent", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline =
        AlterneraProxy.PipelineFactory.insert_pipeline(%{tenant_id: tenant.id, name: "Quick"})

      seed_tenant_snapshot(tenant.id, pipeline_tenant_attrs())
      seed_pipeline_snapshot(tenant.id, pipeline.id, %{matched: 4})

      view = mount_metrics_tab(conn)
      render_async(view)

      assert has_element?(view, "#pipelines-metrics-table")

      assert view
             |> element(
               "#pipelines-metrics-table [data-row-id='#{pipeline.id}'] [data-col-id='timeouts']"
             )
             |> render() =~ ~r/>\s*0\s*</

      refute has_element?(view, "#metrics-step-timeouts")
    end

    test "step_timeout_rows/1 flattens every pipeline's timeouts, most first" do
      rows = [
        %{
          pipeline_id: "p-1",
          name: "Beta",
          step_timeouts: [
            %{step_id: "a", plugin: "script", phase: "request", stopped_by: "stopped", count: 1},
            %{step_id: nil, plugin: nil, phase: nil, stopped_by: "killed", count: 5}
          ]
        },
        %{
          pipeline_id: "p-2",
          name: "Alpha",
          step_timeouts: [
            %{step_id: "b", plugin: "call", phase: "response", stopped_by: "stopped", count: 1}
          ]
        },
        # Read before step timeouts were counted.
        %{pipeline_id: "p-3", name: "Old"}
      ]

      assert [
               %{
                 pipeline_name: "Beta",
                 count: 5,
                 dom_id: "step-timeout-p-1-none-none-none-killed"
               },
               %{
                 pipeline_name: "Alpha",
                 step_id: "b",
                 dom_id: "step-timeout-p-2-b-call-response-stopped"
               },
               %{pipeline_name: "Beta", step_id: "a"}
             ] = MetricsTab.step_timeout_rows(rows)

      assert MetricsTab.step_timeout_rows([]) == []
      assert MetricsTab.step_timeout_phase_label("request_body") == "request body"
      assert MetricsTab.step_timeout_phase_label(nil) == "—"
      assert MetricsTab.step_timeout_stopped_label("killed") == "Killed by the watchdog"
      assert MetricsTab.step_timeout_stopped_label("stopped") == "Stopped at its timeout"
    end

    test "sorting by Timeouts treats a row without the field as none" do
      rows = [
        %{pipeline_id: "a", name: "A", timeouts: 3},
        %{pipeline_id: "b", name: "B"},
        %{pipeline_id: "c", name: "C", timeouts: 1}
      ]

      %{rows: sorted} = MetricsTab.pipelines_page_view(rows, "", :timeouts, :asc, 1, 50)
      assert Enum.map(sorted, & &1.pipeline_id) == ["b", "c", "a"]
    end

    test "pipeline_row_name/2 falls back to a deleted pipeline's short id" do
      id = "0192aaaa-bbbb-7ccc-8ddd-eeeeffff0000"

      row = %{pipeline_id: id, pipeline_name: nil}
      assert MetricsTab.pipeline_row_name(row, %{id => "Named"}) == "Named"
      assert MetricsTab.pipeline_row_name(row, %{}) == "Deleted pipeline 0192aaaa"

      # The name the snapshots recorded, for a pipeline since deleted; the
      # current name wins while it exists.
      recorded = %{row | pipeline_name: "Checkout rewrite"}
      assert MetricsTab.pipeline_row_name(recorded, %{}) == "Checkout rewrite (deleted)"
      assert MetricsTab.pipeline_row_name(recorded, %{id => "Renamed"}) == "Renamed"
    end
  end

  describe "pipeline_cost timeline" do
    test "is offered after Proxy Overhead and describes the tenant" do
      graphs = MetricsTab.timeline_graphs()
      index = Enum.find_index(graphs, &(elem(&1, 0) == "proxy_overhead"))

      assert {"pipeline_cost", "Pipelines", _icon} = Enum.at(graphs, index + 1)

      assert MetricsTab.timeline_caption("pipeline_cost") =~
               "A minute with no such exchange is a gap."

      assert MetricsTab.timeline_scope("pipeline_cost") == :tenant
    end

    test "buckets carry match, request, response and outbound, and gap a minute with no pipeline",
         %{
           tenant: tenant
         } do
      earlier = DateTime.add(DateTime.utc_now(), -300, :second)
      later = DateTime.add(earlier, 120, :second)

      measured =
        seed_tenant_snapshot(tenant.id, %{
          snapshot_at: earlier,
          total_requests: 40,
          pipeline_exchanges: 10,
          pipeline_match_avg: 50.0,
          pipeline_match_p95: 80.0,
          pipeline_request_avg: 1_200.0,
          pipeline_request_p95: 2_400.0,
          pipeline_response_avg: 600.0,
          pipeline_response_p95: 900.0,
          pipeline_outbound_avg: 1_000.0,
          pipeline_outbound_p95: 2_000.0
        })

      idle =
        seed_tenant_snapshot(tenant.id, %{
          snapshot_at: later,
          total_requests: 40,
          pipeline_exchanges: 0
        })

      assert [first, second] =
               MetricsTab.format_snapshots_as_buckets("pipeline_cost", [measured, idle])

      assert first.match == 50.0
      assert first.request == 1_200.0
      assert first.response == 600.0
      assert first.match_p95 == 80.0
      assert first.request_p95 == 2_400.0
      assert first.response_p95 == 900.0
      assert first.outbound == 1_000.0
      assert first.outbound_p95 == 2_000.0

      for key <-
            ~w(match request response outbound match_p95 request_p95 response_p95 outbound_p95)a do
        assert Map.fetch!(second, key) == nil, "#{key} should be nil"
      end
    end

    test "the graph has a legend entry per part", %{conn: conn} do
      view = mount_metrics_tab(conn)
      render_async(view)

      view
      |> element(~s{button[phx-value-graph="pipeline_cost"]})
      |> render_click()

      render_async(view)

      for series <- ~w(0 1 2 3) do
        assert has_element?(view, ~s{button[data-series="#{series}"]})
      end

      refute has_element?(view, ~s{button[data-series="4"]})
    end
  end
end

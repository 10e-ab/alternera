defmodule Alternera.Telemetry.PerformanceMetricsV2Test do
  @moduledoc """
  Feature 033 (T006) — behavior of the reworked aggregator.

  Every test here pins a defect the rework fixes or a capability it adds:

    * (a) the flushed tenant row carries the v2 column set with REAL
      `latency_p50`/`latency_p99` (the tab hardcoded both to 0) and
      `responses_5xx` derived from the new `status_class` metadata;
    * (b) a `system_metric_snapshots` row is written on EVERY flush, even
      with zero traffic — global gauges always have a value, so the
      installation timeline series must never have holes while the node
      runs;
    * (c) installation-global counters live ONLY in that system row. They
      used to be copied verbatim into every tenant's row, so any
      cross-tenant aggregate over-reported them N times;
    * (d) `snapshot_at` is the interval START, not the flush instant —
      the timeline bucketed every minute one interval too late;
    * (e)/(f) the H2 holder/bridge and the new WebSocket events actually
      reach the snapshot;
    * (g) range aggregation exposes sample-weighted percentiles AND the
      worst minute under a distinct `_worst` key, instead of silently
      reporting max-of-p95 as "P95";
    * (h) the recording-buffer depth gauge folds to min/avg/max.

  ONE file, `async: false`: these all drive the singleton GenServer and
  would otherwise contend over its state.
  """
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers

  alias Alternera.Proxy.FlowControl.Config, as: FlowControlConfig
  alias Alternera.Proxy.MemoryPressure
  alias Alternera.Proxy.StreamBudget
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.StreamBuffer
  alias Alternera.StreamTypes
  alias Alternera.Telemetry.InstanceHealth
  alias Alternera.Telemetry.PerformanceMetrics
  alias Alternera.Telemetry.PerformanceMetricSnapshot
  alias Alternera.Telemetry.SystemMetricSnapshot

  @total_request [:alternera, :hot_path, :total_request]
  @checkout [:alternera, :pool, :checkout]
  @ssl_handshake [:alternera, :ssl, :client_handshake]
  @repo_query [:alternera, :repo, :query]
  @traffic_repo_query [:alternera, :traffic_repo, :query]
  @secure_handshake [:alternera, :secure_ingress, :handshake]
  @buffer_depth [:alternera, :recording_buffer, :depth]

  @h2_init [:alternera, :streaming, :h2_holder, :init]
  @h2_init_failed [:alternera, :streaming, :h2_holder, :init_failed]
  @h2_terminate [:alternera, :streaming, :h2_holder, :terminate]
  @h2_stream_open [:alternera, :streaming, :h2_holder, :stream, :open]
  @h2_push_refused [:alternera, :streaming, :h2, :push_promise, :refused]
  @bridge_decided [:alternera, :streaming, :bridge, :decided]
  @bridge_refused [:alternera, :streaming, :bridge, :refused]
  @send_queue_overflow [:alternera, :streaming, :send_queue, :overflow]

  @ws_upgrade_stop [:alternera, :streaming, :websocket, :upgrade, :stop]
  @ws_upgrade_failed [:alternera, :streaming, :websocket, :upgrade, :failed]
  @ws_session_start [:alternera, :streaming, :websocket, :session, :start]
  @ws_session_stop [:alternera, :streaming, :websocket, :session, :stop]
  @ws_message [:alternera, :streaming, :websocket, :message]

  @reverse_accept [:alternera, :reverse_proxy, :accept]
  @reverse_handshake [:alternera, :reverse_proxy, :handshake]
  @reverse_handshake_refused [:alternera, :reverse_proxy, :handshake_refused]
  @tenant_quota [:alternera, :connection_admission, :tenant_quota_exceeded]
  @upstream_handshake [:alternera, :ssl, :upstream_handshake]

  setup do
    PerformanceMetrics.enable()
    PerformanceMetrics.reset()

    # `PerformanceMetrics` is a global GenServer, not sandboxed: left enabled it
    # keeps sampling the accept workers every 500ms for the rest of the suite,
    # and that sample is a call into whatever holds the AcceptWorkerSupervisor
    # name. It killed the readiness probe test's stand-in supervisor. Disabled
    # is the default, so hand it back that way.
    on_exit(&PerformanceMetrics.disable/0)

    %{tenant: create_tenant(%{})}
  end

  # ── harness ───────────────────────────────────────────────────────────

  # The telemetry handler `send`s to the GenServer; a synchronous call
  # afterwards guarantees the mailbox has been drained (FIFO).
  defp sync, do: PerformanceMetrics.get_metrics()

  defp request(tenant_id, opts \\ []) do
    :telemetry.execute(@total_request, %{duration: Keyword.get(opts, :duration, 1_000)}, %{
      tenant_id: tenant_id,
      protocol: Keyword.get(opts, :protocol, :http1),
      status_class: Keyword.get(opts, :status_class, :s2xx)
    })
  end

  # Age the window so `do_flush_to_db`'s "< 1s interval" guard (which
  # never bites in production's 60s cadence) doesn't skip the flush.
  defp age_window(ms) do
    :sys.replace_state(PerformanceMetrics, fn state ->
      %{state | start_time: state.start_time - ms}
    end)
  end

  defp flush!(age_ms \\ 1_100) do
    sync()
    age_window(age_ms)
    assert {:ok, count} = PerformanceMetrics.flush_to_db()
    count
  end

  defp tenant_rows(tenant_id) do
    PerformanceMetricSnapshot
    |> TrafficQuery.all_history("test assertion: every row this flush wrote")
    |> Ash.read!(authorize?: false, tenant: tenant_id)
  end

  defp only_tenant_row(tenant_id) do
    assert [row] = tenant_rows(tenant_id)
    row
  end

  # Sorted, because `List.last/1` on an unsorted read is not "the newest row":
  # Postgres returns heap order, and this file's rolled-back inserts free slots
  # that later inserts reuse, so physical order drifts from insertion order.
  # A row that once escaped the sandbox (see the after_suite hook in
  # test_helper.exs) would otherwise be picked as "the system row" at random.
  defp system_rows do
    SystemMetricSnapshot
    |> Ash.read!(authorize?: false)
    |> Enum.sort_by(& &1.snapshot_at, DateTime)
  end

  defp range, do: [from: minutes_ago(60), to: minutes_ago(-1)]
  defp minutes_ago(n), do: DateTime.add(DateTime.utc_now(), -n * 60, :second)

  # ── (a) v2 tenant row ─────────────────────────────────────────────────

  describe "(a) flush writes one v2 tenant row" do
    test "with real p50/p99 percentiles from the retained samples", %{tenant: tenant} do
      # A spread wide enough that p50 and p99 cannot coincide with avg/max.
      for us <- [100, 200, 300, 400, 500, 600, 700, 800, 900, 100_000] do
        request(tenant.id, duration: us)
      end

      assert flush!() >= 1
      row = only_tenant_row(tenant.id)

      assert row.total_requests == 10
      assert row.latency_samples == 10
      assert row.latency_max == 100_000.0
      assert row.latency_p50 > 0.0
      assert row.latency_p99 > 0.0
      assert row.latency_p50 < row.latency_p95
      assert row.latency_p95 <= row.latency_p99
      assert row.latency_p99 <= row.latency_max
    end

    test "with response-outcome counters derived from status_class", %{tenant: tenant} do
      request(tenant.id, status_class: :s2xx)
      request(tenant.id, status_class: :s2xx)
      request(tenant.id, status_class: :s3xx)
      request(tenant.id, status_class: :s4xx)
      request(tenant.id, status_class: :s5xx)
      request(tenant.id, status_class: :none)

      flush!()
      row = only_tenant_row(tenant.id)

      assert row.total_requests == 6
      assert row.responses_2xx == 2
      assert row.responses_3xx == 1
      assert row.responses_4xx == 1
      assert row.responses_5xx == 1
    end

    test "with the per-protocol split", %{tenant: tenant} do
      request(tenant.id, protocol: :http1)
      request(tenant.id, protocol: :http2)
      request(tenant.id, protocol: :http2)

      flush!()
      row = only_tenant_row(tenant.id)

      assert row.http1_requests == 1
      assert row.http2_requests == 2
      assert row.total_requests == row.http1_requests + row.http2_requests
    end

    test "carries no structurally-zero legacy columns", %{tenant: tenant} do
      request(tenant.id)
      flush!()
      row = only_tenant_row(tenant.id)

      # Every one of these was fed by an emitter deleted in 023/024.
      for dead <- [
            :idle_timeouts,
            :connections_closed,
            :http2_connections_created,
            :http2_fallbacks,
            :stream_budget_exhausted,
            :total_overhead_avg,
            :h1_overhead_avg,
            :h2_hpax_decode_avg,
            :h2_upstream_call_avg,
            :overhead_request_prep_avg,
            :overhead_response_send_avg,
            :h1_response_time_avg
          ] do
        refute Map.has_key?(row, dead),
               "v2 snapshot still carries the dead column #{inspect(dead)}"
      end
    end

    test "no row is written for a tenant with no samples", %{tenant: tenant} do
      other = create_tenant(%{})
      request(tenant.id)

      flush!()

      assert tenant_rows(other.id) == []
    end
  end

  # ── (b) system row on every flush ─────────────────────────────────────

  describe "(b) system snapshot" do
    test "exactly one row per flush even with zero traffic" do
      before = length(system_rows())

      flush!()

      rows = system_rows()
      assert length(rows) == before + 1

      row = List.last(rows)
      assert row.node == to_string(Node.self())
      assert row.interval_seconds >= 1
    end

    test "a second flush adds exactly one more row" do
      flush!()
      after_first = length(system_rows())

      PerformanceMetrics.reset()
      flush!()

      assert length(system_rows()) == after_first + 1
    end
  end

  # ── (c) global counters are not duplicated per tenant ─────────────────

  describe "(c) global counters live only in the system row" do
    test "db queue and secure-ingress counters never reach a tenant row", %{tenant: tenant} do
      request(tenant.id)

      :telemetry.execute(@repo_query, %{queue_time: 5_000_000}, %{})
      :telemetry.execute(@secure_handshake, %{duration: 3_000}, %{success: true})
      :telemetry.execute(@secure_handshake, %{duration: 9_000}, %{success: true})

      flush!()

      row = only_tenant_row(tenant.id)

      for global <- [
            :db_queue_avg,
            :db_queue_p95,
            :db_queue_max,
            :db_queue_samples,
            :secure_handshakes,
            :secure_refusals,
            :admission_rejected
          ] do
        refute Map.has_key?(row, global),
               "installation-global #{inspect(global)} must not be a per-tenant column"
      end

      system = List.last(system_rows())
      assert system.secure_handshakes == 2
      assert system.secure_handshake_avg > 0.0
      assert system.db_queue_samples >= 1
    end

    test "two tenants do not each get a copy of the global counters", %{tenant: tenant} do
      other = create_tenant(%{})
      request(tenant.id)
      request(other.id)

      :telemetry.execute(@secure_handshake, %{duration: 1_000}, %{success: true})

      before = length(system_rows())
      flush!()

      # One system row for the flush, whatever the tenant count. Counted as a
      # delta rather than an absolute: the singleton's own periodic flush also
      # writes into this (shared, non-async) sandbox connection, so an absolute
      # count pins the timer's cadence instead of the behavior under test.
      assert length(system_rows()) == before + 1
      assert List.last(system_rows()).secure_handshakes == 1
    end
  end

  # ── (c2) reverse-proxy attribution split (contract AMENDMENT 4) ───────

  describe "(c2) reverse proxy splits across the two tables by what is knowable" do
    test "a completed handshake is the tenant's; accepts and refusals are not", %{tenant: tenant} do
      :telemetry.execute(@reverse_accept, %{count: 1}, %{})
      :telemetry.execute(@reverse_handshake_refused, %{count: 1}, %{reason: :no_sni_match})

      # Two completed handshakes for this tenant's sites.
      :telemetry.execute(@reverse_handshake, %{duration: 4_000}, %{
        sni: "a.example.com",
        site_id: Ecto.UUID.generate(),
        tenant_id: tenant.id,
        alpn: "h2"
      })

      :telemetry.execute(@reverse_handshake, %{duration: 8_000}, %{
        sni: "b.example.com",
        site_id: Ecto.UUID.generate(),
        tenant_id: tenant.id,
        alpn: "http/1.1"
      })

      flush!()

      row = only_tenant_row(tenant.id)
      assert row.reverse_handshakes == 2
      assert row.reverse_handshake_avg == 6_000.0
      assert row.reverse_handshake_p95 > 0.0

      system = List.last(system_rows())
      assert system.reverse_accepts == 1
      assert system.reverse_handshake_refusals == 1

      # The handshake count MUST NOT also sit on the system row: that is the
      # N-times-over-reporting defect this feature exists to kill.
      refute Map.has_key?(system, :reverse_handshakes)
      refute Map.has_key?(system, :reverse_handshake_avg)
    end

    test "a handshake without a tenant_id is dropped, not spread", %{tenant: tenant} do
      request(tenant.id)
      :telemetry.execute(@reverse_handshake, %{duration: 4_000}, %{sni: "x", alpn: "h2"})

      flush!()

      assert only_tenant_row(tenant.id).reverse_handshakes == 0
    end

    test "a tenant hitting its connection quota is counted against it", %{tenant: tenant} do
      # Emitted since before this feature and consumed by nobody, so a tenant
      # at max_concurrent_connections was invisible in every view.
      :telemetry.execute(@tenant_quota, %{count: 1}, %{
        tenant_id: tenant.id,
        current: 10,
        limit: 10
      })

      :telemetry.execute(@tenant_quota, %{count: 1}, %{
        tenant_id: tenant.id,
        current: 10,
        limit: 10
      })

      flush!()

      assert only_tenant_row(tenant.id).tenant_quota_rejections == 2
    end
  end

  # ── (c4) WebSocket upgrades count as requests (AMENDMENT 6) ───────────

  describe "(c4) a WebSocket upgrade is a request" do
    test "a 101 counts toward total_requests and lands in 1xx, not 2xx", %{tenant: tenant} do
      :telemetry.execute(@total_request, %{duration: 3_000}, %{
        tenant_id: tenant.id,
        protocol: :http1,
        status_class: :s1xx
      })

      flush!()

      row = only_tenant_row(tenant.id)
      assert row.total_requests == 1
      assert row.http1_requests == 1
      assert row.responses_1xx == 1

      # The whole point of a separate class: "successful exchanges" must not
      # quietly absorb upgrades.
      assert row.responses_2xx == 0
    end

    test "a refused upgrade counts as the status it actually returned",
         %{tenant: tenant} do
      :telemetry.execute(@total_request, %{duration: 900}, %{
        tenant_id: tenant.id,
        protocol: :http1,
        status_class: :s4xx
      })

      flush!()

      row = only_tenant_row(tenant.id)
      assert row.total_requests == 1
      assert row.responses_4xx == 1
      assert row.responses_1xx == 0
    end
  end

  # ── (c3) TLS handshakes, both legs (contract AMENDMENT 5) ─────────────

  describe "(c3) inbound and outbound TLS handshakes are separate metrics" do
    test "the two legs land in different columns and do not mix", %{tenant: tenant} do
      # Inbound: the CONNECT interception handshake with the client.
      :telemetry.execute(@ssl_handshake, %{duration: 2_000}, %{tenant_id: tenant.id})

      # Outbound: the proxy dialling an upstream.
      :telemetry.execute(@upstream_handshake, %{duration_us: 10_000}, %{
        tenant_id: tenant.id,
        host: "up.example.com",
        port: 443,
        protocol: :http1
      })

      :telemetry.execute(@upstream_handshake, %{duration_us: 20_000}, %{
        tenant_id: tenant.id,
        host: "up.example.com",
        port: 443,
        protocol: :http2
      })

      flush!()

      row = only_tenant_row(tenant.id)

      assert row.ssl_handshake_samples == 1
      assert row.ssl_handshake_avg == 2_000.0

      assert row.upstream_handshake_samples == 2
      assert row.upstream_handshake_avg == 15_000.0
      assert row.upstream_handshake_p95 > 0.0
    end

    test "a range aggregate exposes the outbound leg with its worst minute",
         %{tenant: tenant} do
      :telemetry.execute(@upstream_handshake, %{duration_us: 8_000}, %{tenant_id: tenant.id})
      flush!()

      metrics =
        PerformanceMetrics.get_metrics_for_tenant(tenant.id,
          from: DateTime.add(DateTime.utc_now(), -3600, :second)
        )

      assert metrics.upstream_handshake_samples == 1
      assert metrics.upstream_handshake_avg == 8_000.0
      assert Map.has_key?(metrics, :upstream_handshake_p95_worst)
    end
  end

  # ── (d) snapshot_at is the interval start ─────────────────────────────

  describe "(d) snapshot_at semantics" do
    test "stamps the START of the interval, not the flush instant", %{tenant: tenant} do
      request(tenant.id)
      sync()

      # A five-second window: snapshot_at must land ~5s in the past.
      age_window(5_000)
      flush_moment = DateTime.utc_now()
      assert {:ok, _} = PerformanceMetrics.flush_to_db()

      row = only_tenant_row(tenant.id)
      lag_ms = DateTime.diff(flush_moment, row.snapshot_at, :millisecond)

      assert lag_ms >= 4_000,
             "snapshot_at is #{lag_ms}ms before the flush — expected ~5000ms (interval start)"

      assert lag_ms <= 7_000

      assert DateTime.compare(List.last(system_rows()).snapshot_at, row.snapshot_at) == :eq
    end
  end

  # ── (e) HTTP/2 counters ───────────────────────────────────────────────

  describe "(e) HTTP/2 outbound counters" do
    test "aggregate from the streaming h2_holder and bridge events", %{tenant: tenant} do
      request(tenant.id)
      meta = %{tenant_id: tenant.id, host: "h2.example", port: 443, scheme: :https}

      :telemetry.execute(@h2_init, %{system_time: 1}, meta)
      :telemetry.execute(@h2_init, %{system_time: 1}, meta)
      :telemetry.execute(@h2_init_failed, %{system_time: 1}, Map.put(meta, :reason, :timeout))
      :telemetry.execute(@h2_terminate, %{system_time: 1}, Map.put(meta, :open_streams, 0))
      :telemetry.execute(@h2_stream_open, %{system_time: 1}, meta)
      :telemetry.execute(@h2_stream_open, %{system_time: 1}, meta)
      :telemetry.execute(@h2_stream_open, %{system_time: 1}, meta)
      :telemetry.execute(@h2_push_refused, %{count: 1}, meta)
      :telemetry.execute(@bridge_decided, %{system_time: 1}, meta)
      :telemetry.execute(@bridge_refused, %{system_time: 1}, Map.put(meta, :reason, :not_allowed))
      :telemetry.execute(@send_queue_overflow, %{system_time: 1, bytes_queued: 10}, meta)

      flush!()
      row = only_tenant_row(tenant.id)

      assert row.h2_connections_opened == 2
      assert row.h2_connection_failures == 1
      assert row.h2_connections_closed == 1
      assert row.h2_streams_opened == 3
      assert row.h2_streams_refused == 1
      assert row.h2_bridge_allowed == 1
      assert row.h2_bridge_refused == 1
      assert row.h2_send_queue_overflows == 1
    end
  end

  # ── (f) WebSocket counters ────────────────────────────────────────────

  describe "(f) WebSocket counters" do
    test "aggregate sessions, upgrade latency, messages and bytes", %{tenant: tenant} do
      request(tenant.id)
      base = %{tenant_id: tenant.id}

      :telemetry.execute(
        @ws_upgrade_stop,
        %{duration_us: 2_000},
        Map.put(base, :direction_mode, :forward)
      )

      :telemetry.execute(
        @ws_upgrade_stop,
        %{duration_us: 6_000},
        Map.put(base, :direction_mode, :forward)
      )

      :telemetry.execute(
        @ws_upgrade_failed,
        %{duration_us: 1_000},
        Map.merge(base, %{reason: :invalid_ws_request, status: 400})
      )

      :telemetry.execute(@ws_session_start, %{system_time: 1}, Map.put(base, :session_id, "s1"))
      :telemetry.execute(@ws_session_start, %{system_time: 1}, Map.put(base, :session_id, "s2"))

      :telemetry.execute(
        @ws_session_stop,
        %{duration_us: 500_000, bytes_c2u: 120, bytes_u2c: 340},
        Map.merge(base, %{session_id: "s1", close_reason: :client_close})
      )

      :telemetry.execute(@ws_message, %{count: 1, bytes: 11}, Map.put(base, :direction, :c2u))
      :telemetry.execute(@ws_message, %{count: 1, bytes: 22}, Map.put(base, :direction, :c2u))
      :telemetry.execute(@ws_message, %{count: 1, bytes: 33}, Map.put(base, :direction, :u2c))

      flush!()
      row = only_tenant_row(tenant.id)

      assert row.ws_sessions_opened == 2
      assert row.ws_sessions_closed == 1
      assert row.ws_upgrade_failures == 1
      assert row.ws_upgrade_samples == 2
      assert row.ws_upgrade_avg == 4_000.0
      assert row.ws_upgrade_p95 > 0.0
      assert row.ws_messages_c2u == 2
      assert row.ws_messages_u2c == 1
      # Bytes come from the session summary, which is authoritative: it counts
      # every relayed byte, including frames the recorder never sees.
      assert row.ws_bytes_c2u == 120
      assert row.ws_bytes_u2c == 340
    end
  end

  # ── (g) range aggregation ─────────────────────────────────────────────

  describe "(g) range aggregate over persisted rows" do
    setup %{tenant: tenant} do
      # Two minutes with very different sample weights. A naive average
      # would report 550µs; the sample-weighted one reports ~110µs.
      seed_snapshot!(tenant.id, %{
        total_requests: 90,
        latency_samples: 90,
        latency_avg: 100.0,
        latency_p50: 90.0,
        latency_p95: 100.0,
        latency_p99: 110.0,
        latency_max: 120.0
      })

      seed_snapshot!(tenant.id, %{
        total_requests: 10,
        latency_samples: 10,
        latency_avg: 1_000.0,
        latency_p50: 900.0,
        latency_p95: 1_000.0,
        latency_p99: 1_100.0,
        latency_max: 1_200.0
      })

      :ok
    end

    test "returns sample-weighted percentiles as the headline", %{tenant: tenant} do
      agg =
        PerformanceMetrics.get_metrics_for_tenant(tenant.id, range() ++ [include_current: false])

      assert agg.total_requests == 100
      assert agg.latency_samples == 100

      # (100*90 + 1000*10)/100 = 190
      assert_in_delta agg.latency_avg, 190.0, 0.01
      # (90*90 + 900*10)/100 = 171
      assert_in_delta agg.latency_p50, 171.0, 0.01
      # (100*90 + 1000*10)/100 = 190
      assert_in_delta agg.latency_p95, 190.0, 0.01
      # (110*90 + 1100*10)/100 = 209
      assert_in_delta agg.latency_p99, 209.0, 0.01
    end

    test "exposes the worst minute under a distinct _worst key", %{tenant: tenant} do
      agg =
        PerformanceMetrics.get_metrics_for_tenant(tenant.id, range() ++ [include_current: false])

      assert agg.latency_p50_worst == 900.0
      assert agg.latency_p95_worst == 1_000.0
      assert agg.latency_p99_worst == 1_100.0
      assert agg.latency_max == 1_200.0

      # The defect this replaces: the headline used to BE the worst minute.
      refute agg.latency_p95 == agg.latency_p95_worst
    end

    test "p50 and p99 are present (the tab used to hardcode them to zero)", %{tenant: tenant} do
      agg =
        PerformanceMetrics.get_metrics_for_tenant(tenant.id, range() ++ [include_current: false])

      assert Map.has_key?(agg, :latency_p50)
      assert Map.has_key?(agg, :latency_p99)
      assert Map.has_key?(agg, :checkout_p50)
      assert agg.latency_p50 > 0.0
      assert agg.latency_p99 > 0.0
    end
  end

  # ── (h) recording-buffer depth gauge ──────────────────────────────────

  describe "(h) recording pipeline gauges" do
    test "the depth gauge folds to min/avg/max per buffer in the system row" do
      # The live `RecordingBufferDepth` sampler emits a depth-0 gauge for every
      # buffer once a second, and this window is milliseconds wide: one landing
      # inside it folds a 0 into the min. Suspend the sampler for the duration
      # rather than loosening the assertion to `<=`. Resumed in on_exit, where
      # the queued tick it then processes lands outside any test's window (the
      # next test's setup resets the accumulator).
      if pid = Process.whereis(Alternera.Telemetry.RecordingBufferDepth) do
        :sys.suspend(pid)
        on_exit(fn -> :sys.resume(pid) end)
      end

      # The window has to START after the suspension. `setup` reset the
      # accumulator a moment ago, and the sampler ticks once a second, so a
      # tick landing in that gap folded a depth-0 gauge into the min — which
      # is precisely how this test failed intermittently under a loaded full
      # run (`exchange_depth_min` came back 0). Resetting here discards
      # anything the sampler managed to emit before it was stopped.
      PerformanceMetrics.reset()

      for depth <- [2, 8, 5] do
        :telemetry.execute(
          @buffer_depth,
          %{queued: depth, mailbox: 0, depth: depth},
          %{buffer: :exchange_buffer}
        )
      end

      :telemetry.execute(
        @buffer_depth,
        %{queued: 1, mailbox: 0, depth: 1},
        %{buffer: :websocket_message_buffer}
      )

      :telemetry.execute([:alternera, :exchange_buffer, :error], %{count: 1}, %{
        error_type: :insert_failed
      })

      flush!()
      row = List.last(system_rows())

      assert row.exchange_depth_min == 2
      assert row.exchange_depth_max == 8
      assert_in_delta row.exchange_depth_avg, 5.0, 0.01
      assert row.ws_message_depth_max == 1
      assert row.recording_errors == 1
    end
  end

  # ── other kept behavior ───────────────────────────────────────────────

  describe "kept behavior" do
    test "hold_metrics still writes the row but does not reset the window", %{tenant: tenant} do
      # `hold_metrics` exists so a load-test run can accumulate in memory
      # across flush intervals and still have `report/0` show the whole run.
      # Its contract is "save to the DB, don't reset" — a flush that skipped
      # the write would lose the run's history, and one that reset would
      # defeat the hold.
      request(tenant.id)
      PerformanceMetrics.hold_metrics()

      try do
        assert flush!() >= 1
        assert [_row] = tenant_rows(tenant.id)

        # The window survived the flush: a second flush sees the SAME sample
        # again (that is what "accumulate" means here), so the tenant is still
        # considered to have data.
        assert flush!() >= 1
        assert length(tenant_rows(tenant.id)) == 2
      after
        PerformanceMetrics.release_metrics()
      end
    end

    test "releasing the hold restores reset-on-flush", %{tenant: tenant} do
      request(tenant.id)
      PerformanceMetrics.hold_metrics()
      PerformanceMetrics.release_metrics()

      assert flush!() >= 1
      assert length(tenant_rows(tenant.id)) == 1

      # Window was reset, so the next flush writes nothing for this tenant.
      # Its count is not asserted: it is every tenant's, and other tests'
      # telemetry reaches the singleton between the two flushes.
      flush!()
      assert length(tenant_rows(tenant.id)) == 1
    end

    test "checkout and TLS handshake samples reach the tenant row", %{tenant: tenant} do
      request(tenant.id)

      :telemetry.execute(@checkout, %{duration: 700}, %{
        tenant_id: tenant.id,
        host: "up.example",
        port: 443
      })

      :telemetry.execute(@ssl_handshake, %{duration: 4_200}, %{
        tenant_id: tenant.id,
        host: "up.example",
        port: 443,
        success: true
      })

      flush!()
      row = only_tenant_row(tenant.id)

      assert row.checkout_samples == 1
      assert row.checkout_avg == 700.0
      assert row.ssl_handshake_samples == 1
      assert row.ssl_handshake_avg == 4_200.0
    end
  end

  # ── DB pool saturation ────────────────────────────────────────────────

  describe "db pool saturation" do
    test "a checkout dropped from the queue is counted, per repo" do
      # db_connection keeps the meter when a checkout is dropped, so Ecto
      # still emits the query event — with an error result and no query_time.
      # That event is the ONLY observable trace of shed work; before this it
      # was indistinguishable from a fast successful query.
      timeout = %DBConnection.ConnectionError{
        message: "connection not available",
        reason: :queue_timeout
      }

      :telemetry.execute(@repo_query, %{queue_time: 10_000_000}, %{result: {:error, timeout}})

      :telemetry.execute(@traffic_repo_query, %{queue_time: 10_000_000}, %{
        result: {:error, timeout}
      })

      :telemetry.execute(@traffic_repo_query, %{queue_time: 10_000_000}, %{
        result: {:error, timeout}
      })

      # A healthy query on the same repo must not count.
      :telemetry.execute(@traffic_repo_query, %{queue_time: 500}, %{result: {:ok, %{}}})

      flush!()

      system = List.last(system_rows())
      assert system.db_main_queue_timeouts == 1
      assert system.db_traffic_queue_timeouts == 2
    end

    test "traffic-repo queue time is tracked separately from the combined series" do
      # The combined db_queue_* series mixes in main-repo queries, which
      # dilutes exactly the signal a saturated recording pool produces.
      :telemetry.execute(@repo_query, %{queue_time: 1_000}, %{result: {:ok, %{}}})
      :telemetry.execute(@traffic_repo_query, %{queue_time: 8_000_000}, %{result: {:ok, %{}}})

      flush!()

      system = List.last(system_rows())
      # The combined series also picks up this test's own main-repo queries,
      # which is precisely the dilution the split exists to avoid — assert the
      # relationship, not an exact count.
      assert system.db_queue_samples > system.db_traffic_queue_samples

      # Not an exact count either: the recording buffers and the WebSocket
      # session-stat sweeper write to the traffic repo on their own timers,
      # from processes this test does not own, and every one of those emits
      # this event. What the split has to guarantee is that the traffic
      # sample landed in the traffic series — pinned by the max below — and
      # that the cheap main-repo query did not.
      assert system.db_traffic_queue_samples >= 1
      # The traffic-only max is the traffic sample, not the cheap main query.
      assert system.db_traffic_queue_max > system.db_traffic_queue_avg / 2
      assert system.db_traffic_queue_max >= 8_000.0
    end

    test "the traffic pool checkout backlog reaches the snapshot" do
      # Sampled every 500ms by :sample_queues; folded into the window so the
      # backlog survives past the in-memory 60s history.
      :sys.replace_state(PerformanceMetrics, fn state ->
        update_in(state.metrics.system.db_traffic_pool_queue, fn gauge ->
          %{gauge | min: 0, max: 12, sum: 18, count: 3}
        end)
      end)

      flush!()

      system = List.last(system_rows())
      assert system.db_traffic_pool_queue_max == 12
      assert system.db_traffic_pool_queue_avg == 6.0
    end
  end

  # ── 035: node-scoped gauges (contracts/sampling_behavior.md S1, S2) ────

  describe "(i) the 500ms queue sample folds every node gauge" do
    setup [:quiesce_queue_sampler]

    test "one tick folds the inbound, outbound and DB queue depths" do
      tick_queue_sample()

      system = system_window()

      # Values are all-but-certainly 0 on an idle test node — what matters is
      # that each gauge was SAMPLED, so a quiet minute persists as a measured
      # zero rather than as "no data".
      for gauge <- [
            :inbound_queue,
            :outbound_http1_queue,
            :outbound_http2_streams,
            :db_main_pool_queue,
            :db_traffic_pool_queue
          ] do
        assert system[gauge].count > 0, "#{gauge} was not sampled by the tick"
      end
    end

    test "the effective H2 inbound window is sampled" do
      tick_queue_sample()

      system = system_window()

      assert system.h2_window_bytes.count > 0
      assert system.h2_window_bytes.max == FlowControlConfig.effective_window_bytes()
    end

    test "available RAM folds once MemoryPressure has polled" do
      put_system_memory({3_000_000, 8_000_000})

      tick_queue_sample()

      system = system_window()

      assert system.memory_available.count > 0
      assert system.memory_available.max >= 3_000_000
      assert system.memory_total_bytes > 0
    end
  end

  describe "(j) the pre-first-poll memory sentinel is skipped" do
    setup [:quiesce_queue_sampler]

    test "a {0, 0} reading contributes no sample" do
      put_system_memory({0, 0})

      tick_queue_sample()

      system = system_window()

      # Folding the sentinel would record "0 bytes available" — an OOM claim
      # for every minute between boot and MemoryPressure's first poll.
      assert system.memory_available.count == 0
      assert system.h2_window_bytes.count > 0, "the window is still sampled"
    end

    test "an interval of only sentinel readings writes nil, not zero" do
      put_system_memory({0, 0})
      tick_queue_sample()

      flush!()

      row = List.last(system_rows())
      assert is_nil(row.memory_available_min)
      assert row.memory_available_avg == 0.0
    end
  end

  # ── 035: tenant-scoped gauges (S3, S4, S5) ────────────────────────────

  describe "(k) the 5s pool/budget sample folds per tenant without a subscriber" do
    test "a tenant holding stream claims gets its budget gauges folded", %{tenant: tenant} do
      seed_stream_claims(tenant.id, 7)

      tick_pool_stats()

      window = tenant_window(tenant.id)
      assert window, "no window was created for a tenant with active claims"
      assert window.stream_budget_active.max == 7
      assert window.stream_budget_budget.count > 0
    end

    test "no monitor tab is needed — the fold runs ahead of the subscriber check",
         %{tenant: tenant} do
      # Nobody is watching this tenant, so the BROADCAST is skipped. History
      # must not be: an incident nobody had open still has to be diagnosable.
      tenant_id_str = Ecto.UUID.cast!(tenant.id)
      refute tenant_id_str in StreamBuffer.get_tenants_with_active_subscribers(:pool_stats)

      seed_stream_claims(tenant.id, 2)
      tick_pool_stats()

      assert tenant_window(tenant.id).stream_budget_active.max == 2
    end

    test "a tenant with nothing to sample folds nothing", %{tenant: tenant} do
      tick_pool_stats()

      # Folding zeros would defeat empty_window? and mint a row per minute for
      # every tenant that ever existed.
      refute tenant_window(tenant.id)
    end

    test "a disabled aggregator with nobody watching samples nothing at all",
         %{tenant: tenant} do
      seed_stream_claims(tenant.id, 4)
      PerformanceMetrics.disable()

      tick_pool_stats()

      # Sampling walks the pool registries and calls every H2 holder. An
      # operator who turned metrics off gets none of that, and neither does the
      # rest of the test suite — this tick runs every 5s for the whole run.
      assert :sys.get_state(PerformanceMetrics).metrics.tenants == %{}
    end
  end

  describe "(l) empty_window? understands gauges" do
    test "gauge-only activity is not an empty window — the row is written", %{tenant: tenant} do
      seed_stream_claims(tenant.id, 5)
      tick_pool_stats()

      flush!()

      row = only_tenant_row(tenant.id)
      assert row.stream_budget_active_max == 5
      assert row.total_requests == 0
    end

    test "a fully idle tenant still writes no row", %{tenant: tenant} do
      tick_pool_stats()

      flush!()

      assert tenant_rows(tenant.id) == []
    end
  end

  # ── 035: live broadcast payload (S9, S10) ─────────────────────────────

  describe "(m) the live payload carries the folded node queues" do
    setup [:quiesce_queue_sampler]

    test "the broadcast payload's system slice exposes every queue gauge", %{tenant: tenant} do
      tenant_id_str = Ecto.UUID.cast!(tenant.id)
      stream = StreamTypes.pool_stats(tenant_id_str)
      StreamBuffer.subscribe([stream], self(), active_tab: "metrics")
      on_exit(fn -> StreamBuffer.unsubscribe(self()) end)

      tick_queue_sample()
      tick_pool_stats()

      assert_receive {:stream_batch, ^stream, %{messages: messages}}, 3_000
      assert [{:pool_stats_update, stats} | _] = messages
      assert %{system: %{queues: queues}} = stats

      for key <- [:inbound, :outbound_http1, :outbound_http2_streams, :db_main, :db_traffic] do
        assert %{min: _, avg: _, max: _} = queues[key], "missing live queue gauge #{key}"
      end
    end

    test "no new telemetry events were introduced (S10)" do
      # Everything 035 records is SAMPLED, not emitted. Any new event here
      # would also have to land in contracts/telemetry_events.md.
      refute Enum.any?(PerformanceMetrics.subscribed_events(), fn event ->
               List.last(event) in [:pool_gauge, :stream_budget_gauge, :memory_gauge]
             end)
    end
  end

  describe "(n) the installation summary merges tenant gauges" do
    test "a tenant window holding gauges does not crash the summary", %{tenant: tenant} do
      # `merge_tenant_windows/1` folds every window key pairwise. Gauges are
      # maps, so the numeric branch raised ArithmeticError as soon as ANY
      # tenant had a sampled gauge — which took down /api/test/metrics/report
      # (Observatory's target health check) and every load run's post-run
      # metrics capture.
      seed_stream_claims(tenant.id, 3)
      tick_pool_stats()
      request(tenant.id)
      sync()

      summary = PerformanceMetrics.get_metrics_summary()

      assert summary["traffic"]["total_requests"] == 1
    end

    test "gauges from two tenants merge into one foldable gauge", %{tenant: tenant} do
      other = create_tenant(%{})
      seed_stream_claims(tenant.id, 3)
      seed_stream_claims(other.id, 9)

      tick_pool_stats()

      # The server's own periodic tick may sample the pools too, so a
      # window can hold more than this test's one sample; each reads the
      # seeded count.
      assert %{min: 3, max: 3, count: n, sum: sum} = tenant_window(tenant.id).stream_budget_active
      assert n >= 1 and sum == 3 * n
      assert %{min: 9, max: 9, count: m, sum: sum} = tenant_window(other.id).stream_budget_active
      assert m >= 1 and sum == 9 * m

      # The global window folds EVERY tenant window, and earlier test files
      # leave live pools behind whose tenants sample as zero-claim gauges.
      # So the oracle is the fold over the windows actually present, not
      # the two seeded here — asserting min == 3 flaked to 0 in a full run.
      gauges =
        :sys.get_state(PerformanceMetrics).metrics.tenants
        |> Map.values()
        |> Enum.map(& &1.stream_budget_active)
        |> Enum.reject(&(&1.count == 0))

      merged = GenServer.call(PerformanceMetrics, :get_global_window)

      assert merged.stream_budget_active == %{
               min: gauges |> Enum.map(& &1.min) |> Enum.min(),
               max: gauges |> Enum.map(& &1.max) |> Enum.max(),
               sum: gauges |> Enum.map(& &1.sum) |> Enum.sum(),
               count: gauges |> Enum.map(& &1.count) |> Enum.sum()
             }

      assert merged.stream_budget_active.max == 9
      assert merged.stream_budget_active.count >= 2
    end
  end

  # ── 036: instance health (CPU, BEAM memory, ports, processes) ─────────

  describe "instance health (036)" do
    setup [:quiesce_queue_sampler]

    test "the first tick is a CPU baseline, later ticks are samples" do
      PerformanceMetrics.reset()

      tick_queue_sample()
      tick_queue_sample()

      system = system_window()

      # Scheduler wall time is a DELTA between two consecutive readings, so
      # tick one can only store a baseline — folding it would report the
      # node's since-boot utilisation as if it were this minute's.
      assert system.cpu_normal.count == 1
      assert system.cpu_dirty_cpu.count == 1
      assert system.cpu_dirty_io.count == 1

      # Everything else is a point reading and folds on every tick.
      assert system.beam_memory_total.count == 2
      assert system.port_count.count == 2
      assert system.process_count.count == 2

      # Last-value integers: the ceilings a gauge is read against.
      assert system.cpu_count > 0
      assert system.port_limit > 0
      assert system.process_limit > 0
    end

    test "the core count survives os_mon being unable to answer" do
      PerformanceMetrics.reset()

      tick_queue_sample()
      tick_queue_sample()

      # The core count is a VM read, so it must be recorded even in the window
      # where the host load average could not be. Persisting the reset default
      # of 0 would claim the machine has no cores at all.
      system = system_window()
      assert system.cpu_count == InstanceHealth.cpu_count()
      assert system.cpu_count > 0

      flush!()

      assert List.last(system_rows()).cpu_count > 0
    end

    test "the 5s tick folds the socket count and publishes the live sample" do
      PerformanceMetrics.reset()

      tick_pool_stats()

      # Walking Port.list/0 to classify sockets is O(ports); it rides the 5s
      # tick, not the 500ms one. The process's own tick may come in between.
      assert system_window().socket_ports.count in 1..2

      sample = PerformanceMetrics.instance_health()

      assert sample.node == to_string(Node.self())
      assert is_float(sample.ports.ratio) or is_nil(sample.ports.ratio)
      assert is_integer(sample.memory.total) and sample.memory.total > 0
      assert is_integer(sample.ports.count) and sample.ports.count > 0
    end

    test "a flushed minute carries the instance-health columns" do
      # The host figure is the ceiling's fallback when no container limit is
      # set, so prime it — an unpolled reader would leave the ceiling unknown
      # for reasons that have nothing to do with this feature.
      put_system_memory({3_000_000, 8_000_000})

      PerformanceMetrics.reset()

      tick_queue_sample()
      tick_queue_sample()
      tick_pool_stats()

      flush!()

      row = List.last(system_rows())

      for field <- [:cpu_normal_avg, :cpu_normal_max, :cpu_dirty_cpu_max, :cpu_dirty_io_max] do
        value = Map.fetch!(row, field)
        assert is_float(value), "#{field} is not a float: #{inspect(value)}"
        assert value >= 0.0 and value <= 100.0, "#{field} out of range: #{inspect(value)}"
      end

      assert row.beam_memory_binary_max > 0
      assert row.port_count_max > 0
      assert row.socket_ports_max > 0
      assert row.process_limit > 0

      assert row.memory_ceiling_bytes > 0
      assert row.memory_ceiling_source in ["host", "container"]
    end

    test "an unsampled minute reports nil CPU, not zero" do
      PerformanceMetrics.reset()

      flush!()

      row = List.last(system_rows())

      # A defaulted 0 % would draw a flat idle line across a minute nobody
      # measured. A port count of 0 is a real reading and stays a number.
      for field <- [
            :cpu_normal_avg,
            :cpu_normal_max,
            :cpu_dirty_cpu_avg,
            :cpu_dirty_cpu_max,
            :cpu_dirty_io_avg,
            :cpu_dirty_io_max,
            :load_per_core_avg,
            :load_per_core_max
          ] do
        assert is_nil(Map.fetch!(row, field)), "#{field} defaulted instead of staying nil"
      end

      assert row.port_count_max == 0
    end

    test "the 5s broadcast carries instance_health", %{tenant: tenant} do
      tenant_id_str = Ecto.UUID.cast!(tenant.id)
      stream = StreamTypes.pool_stats(tenant_id_str)
      StreamBuffer.subscribe([stream], self(), active_tab: "metrics")
      on_exit(fn -> StreamBuffer.unsubscribe(self()) end)

      tick_pool_stats()

      assert_receive {:stream_batch, ^stream, %{messages: messages}}, 3_000
      assert [{:pool_stats_update, stats} | _] = messages

      live = PerformanceMetrics.instance_health()

      # NOT compared byte for byte. The aggregator's own 5s timer keeps running
      # during the test, and a tick landing between the broadcast and this read
      # replaces the cached sample — memory moves by a few kilobytes and the
      # comparison fails for a reason the test is not about.
      #
      # What IS pinned: the payload carries a full sample of the documented
      # shape, from the same source as the public read. Everything asserted
      # here is stable across a tick.
      assert Map.keys(stats.instance_health) |> Enum.sort() ==
               Map.keys(live) |> Enum.sort()

      assert stats.instance_health.node == live.node
      assert stats.instance_health.ports.limit == live.ports.limit
      assert stats.instance_health.processes.limit == live.processes.limit
      assert stats.instance_health.memory.ceiling_bytes == live.memory.ceiling_bytes
      assert stats.instance_health.memory.ceiling_source == live.memory.ceiling_source

      # And it is a real reading, not an empty scaffold.
      assert stats.instance_health.memory.total > 0
      assert stats.instance_health.ports.count > 0
    end
  end

  # ── 035 harness ───────────────────────────────────────────────────────

  # The real 500ms timer keeps folding live samples while a test asserts on
  # gauge contents. Park it far enough out that only the test's own explicit
  # ticks land, while leaving it non-nil so `handle_info(:sample_queues, …)`
  # still processes them.
  # Parking the timer once is not enough: `enable/0` (file setup) arms a
  # 500ms tick, and under suite load that tick can already sit in the mailbox
  # when it is cancelled here. When it runs it folds a REAL reading into the
  # window and re-arms the 500ms timer — which is how the sentinel tests saw
  # `memory_available.count == 1` on a window that should have been empty.
  # So: park, drain the mailbox, park whatever the drained tick re-armed,
  # then clear what it folded. From here only the test's own sends tick.
  defp quiesce_queue_sampler(_context) do
    park_queue_sampler()
    sync()
    park_queue_sampler()
    PerformanceMetrics.reset()

    :ok
  end

  defp park_queue_sampler do
    :sys.replace_state(PerformanceMetrics, &park_queue_timer/1)
  end

  # Runs in the server, so a tick that is already in its mailbox is taken out.
  defp park_queue_timer(state) do
    if state.queue_sample_timer, do: Process.cancel_timer(state.queue_sample_timer)

    receive do
      :sample_queues -> :ok
    after
      0 -> :ok
    end

    %{state | queue_sample_timer: Process.send_after(self(), :sample_queues, 60_000)}
  end

  # Every tick arms the next one 500ms on, so a test process that stalled
  # that long after its own tick got a live one as well. The tick runs in the
  # server here, and the timer it armed is parked before anything else can.
  defp tick_queue_sample do
    :sys.replace_state(PerformanceMetrics, fn state ->
      {:noreply, state} = PerformanceMetrics.handle_info(:sample_queues, state)
      park_queue_timer(state)
    end)
  end

  defp tick_pool_stats do
    send(PerformanceMetrics, :broadcast_pool_stats)
    sync()
  end

  defp system_window, do: :sys.get_state(PerformanceMetrics).metrics.system

  defp tenant_window(tenant_id) do
    :sys.get_state(PerformanceMetrics).metrics.tenants[tenant_id]
  end

  defp put_system_memory(value) do
    key = {MemoryPressure, :system_memory}
    previous = :persistent_term.get(key, :absent)
    :persistent_term.put(key, value)

    on_exit(fn ->
      case previous do
        :absent -> :persistent_term.erase(key)
        restored -> :persistent_term.put(key, restored)
      end
    end)
  end

  defp seed_stream_claims(tenant_id, count) do
    StreamBudget.put_active_count(tenant_id, count)
    on_exit(fn -> safe_ets_delete(:stream_budget_counts, tenant_id) end)
  end

  defp safe_ets_delete(table, key) do
    :ets.delete(table, key)
  rescue
    ArgumentError -> :ok
  end

  defp seed_snapshot!(tenant_id, attrs) do
    PerformanceMetricSnapshot
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(%{snapshot_at: DateTime.utc_now(), interval_seconds: 60}, attrs)
    )
    |> Ash.create!(authorize?: false, tenant: tenant_id)
  end
end

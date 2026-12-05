defmodule AlterneraWeb.MetricsTabHelpers do
  @moduledoc """
  The setup and helpers of the Metrics tab tests
  (`AlterneraWeb.ProxyMonitor.MetricsTabTest` and
  `AlterneraWeb.ProxyMonitor.MetricsTabSectionsTest`). The tests live in two
  files so that ExUnit runs the two halves side by side: most of them mount
  the whole monitor page, and one module's tests run one after another.

  Range reads filter on the UUIDv7 `id`, whose timestamp is the WRITE
  instant, and their `to_time` argument is `:utc_datetime` — so a row written
  in the current second sits above an upper bound truncated to that second.
  Seeded rows therefore get an id pinned to their `snapshot_at`, which is also
  how a real snapshot looks by the time anyone reads it.
  """

  use AlterneraWeb, :verified_routes

  import ExUnit.Callbacks, only: [on_exit: 1]
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Settings.Defaults
  alias Alternera.StreamBuffer
  alias Alternera.Telemetry.PerformanceMetrics
  alias Alternera.Telemetry.PerformanceMetricSnapshot
  alias Alternera.Telemetry.SystemMetricSnapshot
  alias Alternera.UUIDv7TestHelper
  alias AlterneraWeb.ProxyMonitor.MetricsTab

  @endpoint AlterneraWeb.Endpoint

  @seed_offset_seconds 120

  @doc """
  A tenant and a user of it signed in on `conn`. Avoids "Metrics" in the
  tenant name so that it cannot be mistaken for the tab in a selector.
  """
  def setup_metrics_tab(%{conn: conn}) do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    conn = log_in_user(conn, user)

    # `PerformanceMetrics` is a global GenServer, not sandboxed: left enabled it
    # keeps sampling the accept workers every 500ms for the rest of the suite,
    # and that sample is a call into whatever holds the AcceptWorkerSupervisor
    # name. It killed the readiness probe test's stand-in supervisor. Disabled
    # is the default, so hand it back that way.
    on_exit(&PerformanceMetrics.disable/0)

    {:ok, conn: conn, user: user, tenant: tenant}
  end

  @doc """
  The timeout for a `refute_push_event` that follows a render. The tab pushes
  `timeline:append` from `update/2` itself (no async step), and `render/1`
  round-trips through the LiveView and then through the client proxy's
  mailbox, so by the time it returns every push the update made has already
  reached the test process. Waiting the default 100 ms more only waits for a
  foreign `PerformanceMetrics` tick, which proves nothing.
  """
  def settled, do: 0

  @doc "When a seeded row is stamped unless it names its own `snapshot_at`."
  def seed_at, do: DateTime.add(DateTime.utc_now(), -@seed_offset_seconds, :second)

  # A snapshot whose every percentile is distinguishable from avg and max, so
  # a hardcoded 0 (or a p95 copied into p50) cannot pass.
  def seed_tenant_snapshot(tenant_id, attrs) do
    {at, attrs} = seed_time(attrs)

    PerformanceMetricSnapshot
    |> Ash.Changeset.for_create(:create, attrs, tenant: tenant_id)
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7TestHelper.uuid7_from_datetime(at))
    |> Ash.create!(authorize?: false)
  end

  def seed_system_snapshot(attrs) do
    {at, attrs} = seed_time(Map.put_new(attrs, :node, "node-a@127.0.0.1"))

    SystemMetricSnapshot
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7TestHelper.uuid7_from_datetime(at))
    |> Ash.create!(authorize?: false)
  end

  defp seed_time(attrs) do
    at = Map.get(attrs, :snapshot_at) || seed_at()

    {at, attrs |> Map.put(:snapshot_at, at) |> Map.put_new(:interval_seconds, 60)}
  end

  def populated_snapshot_attrs(overrides \\ %{})

  def populated_snapshot_attrs(overrides) do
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

  def mount_metrics_tab(conn) do
    PerformanceMetrics.enable()
    {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")
    render_async(view, 5_000)
    view
  end

  # A window the operator pinned: an explicit range that ended in the past.
  def mount_pinned_metrics_tab(conn) do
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

  def broadcast_payload(tenant_id, perf_metrics) do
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
  def instance_health_payload(overrides \\ %{}) do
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

  def send_pool_stats_update(view, payload) do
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
    stream = Alternera.StreamTypes.pool_stats(tenant_id)

    # A fresh process resolves `StreamBuffer` to the application's instance;
    # this one would reach the test's.
    Task.async(fn -> StreamBuffer.update_pause_state(view.pid, stream, true) end)
    |> Task.await()

    render(view)
    render(view)
  end
end

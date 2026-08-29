defmodule ReactiveProxy.Telemetry.PerformanceMetricSnapshot do
  @moduledoc """
  Stores aggregated performance metric snapshots for historical analysis.

  Metrics are flushed from the in-memory PerformanceMetrics GenServer:
  - Periodically (every minute)
  - On reset() calls
  - On graceful shutdown

  Each snapshot contains aggregated statistics for a time interval,
  enabling time-range queries in the Metrics tab while keeping
  real-time data available from the in-memory buffer.
  """

  use Ash.Resource,
    domain: ReactiveProxy.Telemetry,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ReactiveProxy.Partition.UUIDv7

  postgres do
    table "performance_metric_snapshots"
    repo ReactiveProxy.Repo
  end

  code_interface do
    domain ReactiveProxy.Telemetry
    define :create
    define :read
    define :destroy
    define :for_tenant_in_range, action: :for_tenant_in_range
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :tenant_id,
        :snapshot_at,
        :interval_seconds,
        # Request counts
        :total_requests,
        :http1_requests,
        :http2_requests,
        # Total request latency (microseconds)
        :latency_avg,
        :latency_p50,
        :latency_p95,
        :latency_p99,
        :latency_max,
        :latency_samples,
        # HTTP/1.1 checkout latency
        :checkout_latency_avg,
        :checkout_latency_p95,
        :checkout_latency_max,
        :checkout_latency_samples,
        # HTTP/2 holder acquire latency
        :h2_acquire_latency_avg,
        :h2_acquire_latency_p95,
        :h2_acquire_latency_max,
        :h2_acquire_latency_samples,
        # SSL handshake
        :ssl_handshake_avg,
        :ssl_handshake_p95,
        :ssl_handshake_max,
        :ssl_handshake_samples,
        # Connection health
        :idle_timeouts,
        :connections_closed,
        # HTTP/2 specific
        :http2_connections_created,
        :http2_connections_exhausted,
        :http2_stream_contention,
        :http2_queue_waits,
        :http2_queue_timeouts,
        :http2_fallbacks,
        :http2_streams_refused,
        :stream_budget_exhausted,
        :stream_budget_decreases,
        :stream_budget_increases,
        :http2_rst_stream_flow_timeout,
        :http2_goaway,
        # DB queue time
        :db_queue_time_avg,
        :db_queue_time_p95,
        :db_queue_time_max,
        :db_queue_time_samples,
        # Proxy overhead metrics
        :overhead_auth_avg,
        :overhead_auth_p95,
        :overhead_routing_avg,
        :overhead_routing_p95,
        :overhead_request_prep_avg,
        :overhead_request_prep_p95,
        :overhead_connect_setup_avg,
        :overhead_connect_setup_p95,
        :overhead_broadcast_avg,
        :overhead_broadcast_p95,
        :overhead_resp_proc_avg,
        :overhead_resp_proc_p95,
        :overhead_response_send_avg,
        :overhead_response_send_p95,
        :overhead_test_matching_avg,
        :overhead_test_matching_p95,
        # Total overhead (calculated)
        :total_overhead_avg,
        :total_overhead_p95,
        :total_overhead_max,
        # Per-protocol overhead
        :h1_overhead_avg,
        :h1_overhead_p95,
        :h1_overhead_max,
        :h2_overhead_avg,
        :h2_overhead_p95,
        :h2_overhead_max,
        :h1_response_time_avg,
        :h1_response_time_p95,
        :h2_response_time_avg,
        :h2_response_time_p95,
        # HTTP/2 hot path metrics
        :h2_hpax_decode_avg,
        :h2_hpax_decode_p95,
        :h2_upstream_call_avg,
        :h2_upstream_call_p95,
        :h2_hpax_encode_avg,
        :h2_hpax_encode_p95,
        :h2_task_schedule_avg,
        :h2_task_schedule_p95,
        :h2_writer_completion_avg,
        :h2_writer_completion_p95,
        # Peak RPS
        :max_requests_per_second
      ]
    end

    read :for_tenant_in_range do
      description "Get metrics for a tenant within a time range"

      argument :tenant_id, :uuid do
        allow_nil? false
      end

      argument :from_time, :utc_datetime do
        allow_nil? false
      end

      argument :to_time, :utc_datetime do
        allow_nil? true
      end

      filter expr(tenant_id == ^arg(:tenant_id))

      prepare fn query, _context ->
        from_time = Ash.Query.get_argument(query, :from_time)
        to_time = Ash.Query.get_argument(query, :to_time)
        from_id = UUIDv7.from_datetime(from_time)

        query = Ash.Query.do_filter(query, id: [greater_than_or_equal: from_id])

        if to_time do
          to_id = UUIDv7.upper_bound(to_time)
          Ash.Query.do_filter(query, id: [less_than_or_equal: to_id])
        else
          query
        end
      end

      prepare build(sort: [id: :asc])
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if always()
    end

    policy action_type(:create) do
      authorize_if always()
    end

    policy action_type(:destroy) do
      authorize_if always()
    end
  end

  # CRITICAL: without this block, `Ash.read(..., tenant: tenant_id)` would
  # silently ignore the tenant argument and return rows from EVERY tenant.
  # Enforced by test/reactive_proxy/multitenancy_invariant_test.exs.
  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    # `for_tenant_in_range`/`load_db_snapshots` filter snapshots by `id`
    # against UUIDv7 (time-ordered) bounds derived from the requested time
    # window, so the id MUST be a UUIDv7 — a random v4 makes historical
    # range queries miss snapshots (metrics "disappear" when the time range
    # changes). Generated app-side by `Ash.UUIDv7.generate/0`; the DB column
    # defaults to native `uuidv7()` (20260321170634) for any insert that
    # bypasses Ash.
    uuid_v7_primary_key :id

    attribute :tenant_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :snapshot_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      description "Start time of this snapshot interval"
    end

    attribute :interval_seconds, :integer do
      allow_nil? false
      default 60
      public? true
      description "Duration of the aggregation interval in seconds"
    end

    # Request counts
    attribute :total_requests, :integer, default: 0, public?: true
    attribute :http1_requests, :integer, default: 0, public?: true
    attribute :http2_requests, :integer, default: 0, public?: true

    # Total request latency (microseconds)
    attribute :latency_avg, :float, default: 0.0, public?: true
    attribute :latency_p50, :float, default: 0.0, public?: true
    attribute :latency_p95, :float, default: 0.0, public?: true
    attribute :latency_p99, :float, default: 0.0, public?: true
    attribute :latency_max, :float, default: 0.0, public?: true
    attribute :latency_samples, :integer, default: 0, public?: true

    # HTTP/1.1 checkout latency
    attribute :checkout_latency_avg, :float, default: 0.0, public?: true
    attribute :checkout_latency_p95, :float, default: 0.0, public?: true
    attribute :checkout_latency_max, :float, default: 0.0, public?: true
    attribute :checkout_latency_samples, :integer, default: 0, public?: true

    # HTTP/2 holder acquire latency (microseconds) — the H2 counterpart of the
    # H1 pool checkout above: `H2ConnectionHolder.acquire/5`, registry fast
    # path or coordinator wait + dial.
    attribute :h2_acquire_latency_avg, :float, default: 0.0, public?: true
    attribute :h2_acquire_latency_p95, :float, default: 0.0, public?: true
    attribute :h2_acquire_latency_max, :float, default: 0.0, public?: true
    attribute :h2_acquire_latency_samples, :integer, default: 0, public?: true

    # SSL handshake
    attribute :ssl_handshake_avg, :float, default: 0.0, public?: true
    attribute :ssl_handshake_p95, :float, default: 0.0, public?: true
    attribute :ssl_handshake_max, :float, default: 0.0, public?: true
    attribute :ssl_handshake_samples, :integer, default: 0, public?: true

    # Connection health counters
    attribute :idle_timeouts, :integer, default: 0, public?: true
    attribute :connections_closed, :integer, default: 0, public?: true

    # HTTP/2 specific counters
    attribute :http2_connections_created, :integer, default: 0, public?: true
    attribute :http2_connections_exhausted, :integer, default: 0, public?: true
    attribute :http2_stream_contention, :integer, default: 0, public?: true
    attribute :http2_queue_waits, :integer, default: 0, public?: true
    attribute :http2_queue_timeouts, :integer, default: 0, public?: true
    attribute :http2_fallbacks, :integer, default: 0, public?: true
    attribute :http2_streams_refused, :integer, default: 0, public?: true
    attribute :stream_budget_exhausted, :integer, default: 0, public?: true
    attribute :stream_budget_decreases, :integer, default: 0, public?: true
    attribute :stream_budget_increases, :integer, default: 0, public?: true
    attribute :http2_rst_stream_flow_timeout, :integer, default: 0, public?: true
    attribute :http2_goaway, :integer, default: 0, public?: true

    # DB queue time
    attribute :db_queue_time_avg, :float, default: 0.0, public?: true
    attribute :db_queue_time_p95, :float, default: 0.0, public?: true
    attribute :db_queue_time_max, :float, default: 0.0, public?: true
    attribute :db_queue_time_samples, :integer, default: 0, public?: true

    # Proxy overhead metrics (all in microseconds)
    attribute :overhead_auth_avg, :float, default: 0.0, public?: true
    attribute :overhead_auth_p95, :float, default: 0.0, public?: true
    attribute :overhead_routing_avg, :float, default: 0.0, public?: true
    attribute :overhead_routing_p95, :float, default: 0.0, public?: true
    attribute :overhead_request_prep_avg, :float, default: 0.0, public?: true
    attribute :overhead_request_prep_p95, :float, default: 0.0, public?: true
    attribute :overhead_connect_setup_avg, :float, default: 0.0, public?: true
    attribute :overhead_connect_setup_p95, :float, default: 0.0, public?: true
    attribute :overhead_broadcast_avg, :float, default: 0.0, public?: true
    attribute :overhead_broadcast_p95, :float, default: 0.0, public?: true
    attribute :overhead_resp_proc_avg, :float, default: 0.0, public?: true
    attribute :overhead_resp_proc_p95, :float, default: 0.0, public?: true
    attribute :overhead_response_send_avg, :float, default: 0.0, public?: true
    attribute :overhead_response_send_p95, :float, default: 0.0, public?: true
    attribute :overhead_test_matching_avg, :float, default: 0.0, public?: true
    attribute :overhead_test_matching_p95, :float, default: 0.0, public?: true

    # HTTP/2 hot path metrics (microseconds)
    attribute :h2_hpax_decode_avg, :float, default: 0.0, public?: true
    attribute :h2_hpax_decode_p95, :float, default: 0.0, public?: true
    attribute :h2_upstream_call_avg, :float, default: 0.0, public?: true
    attribute :h2_upstream_call_p95, :float, default: 0.0, public?: true
    attribute :h2_hpax_encode_avg, :float, default: 0.0, public?: true
    attribute :h2_hpax_encode_p95, :float, default: 0.0, public?: true
    attribute :h2_task_schedule_avg, :float, default: 0.0, public?: true
    attribute :h2_task_schedule_p95, :float, default: 0.0, public?: true
    attribute :h2_writer_completion_avg, :float, default: 0.0, public?: true
    attribute :h2_writer_completion_p95, :float, default: 0.0, public?: true

    # Total proxy overhead (calculated: total - outbound)
    attribute :total_overhead_avg, :float, default: 0.0, public?: true
    attribute :total_overhead_p95, :float, default: 0.0, public?: true
    attribute :total_overhead_max, :float, default: 0.0, public?: true

    # Per-protocol overhead (microseconds)
    attribute :h1_overhead_avg, :float, default: 0.0, public?: true
    attribute :h1_overhead_p95, :float, default: 0.0, public?: true
    attribute :h1_overhead_max, :float, default: 0.0, public?: true
    attribute :h2_overhead_avg, :float, default: 0.0, public?: true
    attribute :h2_overhead_p95, :float, default: 0.0, public?: true
    attribute :h2_overhead_max, :float, default: 0.0, public?: true
    attribute :h1_response_time_avg, :float, default: 0.0, public?: true
    attribute :h1_response_time_p95, :float, default: 0.0, public?: true
    attribute :h2_response_time_avg, :float, default: 0.0, public?: true
    attribute :h2_response_time_p95, :float, default: 0.0, public?: true

    # Peak RPS (max requests in any single second during the interval)
    attribute :max_requests_per_second, :integer, default: 0, public?: true

    timestamps()
  end

  # No identities: the former `:unique_tenant_snapshot` identity backed a
  # UNIQUE (tenant_id, snapshot_at) index on the partitioned parent, and
  # PostgreSQL refuses to propagate a unique constraint into the RANGE (id)
  # tenant sub-partitions unless it includes the partition key — so EVERY
  # `create_tenant_partition(:performance_metrics, _)` failed with
  # feature_not_supported (0A000) and misrouted snapshot rows could never be
  # evacuated from the default partition. Nothing upserts on the identity;
  # snapshot writers mint one row per (tenant, snapshot_at) by construction.
end

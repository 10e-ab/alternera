defmodule AlterneraProxy.Telemetry.PerformanceMetricSnapshot do
  @moduledoc """
  Stores aggregated per-tenant performance metric snapshots for historical
  analysis.

  Metrics are flushed from the in-memory PerformanceMetrics GenServer:
  - Periodically (every minute)
  - On reset() calls
  - On graceful shutdown

  Each snapshot contains aggregated statistics for a time interval,
  enabling time-range queries in the Metrics tab while keeping
  real-time data available from the in-memory buffer.

  This table holds only **tenant-attributable** metrics — traffic,
  outcomes, latency, pool/H2/WebSocket activity, and stage overhead that
  can be tied to the tenant whose request produced it. Installation-global
  signals that have no tenant (secure-ingress handshakes, connection
  admission, DB queue time, recording-buffer depth) live in
  `AlterneraProxy.Telemetry.SystemMetricSnapshot` instead — the previous
  design copied them verbatim into every tenant's row, which over-reported
  them by the tenant count in any cross-tenant aggregate.
  """

  use Ash.Resource,
    domain: AlterneraProxy.Telemetry,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias AlterneraProxy.Partition.UUIDv7

  postgres do
    table "performance_metric_snapshots"
    repo AlterneraProxy.Repo
  end

  code_interface do
    domain AlterneraProxy.Telemetry
    define :create
    define :for_tenant_in_range, action: :for_tenant_in_range
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :snapshot_at,
        :interval_seconds,
        # Provenance
        :node,
        # Traffic
        :total_requests,
        :http1_requests,
        :http2_requests,
        :max_requests_per_second,
        # Outcomes
        :responses_1xx,
        :responses_2xx,
        :responses_3xx,
        :responses_4xx,
        :responses_5xx,
        # Request latency (microseconds)
        :latency_avg,
        :latency_p50,
        :latency_p95,
        :latency_p99,
        :latency_max,
        :latency_samples,
        # HTTP/1.1 pool checkout
        :checkout_avg,
        :checkout_p50,
        :checkout_p95,
        :checkout_max,
        :checkout_samples,
        :checkout_full_count,
        :pool_drain_failures,
        # HTTP/2 holder acquire latency (microseconds)
        :h2_acquire_avg,
        :h2_acquire_p95,
        :h2_acquire_max,
        :h2_acquire_samples,
        # SSL handshake (MITM leg)
        :ssl_handshake_avg,
        :ssl_handshake_p95,
        :ssl_handshake_max,
        :ssl_handshake_samples,
        # Stage overhead (microseconds)
        :overhead_auth_avg,
        :overhead_auth_p95,
        :overhead_routing_avg,
        :overhead_routing_p95,
        :overhead_test_matching_avg,
        :overhead_test_matching_p95,
        # HTTP/2 outbound
        :h2_connections_opened,
        :h2_connections_closed,
        :h2_connection_failures,
        :h2_streams_opened,
        :h2_streams_refused,
        :h2_bridge_allowed,
        :h2_bridge_refused,
        :h2_send_queue_overflows,
        # WebSocket
        :ws_sessions_opened,
        :ws_sessions_closed,
        :ws_upgrade_failures,
        :ws_upgrade_avg,
        :ws_upgrade_p95,
        :ws_upgrade_samples,
        :ws_messages_c2u,
        :ws_messages_u2c,
        :ws_bytes_c2u,
        :ws_bytes_u2c,
        # Front door
        :front_door_refusals,
        :reverse_handshakes,
        :reverse_handshake_avg,
        :reverse_handshake_p95,
        :tenant_quota_rejections,
        :upstream_handshake_avg,
        :upstream_handshake_p95,
        :upstream_handshake_samples,
        # Pipelines: what they cost the exchanges they applied to
        :pipeline_exchanges,
        :pipeline_match_avg,
        :pipeline_match_p95,
        :pipeline_request_avg,
        :pipeline_request_p95,
        :pipeline_response_avg,
        :pipeline_response_p95,
        :pipeline_outbound_avg,
        :pipeline_outbound_p95,
        :pipeline_reductions_avg,
        :pipeline_reductions_p95,
        :pipeline_outside,
        :pipeline_executions_written,
        # Connection pools
        :pool_hosts_max,
        :pool_http1_live_avg,
        :pool_http1_live_max,
        :pool_http1_registered_max,
        :pool_http2_live_avg,
        :pool_http2_live_max,
        :pool_http2_registered_max,
        # Stream budget
        :stream_budget_active_avg,
        :stream_budget_active_max,
        :stream_budget_min,
        :stream_budget_initial
      ]
    end

    read :for_tenant_in_range do
      description "Get metrics for a tenant within a time range"

      argument :tenant_id, :uuid do
        allow_nil? false
      end

      argument :from_time, :utc_datetime_usec do
        allow_nil? false
      end

      # `:utc_datetime_usec`, NOT `:utc_datetime`: `UUIDv7.upper_bound/1` builds
      # the ceiling for a single MILLISECOND, so a second-truncated bound
      # excludes every row written in the remaining 999ms of that second — the
      # newest snapshot goes invisible for up to a second after it is written.
      argument :to_time, :utc_datetime_usec do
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

  preparations do
    # Partitioned traffic table: every read must be able to prune partitions.
    # See AlterneraProxy.Proxy.Errors.TimeRangeRequired.
    prepare {AlterneraProxy.Proxy.Preparations.RequireTimeRange,
             fields: [:snapshot_at, :inserted_at]}
  end

  # CRITICAL: without this block, `Ash.read(..., tenant: tenant_id)` would
  # silently ignore the tenant argument and return rows from EVERY tenant.
  # Enforced by test/alternera_proxy/multitenancy_invariant_test.exs.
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

    # The node that wrote this row (`Node.self()`). Nullable ONLY because
    # rows written before this column existed have a genuinely unknown
    # writer; those are never backfilled with a guess. The sibling
    # `SystemMetricSnapshot` resource has the same column.
    attribute :node, :string do
      allow_nil? true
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
      constraints min: 1
      description "Duration of the aggregation interval in seconds"
    end

    # Traffic
    attribute :total_requests, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :http1_requests, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :http2_requests, :integer, default: 0, public?: true, constraints: [min: 0]

    attribute :max_requests_per_second, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # Outcomes
    # 1xx is almost entirely the WebSocket 101. It is counted as a request —
    # the proxy served it — but kept out of 2xx so "successful exchanges" does
    # not quietly include upgrades.
    attribute :responses_1xx, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :responses_2xx, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :responses_3xx, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :responses_4xx, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :responses_5xx, :integer, default: 0, public?: true, constraints: [min: 0]

    # Request latency (microseconds)
    attribute :latency_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :latency_p50, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :latency_p95, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :latency_p99, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :latency_max, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :latency_samples, :integer, default: 0, public?: true, constraints: [min: 0]

    # HTTP/1.1 pool checkout (microseconds)
    attribute :checkout_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :checkout_p50, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :checkout_p95, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :checkout_max, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :checkout_samples, :integer, default: 0, public?: true, constraints: [min: 0]

    attribute :checkout_full_count, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :pool_drain_failures, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # HTTP/2 holder acquire latency (microseconds) — the H2 counterpart of
    # the H1 pool checkout above: `H2ConnectionHolder.acquire/5`, registry
    # fast path or coordinator wait + dial.
    attribute :h2_acquire_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :h2_acquire_p95, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :h2_acquire_max, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :h2_acquire_samples, :integer, default: 0, public?: true, constraints: [min: 0]

    # SSL handshake (MITM leg)
    attribute :ssl_handshake_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :ssl_handshake_p95, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :ssl_handshake_max, :float, default: 0.0, public?: true, constraints: [min: 0]

    attribute :ssl_handshake_samples, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # Stage overhead (microseconds)
    attribute :overhead_auth_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :overhead_auth_p95, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :overhead_routing_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :overhead_routing_p95, :float, default: 0.0, public?: true, constraints: [min: 0]

    attribute :overhead_test_matching_avg, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    attribute :overhead_test_matching_p95, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    # HTTP/2 outbound
    attribute :h2_connections_opened, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :h2_connections_closed, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :h2_connection_failures, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :h2_streams_opened, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :h2_streams_refused, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :h2_bridge_allowed, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :h2_bridge_refused, :integer, default: 0, public?: true, constraints: [min: 0]

    attribute :h2_send_queue_overflows, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # WebSocket
    attribute :ws_sessions_opened, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :ws_sessions_closed, :integer, default: 0, public?: true, constraints: [min: 0]

    attribute :ws_upgrade_failures, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :ws_upgrade_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :ws_upgrade_p95, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :ws_upgrade_samples, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :ws_messages_c2u, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :ws_messages_u2c, :integer, default: 0, public?: true, constraints: [min: 0]

    # Byte totals can exceed the 32-bit range within a single minute under
    # sustained WebSocket load; the migration declares these columns
    # `:bigint`.
    attribute :ws_bytes_c2u, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :ws_bytes_u2c, :integer, default: 0, public?: true, constraints: [min: 0]

    # Front door — reverse-site refusals whose tenant was resolved (a
    # refusal before site resolution has no tenant and is counted in
    # `SystemMetricSnapshot.reverse_unattributed_refusals` instead).
    attribute :front_door_refusals, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # Reverse-proxy TLS handshakes served for THIS tenant's sites. A completed
    # handshake matched SNI to a site and presented that site's certificate,
    # so the cost is the tenant's. Accepts and handshake refusals happen
    # before a site resolves and stay on `SystemMetricSnapshot`.
    attribute :reverse_handshakes, :integer, default: 0, public?: true, constraints: [min: 0]

    attribute :reverse_handshake_avg, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    attribute :reverse_handshake_p95, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    # Connections refused because this tenant was already at its
    # `max_concurrent_connections` quota. The other two admission counters are
    # installation caps and stay on `SystemMetricSnapshot`.
    attribute :tenant_quota_rejections, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # Outbound TLS negotiation with an upstream, TCP connect excluded. The
    # inbound twin is `ssl_handshake_*`, which times the CONNECT interception
    # handshake with the client. Plaintext upstreams contribute no sample —
    # a zero would drag the average toward a handshake that never happened.
    attribute :upstream_handshake_avg, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    attribute :upstream_handshake_p95, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    attribute :upstream_handshake_samples, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # Pipelines (`[:alternera_proxy, :pipelines, :exchange]`): every served
    # exchange a pipeline applied to, and its `pipeline_time` in three
    # parts (`Proxy.ExchangeMetadata`), µs. The averages weight by
    # `pipeline_exchanges`, an exact count, like `reverse_handshakes`.
    attribute :pipeline_exchanges, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :pipeline_match_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :pipeline_match_p95, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :pipeline_request_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :pipeline_request_p95, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :pipeline_response_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :pipeline_response_p95, :float, default: 0.0, public?: true, constraints: [min: 0]
    # The part of request and response the steps waited on outbound calls
    # (`pipeline_time.outbound`): within them, not added to them.
    attribute :pipeline_outbound_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :pipeline_outbound_p95, :float, default: 0.0, public?: true, constraints: [min: 0]
    # The reductions the steps spent per exchange
    # (`pipeline_time.reductions`): a count of work, not a time.
    attribute :pipeline_reductions_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :pipeline_reductions_p95, :float, default: 0.0, public?: true, constraints: [min: 0]
    # Exchanges whose steps ran work outside the BEAM's schedulers
    # (`pipeline_time.outside`), which the reductions above leave out.
    attribute :pipeline_outside, :integer, default: 0, public?: true, constraints: [min: 0]

    # Execution rows written (`[:alternera_proxy, :pipelines, :execution,
    # :written]`): the recording cost no per-exchange time carries.
    attribute :pipeline_executions_written, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # Connection pools & stream budget — sampled every 5s and folded over the
    # flush interval into min/avg/max gauges, the same way the in-memory
    # PerformanceMetrics GenServer folds everything else.
    attribute :pool_hosts_max, :integer, default: 0, public?: true, constraints: [min: 0]

    attribute :pool_http1_live_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :pool_http1_live_max, :integer, default: 0, public?: true, constraints: [min: 0]

    attribute :pool_http1_registered_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :pool_http2_live_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :pool_http2_live_max, :integer, default: 0, public?: true, constraints: [min: 0]

    attribute :pool_http2_registered_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :stream_budget_active_avg, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    attribute :stream_budget_active_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # The LOWEST stream budget seen in the interval; nil means the interval
    # had no samples. A defaulted 0 would read as "budget exhausted", which
    # is the opposite of "not measured".
    attribute :stream_budget_min, :integer do
      allow_nil? true
      public? true
      constraints min: 0
    end

    # The configured initial budget at flush time, stored per row so a
    # historical chart's reference line stays correct if the configuration
    # later changes.
    attribute :stream_budget_initial, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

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

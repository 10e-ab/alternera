defmodule ReactiveProxy.Telemetry.SystemMetricSnapshot do
  @moduledoc """
  Stores aggregated **installation-global** metric snapshots — signals that
  have no tenant at all: secure-ingress handshakes, the reverse listener's
  pre-site-resolution refusals, connection-admission rejections, DB queue
  time, and recording-buffer depth.

  The previous design copied these counters verbatim into EVERY tenant's
  `PerformanceMetricSnapshot` row for a given flush. That made them look
  tenant-scoped when they were not, and any cross-tenant aggregate (e.g.
  "total DB queue time across tenants") over-reported them by the tenant
  count. This table exists to give them a single home.

  One row is written **every flush**, per node, even when no tenant served
  any traffic in the interval — unlike `PerformanceMetricSnapshot` (which
  only writes a row for tenants that had samples), so the global timeline
  series has no holes while the node is running. `node` records
  `Node.self()` so a multi-instance installation sharing one database
  remains interpretable (each node writes its own row).

  Unlike `PerformanceMetricSnapshot`, this resource is **not** multitenant
  and **not** partitioned — it is a plain table with no tenant context on
  reads or writes.
  """

  use Ash.Resource,
    domain: ReactiveProxy.Telemetry,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ReactiveProxy.Partition.UUIDv7

  postgres do
    table "system_metric_snapshots"
    repo ReactiveProxy.Repo
  end

  code_interface do
    domain ReactiveProxy.Telemetry
    define :create
    define :read
    define :destroy
    define :in_range, action: :in_range
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :node,
        :snapshot_at,
        :interval_seconds,
        # Secure ingress
        :secure_handshakes,
        :secure_handshake_avg,
        :secure_handshake_p95,
        :secure_refusals,
        :preamble_ok,
        :preamble_refused,
        :client_cert_refusals,
        :plaintext_refusals,
        # Reverse listener
        :reverse_accepts,
        :reverse_handshake_refusals,
        :reverse_unattributed_refusals,
        # Admission
        :admission_rejected,
        :accept_worker_rejected,
        # DB health
        :db_queue_avg,
        :db_queue_p95,
        :db_queue_max,
        :db_queue_samples,
        :db_traffic_queue_avg,
        :db_traffic_queue_p95,
        :db_traffic_queue_max,
        :db_traffic_queue_samples,
        :db_main_queue_timeouts,
        :db_traffic_queue_timeouts,
        :db_traffic_pool_queue_avg,
        :db_traffic_pool_queue_max,
        # Recording pipeline
        :exchange_depth_min,
        :exchange_depth_avg,
        :exchange_depth_max,
        :ws_message_depth_min,
        :ws_message_depth_avg,
        :ws_message_depth_max,
        :ws_session_depth_min,
        :ws_session_depth_avg,
        :ws_session_depth_max,
        :test_execution_depth_min,
        :test_execution_depth_avg,
        :test_execution_depth_max,
        :recording_errors
      ]
    end

    read :in_range do
      description "Get global system metrics within a time range"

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

  attributes do
    # `in_range` filters snapshots by `id` against UUIDv7 (time-ordered)
    # bounds derived from the requested time window, so the id MUST be a
    # UUIDv7 — a random v4 makes historical range queries miss snapshots.
    uuid_v7_primary_key :id

    attribute :node, :string do
      allow_nil? false
      public? true
      constraints min_length: 1
      description "Node.self() — distinguishes rows in a multi-instance installation"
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

    # Secure ingress (TLS + client-cert front door)
    attribute :secure_handshakes, :integer, default: 0, public?: true, constraints: [min: 0]

    attribute :secure_handshake_avg, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    attribute :secure_handshake_p95, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    attribute :secure_refusals, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :preamble_ok, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :preamble_refused, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :client_cert_refusals, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :plaintext_refusals, :integer, default: 0, public?: true, constraints: [min: 0]

    # Reverse listener
    attribute :reverse_accepts, :integer, default: 0, public?: true, constraints: [min: 0]

    # NOTE: completed reverse handshakes are NOT here. Finishing one means SNI
    # matched a site and that site's certificate was served, so the tenant is
    # known — the count and timing live on `PerformanceMetricSnapshot`. Only
    # the counters below, which fire before any site resolves, are tenant-less.
    attribute :reverse_handshake_refusals, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :reverse_unattributed_refusals, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # Admission
    attribute :admission_rejected, :integer, default: 0, public?: true, constraints: [min: 0]

    attribute :accept_worker_rejected, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # DB health
    attribute :db_queue_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :db_queue_p95, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :db_queue_max, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :db_queue_samples, :integer, default: 0, public?: true, constraints: [min: 0]

    # Same series narrowed to TrafficRepo — the recording pool. The combined
    # figures above mix in the main repo (dashboard/Ash reads), which dilutes
    # exactly the signal a saturated recording path produces.
    attribute :db_traffic_queue_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :db_traffic_queue_p95, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :db_traffic_queue_max, :float, default: 0.0, public?: true, constraints: [min: 0]

    attribute :db_traffic_queue_samples, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # Checkouts DROPPED from the pool queue (DBConnection :queue_timeout) —
    # work the pool shed rather than merely delayed. Non-zero means a caller
    # got an error, not a slow query.
    attribute :db_main_queue_timeouts, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :db_traffic_queue_timeouts, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # Depth of the TrafficRepo checkout queue, sampled every 500ms and folded
    # over the flush interval: the leading indicator that precedes timeouts.
    attribute :db_traffic_pool_queue_avg, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    attribute :db_traffic_pool_queue_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # Recording pipeline — per-buffer depth gauges (sampled every 1s,
    # folded into min/avg/max for the flush interval), plus a combined
    # error counter across all buffers.
    attribute :exchange_depth_min, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :exchange_depth_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :exchange_depth_max, :integer, default: 0, public?: true, constraints: [min: 0]

    attribute :ws_message_depth_min, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :ws_message_depth_avg, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    attribute :ws_message_depth_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :ws_session_depth_min, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :ws_session_depth_avg, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    attribute :ws_session_depth_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :test_execution_depth_min, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :test_execution_depth_avg, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    attribute :test_execution_depth_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :recording_errors, :integer, default: 0, public?: true, constraints: [min: 0]

    timestamps()
  end
end

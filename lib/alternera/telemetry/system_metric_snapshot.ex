defmodule Alternera.Telemetry.SystemMetricSnapshot do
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
    domain: Alternera.Telemetry,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Partition.UUIDv7

  postgres do
    table "system_metric_snapshots"
    repo Alternera.Repo
  end

  code_interface do
    domain Alternera.Telemetry
    define :create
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
        :connection_depth_min,
        :connection_depth_avg,
        :connection_depth_max,
        :ws_message_depth_min,
        :ws_message_depth_avg,
        :ws_message_depth_max,
        :ws_session_depth_min,
        :ws_session_depth_avg,
        :ws_session_depth_max,
        :test_execution_depth_min,
        :test_execution_depth_avg,
        :test_execution_depth_max,
        :recording_errors,
        # Queue pressure
        :inbound_queue_avg,
        :inbound_queue_max,
        :outbound_http1_queue_avg,
        :outbound_http1_queue_max,
        :outbound_http2_streams_avg,
        :outbound_http2_streams_max,
        :db_main_pool_queue_avg,
        :db_main_pool_queue_max,
        # Adaptive systems
        :h2_window_bytes_min,
        :h2_window_bytes_max,
        :memory_available_min,
        :memory_available_avg,
        :memory_total_bytes,
        :stream_budget_reclaimed,
        :held_memory_held_max,
        :held_memory_held_avg,
        :held_memory_limit_min,
        :held_memory_waiting_max,
        :held_memory_waited,
        :held_memory_wait_ms,
        :held_memory_wait_ms_max,
        :held_memory_timed_out,
        :held_memory_line_full,
        :held_memory_refused,
        # Instance health (036)
        :cpu_normal_avg,
        :cpu_normal_max,
        :cpu_dirty_cpu_avg,
        :cpu_dirty_cpu_max,
        :cpu_dirty_io_avg,
        :cpu_dirty_io_max,
        :load_per_core_avg,
        :load_per_core_max,
        :cpu_count,
        :beam_memory_total_avg,
        :beam_memory_total_max,
        :beam_memory_processes_max,
        :beam_memory_binary_max,
        :beam_memory_ets_max,
        :memory_ceiling_bytes,
        :memory_ceiling_source,
        :port_count_avg,
        :port_count_max,
        :port_limit,
        :socket_ports_max,
        :process_count_avg,
        :process_count_max,
        :process_limit,
        :reductions,
        :requests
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

    attribute :connection_depth_min, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :connection_depth_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :connection_depth_max, :integer, default: 0, public?: true, constraints: [min: 0]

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

    # Queue pressure — sampled every 500ms and folded over the flush interval,
    # same contract as `db_traffic_pool_queue_avg`/`_max` above: the leading
    # indicator of saturation in each stage of the pipeline, before requests
    # start failing outright.

    # Accept-worker mailbox depth, summed across all running workers.
    attribute :inbound_queue_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :inbound_queue_max, :integer, default: 0, public?: true, constraints: [min: 0]

    # HTTP/1.1 pool process message-queue depth, summed across pools.
    attribute :outbound_http1_queue_avg, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    attribute :outbound_http1_queue_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # Active HTTP/2 streams summed across pool processes — in-flight
    # requests, not queuing, so this gauge measures load rather than delay.
    attribute :outbound_http2_streams_avg, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    attribute :outbound_http2_streams_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # Main Repo checkout queue depth — the twin of `db_traffic_pool_queue_*`
    # above, for the primary (non-traffic) pool.
    attribute :db_main_pool_queue_avg, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    attribute :db_main_pool_queue_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # Adaptive systems — H2 flow control and the memory-pressure governor
    # both scale their limits at runtime, so these gauges track the moving
    # target rather than a fixed configuration value.

    # Effective H2 inbound window in bytes. `nil` means the interval had no
    # samples — never store a defaulted 0 here, since a real 0 would read as
    # "the window collapsed to nothing," which never actually happens.
    attribute :h2_window_bytes_min, :integer do
      allow_nil? true
      public? true
      constraints min: 0
    end

    attribute :h2_window_bytes_max, :integer, default: 0, public?: true, constraints: [min: 0]

    # Available system RAM in bytes. `MemoryPressure` returns `{0, 0}` before
    # its first poll, and those sentinel reads are skipped rather than folded
    # into the interval, so a boot interval reports `nil` here — not "no
    # RAM" — the same way `h2_window_bytes_min` does above.
    attribute :memory_available_min, :integer do
      allow_nil? true
      public? true
      constraints min: 0
    end

    attribute :memory_available_avg, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    # Last non-zero total-RAM reading in the interval.
    attribute :memory_total_bytes, :integer, default: 0, public?: true, constraints: [min: 0]

    # Stream-budget claims the janitor reclaimed from dead claimants DURING
    # this interval — a per-interval delta of a since-boot counter. Nonzero
    # means something is killing handlers while they hold budget slots.
    attribute :stream_budget_reclaimed, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # The held-bytes budget (`Proxy.HeldBytesBudget`) over the interval:
    # the bytes held for pipelines' bodies and steps (peak and average)
    # against the lowest limit in force, nil when the budget is off; the
    # longest its waiting line got; and what the line did in the interval,
    # deltas of its since-boot counts: claims granted after a wait, the
    # milliseconds they waited and the longest wait, and the refusals by
    # reason (wait ran out, line full, refused at once).
    attribute :held_memory_held_max, :integer, public?: true, constraints: [min: 0]
    attribute :held_memory_held_avg, :float, public?: true, constraints: [min: 0]
    attribute :held_memory_limit_min, :integer, public?: true, constraints: [min: 0]

    attribute :held_memory_waiting_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :held_memory_waited, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :held_memory_wait_ms, :integer, default: 0, public?: true, constraints: [min: 0]

    attribute :held_memory_wait_ms_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :held_memory_timed_out, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :held_memory_line_full, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :held_memory_refused, :integer, default: 0, public?: true, constraints: [min: 0]

    # Instance health (036) — the runtime's own load, sampled on the same
    # 500ms tick as the queue gauges above.

    # Scheduler utilisation per class, as a percentage of the wall time each
    # class was available. Split three ways because they saturate
    # independently: TLS and crypto NIFs run on the dirty CPU schedulers, so a
    # node can be pinned there while the normal schedulers look idle.
    #
    # ALL NULLABLE. Scheduler utilisation is a delta between two readings, so
    # a minute with fewer than two samples — a boot minute, a minute with
    # metrics disabled, a node whose wall-time counters never came on — has no
    # value at all. A defaulted 0.0 would draw a flat idle line across exactly
    # the window nobody measured, which is the opposite of the truth.
    attribute :cpu_normal_avg, :float do
      allow_nil? true
      public? true
      constraints min: 0, max: 100
    end

    attribute :cpu_normal_max, :float do
      allow_nil? true
      public? true
      constraints min: 0, max: 100
    end

    attribute :cpu_dirty_cpu_avg, :float do
      allow_nil? true
      public? true
      constraints min: 0, max: 100
    end

    attribute :cpu_dirty_cpu_max, :float do
      allow_nil? true
      public? true
      constraints min: 0, max: 100
    end

    attribute :cpu_dirty_io_avg, :float do
      allow_nil? true
      public? true
      constraints min: 0, max: 100
    end

    attribute :cpu_dirty_io_max, :float do
      allow_nil? true
      public? true
      constraints min: 0, max: 100
    end

    # Host one-minute load average divided by core count. Nullable for the
    # same reason: `:os_mon` may not be answering, and 0.0 would claim an idle
    # machine.
    attribute :load_per_core_avg, :float do
      allow_nil? true
      public? true
      constraints min: 0
    end

    attribute :load_per_core_max, :float do
      allow_nil? true
      public? true
      constraints min: 0
    end

    attribute :cpu_count, :integer, default: 0, public?: true, constraints: [min: 0]

    # Runtime memory by class. `binary` is the leak signal on a proxy: bodies
    # and TLS buffers are refc binaries, so growth shows there before it shows
    # in the total.
    attribute :beam_memory_total_avg, :float,
      default: 0.0,
      public?: true,
      constraints: [min: 0]

    attribute :beam_memory_total_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :beam_memory_processes_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :beam_memory_binary_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    attribute :beam_memory_ets_max, :integer,
      default: 0,
      public?: true,
      constraints: [min: 0]

    # The ceiling the runtime is actually bound by: a container memory limit
    # when one is set, the host's total RAM otherwise. Nullable — neither may
    # be readable yet — and paired with its source, because "4 GB" means a
    # different thing depending on which one it is. Note that
    # `memory_total_bytes` above is always the HOST figure, which inside a
    # container overstates the headroom this process has.
    attribute :memory_ceiling_bytes, :integer do
      allow_nil? true
      public? true
      constraints min: 0
    end

    attribute :memory_ceiling_source, :string do
      allow_nil? true
      public? true
      constraints max_length: 16
      description ~s(either "container" or "host" — which limit `memory_ceiling_bytes` came from)
    end

    # Open ports and live processes against the limits they are approaching.
    # These are read every tick whatever else is happening, so a 0 here is a
    # real measurement and the columns keep the defaulted-zero convention.
    #
    # `socket_ports_max` is the subset that are TCP/UDP/SCTP sockets, sampled
    # on the 5s tick because the walk is O(ports). It is NOT a connection
    # count — a TLS connection holds more than one port.
    attribute :port_count_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :port_count_max, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :port_limit, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :socket_ports_max, :integer, default: 0, public?: true, constraints: [min: 0]

    attribute :process_count_avg, :float, default: 0.0, public?: true, constraints: [min: 0]
    attribute :process_count_max, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :process_limit, :integer, default: 0, public?: true, constraints: [min: 0]

    # Reductions this node ran over the interval and the requests every tenant
    # served on it, as counts: the timeline divides their sums across nodes
    # for the rate (by `interval_seconds`) and the cost per request. A busy
    # node runs more than 2^31 reductions a minute, hence a bigint column.
    attribute :reductions, :integer, default: 0, public?: true, constraints: [min: 0]
    attribute :requests, :integer, default: 0, public?: true, constraints: [min: 0]

    timestamps()
  end
end

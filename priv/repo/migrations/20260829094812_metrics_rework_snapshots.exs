defmodule AlterneraProxy.Repo.Migrations.MetricsReworkSnapshots do
  @moduledoc """
  Feature 033 — performance metrics rework (spec clarification 1).

  `performance_metric_snapshots` is **dropped and recreated**, not altered.
  Pre-rework history is deliberately discarded: ~70 of its ~90 columns were
  structurally zero (their emitters were deleted by features 023/024), so
  the surviving rows describe a proxy that no longer exists.

  Why drop-and-recreate rather than the generated `ALTER TABLE`:

    * The table is `PARTITION BY LIST (tenant_id)` with a `perf_metrics_default`
      DEFAULT partition and per-tenant RANGE sub-partitions minted by
      `AlterneraProxy.Partition.Manager` (prefix `perf_metrics`, timestamp
      column `snapshot_at`). Dropping and re-adding ~60 columns across every
      existing partition is far more churn than recreating the parent, and
      leaves the sub-partitions holding rows in the old shape.
    * A CASCADE drop removes the sub-partitions with the parent; the
      maintenance worker re-creates them on demand for tenants that are still
      active. The DEFAULT partition is recreated here so writes never fail
      before the first tenant partition exists.

  The recreated DDL preserves EVERY structural property the rest of the
  system depends on:

    * `id uuid DEFAULT uuidv7()` — `for_tenant_in_range` filters on the id
      against UUIDv7 time bounds, so a v4 default would make historical range
      queries silently miss rows.
    * `PRIMARY KEY (tenant_id, id)` — the partition key must be part of the
      PK, and there is deliberately NO unique index on
      `(tenant_id, snapshot_at)`: PostgreSQL refuses to propagate a unique
      constraint into RANGE sub-partitions unless it includes the partition
      key, which is what broke every `create_tenant_partition/2` call before
      migration 20260711182908 removed it. Nothing upserts on it.
    * The `perf_metrics_default` DEFAULT partition, same name as before, so
      `Partition.Naming`'s prefix mapping keeps working unchanged.

  `system_metric_snapshots` is new and installation-global: a plain,
  unpartitioned table with no `tenant_id`. It holds the counters that were
  previously copied verbatim into EVERY tenant's row (secure-ingress
  handshakes, admission rejections, DB queue time, recording-buffer depth) —
  the N×-over-reporting defect this feature fixes.

  `down/0` restores the v1 column set (also by drop-and-recreate). It cannot
  restore v1 DATA — the rows are gone by design.
  """

  use Ecto.Migration

  def up do
    # ── 1. Installation-global snapshots (new, plain table) ────────────
    create table(:system_metric_snapshots, primary_key: false) do
      add :id, :uuid, null: false, default: fragment("uuidv7()"), primary_key: true
      add :node, :text, null: false
      add :snapshot_at, :utc_datetime_usec, null: false
      add :interval_seconds, :bigint, null: false, default: 60
      add :secure_handshakes, :bigint, default: 0
      add :secure_handshake_avg, :float, default: 0.0
      add :secure_handshake_p95, :float, default: 0.0
      add :secure_refusals, :bigint, default: 0
      add :preamble_ok, :bigint, default: 0
      add :preamble_refused, :bigint, default: 0
      add :client_cert_refusals, :bigint, default: 0
      add :plaintext_refusals, :bigint, default: 0
      add :reverse_accepts, :bigint, default: 0
      add :reverse_handshakes, :bigint, default: 0
      add :reverse_handshake_avg, :float, default: 0.0
      add :reverse_handshake_p95, :float, default: 0.0
      add :reverse_handshake_refusals, :bigint, default: 0
      add :reverse_unattributed_refusals, :bigint, default: 0
      add :admission_rejected, :bigint, default: 0
      add :accept_worker_rejected, :bigint, default: 0
      add :db_queue_avg, :float, default: 0.0
      add :db_queue_p95, :float, default: 0.0
      add :db_queue_max, :float, default: 0.0
      add :db_queue_samples, :bigint, default: 0
      add :exchange_depth_min, :bigint, default: 0
      add :exchange_depth_avg, :float, default: 0.0
      add :exchange_depth_max, :bigint, default: 0
      add :ws_message_depth_min, :bigint, default: 0
      add :ws_message_depth_avg, :float, default: 0.0
      add :ws_message_depth_max, :bigint, default: 0
      add :ws_session_depth_min, :bigint, default: 0
      add :ws_session_depth_avg, :float, default: 0.0
      add :ws_session_depth_max, :bigint, default: 0
      add :test_execution_depth_min, :bigint, default: 0
      add :test_execution_depth_avg, :float, default: 0.0
      add :test_execution_depth_max, :bigint, default: 0
      add :recording_errors, :bigint, default: 0

      add :inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")

      add :updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end

    # No secondary index: `in_range` filters on the UUIDv7 id, which the
    # primary key already orders by time, and retention pruning uses the
    # same id bounds. One row per node per minute keeps this table small.

    # ── 2. Per-tenant snapshots: drop + recreate partitioned ───────────
    # CASCADE takes the DEFAULT partition and every per-tenant
    # sub-partition with the parent.
    execute "DROP TABLE IF EXISTS performance_metric_snapshots CASCADE"

    execute """
    CREATE TABLE performance_metric_snapshots (
      id uuid DEFAULT uuidv7() NOT NULL,
      tenant_id uuid NOT NULL,
      snapshot_at timestamp without time zone NOT NULL,
      interval_seconds bigint NOT NULL DEFAULT 60,

      total_requests bigint DEFAULT 0,
      http1_requests bigint DEFAULT 0,
      http2_requests bigint DEFAULT 0,
      max_requests_per_second bigint DEFAULT 0,

      responses_2xx bigint DEFAULT 0,
      responses_3xx bigint DEFAULT 0,
      responses_4xx bigint DEFAULT 0,
      responses_5xx bigint DEFAULT 0,

      latency_avg double precision DEFAULT 0.0,
      latency_p50 double precision DEFAULT 0.0,
      latency_p95 double precision DEFAULT 0.0,
      latency_p99 double precision DEFAULT 0.0,
      latency_max double precision DEFAULT 0.0,
      latency_samples bigint DEFAULT 0,

      checkout_avg double precision DEFAULT 0.0,
      checkout_p50 double precision DEFAULT 0.0,
      checkout_p95 double precision DEFAULT 0.0,
      checkout_max double precision DEFAULT 0.0,
      checkout_samples bigint DEFAULT 0,
      checkout_full_count bigint DEFAULT 0,
      pool_drain_failures bigint DEFAULT 0,

      h2_acquire_avg double precision DEFAULT 0.0,
      h2_acquire_p95 double precision DEFAULT 0.0,
      h2_acquire_max double precision DEFAULT 0.0,
      h2_acquire_samples bigint DEFAULT 0,

      ssl_handshake_avg double precision DEFAULT 0.0,
      ssl_handshake_p95 double precision DEFAULT 0.0,
      ssl_handshake_max double precision DEFAULT 0.0,
      ssl_handshake_samples bigint DEFAULT 0,

      overhead_auth_avg double precision DEFAULT 0.0,
      overhead_auth_p95 double precision DEFAULT 0.0,
      overhead_routing_avg double precision DEFAULT 0.0,
      overhead_routing_p95 double precision DEFAULT 0.0,
      overhead_test_matching_avg double precision DEFAULT 0.0,
      overhead_test_matching_p95 double precision DEFAULT 0.0,

      h2_connections_opened bigint DEFAULT 0,
      h2_connections_closed bigint DEFAULT 0,
      h2_connection_failures bigint DEFAULT 0,
      h2_streams_opened bigint DEFAULT 0,
      h2_streams_refused bigint DEFAULT 0,
      h2_bridge_allowed bigint DEFAULT 0,
      h2_bridge_refused bigint DEFAULT 0,
      h2_send_queue_overflows bigint DEFAULT 0,

      ws_sessions_opened bigint DEFAULT 0,
      ws_sessions_closed bigint DEFAULT 0,
      ws_upgrade_failures bigint DEFAULT 0,
      ws_upgrade_avg double precision DEFAULT 0.0,
      ws_upgrade_p95 double precision DEFAULT 0.0,
      ws_upgrade_samples bigint DEFAULT 0,
      ws_messages_c2u bigint DEFAULT 0,
      ws_messages_u2c bigint DEFAULT 0,
      ws_bytes_c2u bigint DEFAULT 0,
      ws_bytes_u2c bigint DEFAULT 0,

      front_door_refusals bigint DEFAULT 0,

      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      PRIMARY KEY (tenant_id, id)
    ) PARTITION BY LIST (tenant_id)
    """

    execute "CREATE TABLE perf_metrics_default PARTITION OF performance_metric_snapshots DEFAULT"
  end

  def down do
    drop table(:system_metric_snapshots)

    execute "DROP TABLE IF EXISTS performance_metric_snapshots CASCADE"

    # The v1 shape as of migration 20260829075603 (the last pre-rework
    # change to this table). Data is NOT restored — `up/0` discarded it.
    execute """
    CREATE TABLE performance_metric_snapshots (
      id uuid DEFAULT uuidv7() NOT NULL,
      tenant_id uuid NOT NULL,
      snapshot_at timestamp without time zone NOT NULL,
      interval_seconds bigint NOT NULL,
      total_requests bigint,
      http1_requests bigint,
      http2_requests bigint,
      latency_avg double precision,
      latency_p50 double precision,
      latency_p95 double precision,
      latency_p99 double precision,
      latency_max double precision,
      latency_samples bigint,
      checkout_latency_avg double precision,
      checkout_latency_p95 double precision,
      checkout_latency_max double precision,
      checkout_latency_samples bigint,
      h2_acquire_latency_avg double precision DEFAULT 0.0,
      h2_acquire_latency_p95 double precision DEFAULT 0.0,
      h2_acquire_latency_max double precision DEFAULT 0.0,
      h2_acquire_latency_samples bigint DEFAULT 0,
      ssl_handshake_avg double precision,
      ssl_handshake_p95 double precision,
      ssl_handshake_max double precision,
      ssl_handshake_samples bigint,
      idle_timeouts bigint,
      connections_closed bigint,
      http2_connections_created bigint,
      http2_connections_exhausted bigint,
      http2_stream_contention bigint,
      http2_queue_waits bigint,
      http2_queue_timeouts bigint,
      http2_fallbacks bigint,
      http2_streams_refused bigint,
      http2_goaway bigint,
      db_queue_time_avg double precision,
      db_queue_time_p95 double precision,
      db_queue_time_max double precision,
      db_queue_time_samples bigint,
      overhead_auth_avg double precision,
      overhead_auth_p95 double precision,
      overhead_routing_avg double precision,
      overhead_routing_p95 double precision,
      overhead_request_prep_avg double precision,
      overhead_request_prep_p95 double precision,
      overhead_connect_setup_avg double precision,
      overhead_connect_setup_p95 double precision,
      overhead_broadcast_avg double precision,
      overhead_broadcast_p95 double precision,
      overhead_resp_proc_avg double precision,
      overhead_resp_proc_p95 double precision,
      overhead_response_send_avg double precision,
      overhead_response_send_p95 double precision,
      overhead_test_matching_avg double precision,
      overhead_test_matching_p95 double precision,
      total_overhead_avg double precision,
      total_overhead_p95 double precision,
      total_overhead_max double precision,
      max_requests_per_second bigint,
      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      h2_hpax_decode_avg double precision DEFAULT 0.0,
      h2_hpax_decode_p95 double precision DEFAULT 0.0,
      h2_upstream_call_avg double precision DEFAULT 0.0,
      h2_upstream_call_p95 double precision DEFAULT 0.0,
      h2_hpax_encode_avg double precision DEFAULT 0.0,
      h2_hpax_encode_p95 double precision DEFAULT 0.0,
      h2_task_schedule_avg double precision DEFAULT 0.0,
      h2_task_schedule_p95 double precision DEFAULT 0.0,
      h2_writer_completion_avg double precision DEFAULT 0.0,
      h2_writer_completion_p95 double precision DEFAULT 0.0,
      h1_overhead_avg double precision DEFAULT 0.0,
      h1_overhead_p95 double precision DEFAULT 0.0,
      h1_overhead_max double precision DEFAULT 0.0,
      h2_overhead_avg double precision DEFAULT 0.0,
      h2_overhead_p95 double precision DEFAULT 0.0,
      h2_overhead_max double precision DEFAULT 0.0,
      h1_response_time_avg double precision DEFAULT 0.0,
      h1_response_time_p95 double precision DEFAULT 0.0,
      h2_response_time_avg double precision DEFAULT 0.0,
      h2_response_time_p95 double precision DEFAULT 0.0,
      stream_budget_exhausted bigint DEFAULT 0,
      stream_budget_decreases bigint DEFAULT 0,
      stream_budget_increases bigint DEFAULT 0,
      http2_rst_stream_flow_timeout bigint DEFAULT 0,
      PRIMARY KEY (tenant_id, id)
    ) PARTITION BY LIST (tenant_id)
    """

    execute "CREATE TABLE perf_metrics_default PARTITION OF performance_metric_snapshots DEFAULT"
  end
end

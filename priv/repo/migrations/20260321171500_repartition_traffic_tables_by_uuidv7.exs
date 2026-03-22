defmodule ReactiveProxy.Repo.Migrations.RepartitionTrafficTablesByUuidv7 do
  @moduledoc """
  Repartitions all 10 traffic tables to use UUIDv7-based partitioning.

  WARNING: This migration DROP CASCADE's all 10 traffic tables and recreates them.
  ALL EXISTING TRAFFIC DATA WILL BE PERMANENTLY DELETED.
  Run `./scripts/backup_db.sh` before migrating to preserve non-traffic data.
  This migration is NOT reversible.

  Changes:
  - PK: (tenant_id, timestamp_col, id) → (tenant_id, id)
  - Sub-partition: RANGE on timestamp_col → RANGE on id
  - Drops the separate (tenant_id, id) index (PK now covers it)
  - Adds helper function uuidv7_from_timestamp() for computing partition bounds

  Since UUIDv7 encodes millisecond timestamps, id-based partitioning gives:
  - Automatic partition pruning on ID lookups
  - Time ordering without a separate timestamp in the PK
  - Simpler 2-column PK
  """

  use Ecto.Migration

  def up do
    unless System.get_env("CONFIRM_DATA_LOSS") == "yes" do
      raise Ecto.MigrationError,
        message: """
        This migration DELETES ALL TRAFFIC DATA in all 10 partitioned tables.
        Run ./scripts/backup_db.sh first to preserve non-traffic data.
        Set CONFIRM_DATA_LOSS=yes to proceed:

            CONFIRM_DATA_LOSS=yes mix ecto.migrate
        """
    end

    # Create a SQL helper function for computing UUIDv7 partition bounds.
    # NOTE: This function is a psql/migration-time utility only — it is NOT called
    # by any Elixir application code. All bound computation in the app uses
    # ReactiveProxy.Partition.UUIDv7.from_date/1 instead.
    execute """
    CREATE OR REPLACE FUNCTION uuidv7_from_timestamp(ts timestamptz)
    RETURNS uuid
    LANGUAGE sql
    IMMUTABLE PARALLEL SAFE STRICT
    AS $$
      SELECT encode(
        set_byte(
          set_byte(
            overlay(
              decode('00000000000000000000000000000000', 'hex')
              placing substring(int8send(floor(extract(epoch FROM ts) * 1000)::bigint) from 3)
              from 1 for 6
            ),
            6, x'70'::int
          ),
          8, x'80'::int
        ),
        'hex'
      )::uuid;
    $$
    """

    # Drop and recreate all 10 traffic tables with new PK (tenant_id, id)
    # CASCADE drops all child partitions, indexes, and FK references

    # 1. http_exchanges
    execute "DROP TABLE IF EXISTS http_exchanges CASCADE"

    execute """
    CREATE TABLE http_exchanges (
      id uuid DEFAULT uuidv7() NOT NULL,
      method text NOT NULL,
      url text NOT NULL,
      request_headers jsonb DEFAULT '{}'::jsonb,
      query_params jsonb DEFAULT '{}'::jsonb,
      request_text_body text,
      request_binary_body bytea,
      request_body_file_path text,
      request_content_type text,
      request_body_size bigint DEFAULT 0,
      request_storage_type text,
      request_is_truncated boolean DEFAULT false,
      client_ip text,
      user_agent text,
      requested_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      auth_method text,
      auth_ip text,
      status_code bigint,
      response_headers jsonb DEFAULT '{}'::jsonb,
      response_text_body text,
      response_binary_body bytea,
      response_body_file_path text,
      response_content_type text,
      response_body_size bigint DEFAULT 0,
      response_storage_type text,
      response_is_truncated boolean DEFAULT false,
      response_time_us bigint,
      retry_count bigint DEFAULT 0,
      responded_at timestamp without time zone,
      created_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      tenant_id uuid NOT NULL,
      proxy_user_id uuid,
      rules_applied boolean DEFAULT false NOT NULL,
      applied_rule_ids uuid[] DEFAULT ARRAY[]::uuid[],
      protocol_version varchar(255) DEFAULT 'HTTP/1.1',
      protocol_negotiated boolean DEFAULT false,
      alpn_protocol varchar(255),
      upgrade_method varchar(255),
      http2_stream_id integer,
      http2_multiplexed boolean DEFAULT false,
      http2_streams_active integer,
      connection_reused boolean DEFAULT false,
      client_protocol text DEFAULT 'HTTP/1.1',
      compiled_rules_version bigint,
      rule_evaluation_time_us bigint,
      rule_evaluation_mode text,
      request_body_decompressed boolean DEFAULT false,
      response_body_decompressed boolean DEFAULT false,
      test_executed boolean DEFAULT false,
      executed_test_id uuid,
      test_execution_id uuid,
      test_assertion_failed boolean DEFAULT false,
      inbound_connection_id uuid,
      outbound_connection_id uuid,
      proxy_overhead_us bigint,
      outbound_time_us bigint,
      PRIMARY KEY (tenant_id, id)
    ) PARTITION BY LIST (tenant_id)
    """

    # Default partition for unknown tenants
    execute """
    CREATE TABLE http_exchanges_default_partition
    PARTITION OF http_exchanges DEFAULT
    """

    # Indexes for connection tracking
    execute "CREATE INDEX http_exchanges_inbound_connection_id_idx ON http_exchanges (inbound_connection_id)"

    execute "CREATE INDEX http_exchanges_outbound_connection_id_idx ON http_exchanges (outbound_connection_id)"

    # 2. certificate_errors
    execute "DROP TABLE IF EXISTS certificate_errors CASCADE"

    execute """
    CREATE TABLE certificate_errors (
      id uuid DEFAULT uuidv7() NOT NULL,
      tenant_id uuid NOT NULL,
      host text NOT NULL,
      port bigint NOT NULL,
      error_type text NOT NULL,
      error_message text NOT NULL,
      error_direction text NOT NULL,
      server_certificate_pem text,
      server_certificate_chain text[] DEFAULT '{}'::text[] NOT NULL,
      http_exchange_id uuid,
      occurred_at timestamp without time zone NOT NULL,
      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      inbound_connection_id uuid,
      PRIMARY KEY (tenant_id, id)
    ) PARTITION BY LIST (tenant_id)
    """

    execute "CREATE TABLE cert_errors_default PARTITION OF certificate_errors DEFAULT"

    # 3. inbound_connections
    execute "DROP TABLE IF EXISTS inbound_connections CASCADE"

    execute """
    CREATE TABLE inbound_connections (
      id uuid DEFAULT uuidv7() NOT NULL,
      connection_id text NOT NULL,
      connection_type text NOT NULL,
      client_ip text NOT NULL,
      client_port bigint,
      target_host text,
      target_port bigint,
      tls_version text,
      cipher_suite text,
      alpn_protocol text,
      sni_hostname text,
      proxy_cert_fingerprint text,
      proxy_cert_subject text,
      proxy_cert_valid_until timestamp without time zone,
      connected_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      disconnected_at timestamp without time zone,
      close_reason text,
      handshake_duration_us bigint,
      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      tenant_id uuid NOT NULL,
      server_cert_fingerprint text,
      server_cert_subject text,
      server_cert_issuer text,
      auth_method text,
      total_request_count bigint DEFAULT 0,
      bytes_sent bigint DEFAULT 0,
      bytes_received bigint DEFAULT 0,
      PRIMARY KEY (tenant_id, id)
    ) PARTITION BY LIST (tenant_id)
    """

    execute "CREATE TABLE inbound_conn_default PARTITION OF inbound_connections DEFAULT"

    # 4. outbound_connections
    execute "DROP TABLE IF EXISTS outbound_connections CASCADE"

    execute """
    CREATE TABLE outbound_connections (
      id uuid DEFAULT uuidv7() NOT NULL,
      pool_type text NOT NULL,
      host text NOT NULL,
      port bigint NOT NULL,
      connection_type text NOT NULL,
      tls_version text,
      cipher_suite text,
      alpn_protocol text,
      server_cert_fingerprint text,
      server_cert_subject text,
      server_cert_issuer text,
      server_cert_valid_from timestamp without time zone,
      server_cert_valid_until timestamp without time zone,
      server_cert_key_type text,
      server_cert_key_size bigint,
      connected_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      disconnected_at timestamp without time zone,
      close_reason text,
      handshake_duration_us bigint,
      max_concurrent_streams bigint,
      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      tenant_id uuid NOT NULL,
      initial_window_size bigint,
      server_cert_san text,
      connection_reuse_count bigint DEFAULT 0,
      total_request_count bigint DEFAULT 0,
      bytes_sent bigint DEFAULT 0,
      bytes_received bigint DEFAULT 0,
      PRIMARY KEY (tenant_id, id)
    ) PARTITION BY LIST (tenant_id)
    """

    execute "CREATE TABLE outbound_conn_default PARTITION OF outbound_connections DEFAULT"

    # 5. passthrough_stats
    execute "DROP TABLE IF EXISTS passthrough_stats CASCADE"

    execute """
    CREATE TABLE passthrough_stats (
      id uuid DEFAULT uuidv7() NOT NULL,
      tenant_id uuid NOT NULL,
      period_start timestamp without time zone NOT NULL,
      period_end timestamp without time zone NOT NULL,
      stats_type varchar NOT NULL,
      host varchar NOT NULL,
      aggregation_level text NOT NULL,
      connection_count integer,
      request_count integer,
      bytes_sent bigint,
      bytes_received bigint,
      total_response_time_us bigint,
      min_response_time_us integer,
      max_response_time_us integer,
      avg_response_time_us integer,
      status_codes jsonb,
      fallback_reasons jsonb,
      last_request_at timestamp without time zone,
      last_request_host varchar,
      reason varchar,
      rate_limit_window varchar,
      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      PRIMARY KEY (tenant_id, id)
    ) PARTITION BY LIST (tenant_id)
    """

    execute "CREATE TABLE pass_stats_default PARTITION OF passthrough_stats DEFAULT"

    # 6. performance_metric_snapshots
    execute "DROP TABLE IF EXISTS performance_metric_snapshots CASCADE"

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

    # 7. rule_executions
    execute "DROP TABLE IF EXISTS rule_executions CASCADE"

    execute """
    CREATE TABLE rule_executions (
      id uuid DEFAULT uuidv7() NOT NULL,
      routing_rule_id uuid NOT NULL,
      tenant_id uuid NOT NULL,
      exchange_id uuid,
      request_id text,
      method text,
      original_url text,
      transformed_url text,
      conditions_matched boolean,
      transformations_applied jsonb DEFAULT '{}'::jsonb,
      execution_time_ms double precision,
      success boolean,
      error_message text,
      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      PRIMARY KEY (tenant_id, id)
    ) PARTITION BY LIST (tenant_id)
    """

    execute "CREATE TABLE rule_exec_default PARTITION OF rule_executions DEFAULT"

    # 8. test_executions
    execute "DROP TABLE IF EXISTS test_executions CASCADE"

    execute """
    CREATE TABLE test_executions (
      id uuid DEFAULT uuidv7() NOT NULL,
      test_id uuid NOT NULL,
      http_exchange_id uuid,
      tenant_id uuid NOT NULL,
      match_type varchar,
      matched_conditions jsonb,
      execution_type varchar,
      execution_result varchar,
      assertion_results jsonb,
      failure_reason text,
      matching_duration_ms integer,
      execution_duration_ms integer,
      response_time_us integer,
      request_snapshot jsonb,
      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      triggered_by text DEFAULT 'manual',
      request_sent_at timestamp without time zone,
      response_received_at timestamp without time zone,
      response_snapshot jsonb DEFAULT '{}'::jsonb,
      scenario_execution_id uuid,
      variables_used jsonb DEFAULT '{}'::jsonb,
      environment_id uuid,
      PRIMARY KEY (tenant_id, id)
    ) PARTITION BY LIST (tenant_id)
    """

    execute "CREATE TABLE test_exec_default PARTITION OF test_executions DEFAULT"

    # 9. websocket_messages
    execute "DROP TABLE IF EXISTS websocket_messages CASCADE"

    execute """
    CREATE TABLE websocket_messages (
      id uuid DEFAULT uuidv7() NOT NULL,
      tenant_id uuid NOT NULL,
      session_id uuid NOT NULL,
      direction text NOT NULL,
      message_type text NOT NULL,
      opcode bigint NOT NULL,
      payload_size bigint DEFAULT 0,
      payload_preview text,
      payload_text text,
      payload_binary bytea,
      payload_storage_type text DEFAULT 'inline_text',
      payload_file_path text,
      is_truncated boolean DEFAULT false,
      is_masked boolean DEFAULT false,
      is_compressed boolean DEFAULT false,
      is_fragmented boolean DEFAULT false,
      "timestamp" timestamp without time zone NOT NULL,
      sequence_number bigint NOT NULL,
      metadata jsonb DEFAULT '{}'::jsonb,
      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      PRIMARY KEY (tenant_id, id)
    ) PARTITION BY LIST (tenant_id)
    """

    execute "CREATE TABLE ws_messages_default PARTITION OF websocket_messages DEFAULT"

    # 10. websocket_sessions
    execute "DROP TABLE IF EXISTS websocket_sessions CASCADE"

    execute """
    CREATE TABLE websocket_sessions (
      id uuid DEFAULT uuidv7() NOT NULL,
      session_id text NOT NULL,
      tenant_id uuid NOT NULL,
      client_ip text NOT NULL,
      client_port bigint NOT NULL,
      upstream_url text NOT NULL,
      upstream_host text NOT NULL,
      upstream_port bigint NOT NULL,
      protocol text DEFAULT 'ws' NOT NULL,
      status text NOT NULL,
      connected_at timestamp without time zone NOT NULL,
      disconnected_at timestamp without time zone,
      bytes_sent bigint DEFAULT 0,
      bytes_received bigint DEFAULT 0,
      messages_sent bigint DEFAULT 0,
      messages_received bigint DEFAULT 0,
      close_code bigint,
      close_reason text,
      headers jsonb DEFAULT '{}'::jsonb,
      metadata jsonb DEFAULT '{}'::jsonb,
      query_params jsonb,
      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      inbound_connection_id uuid,
      PRIMARY KEY (tenant_id, id)
    ) PARTITION BY LIST (tenant_id)
    """

    execute "CREATE TABLE ws_sessions_default PARTITION OF websocket_sessions DEFAULT"
  end

  def down do
    # This migration is not reversible — old partition scheme would need
    # the full original migration chain to recreate
    raise Ecto.MigrationError, message: "This migration is not reversible"
  end
end

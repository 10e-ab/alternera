defmodule AlterneraProxy.Repo.Migrations.CreatePartitionedHttpExchanges do
  @moduledoc """
  Creates the partitioned http_exchanges table structure.

  This creates a parallel table for partition-based cleanup:
  - Parent table: http_exchanges_partitioned (partitioned by LIST on tenant_id)
  - Tenant partitions: http_exchanges_tenant_{short_id} (partitioned by RANGE on requested_at)
  - Week partitions: http_exchanges_tenant_{short_id}_{year}w{week}

  The actual data migration and cutover happens in a separate migration.
  """

  use Ecto.Migration

  def up do
    # Create the parent partitioned table with the same columns as http_exchanges
    # Key difference: PRIMARY KEY includes requested_at (partition key requirement)
    execute """
    CREATE TABLE http_exchanges_partitioned (
      id uuid NOT NULL DEFAULT gen_random_uuid(),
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
      requested_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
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
      response_time_ms bigint,
      retry_count bigint DEFAULT 0,
      responded_at timestamp without time zone,
      created_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      tenant_id uuid NOT NULL,
      proxy_user_id uuid,
      rules_applied boolean NOT NULL DEFAULT false,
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

      -- PK order optimized for main query: WHERE tenant_id = X ORDER BY requested_at DESC
      -- PostgreSQL uses backward index scan for DESC on ASC index
      PRIMARY KEY (tenant_id, requested_at, id)
    ) PARTITION BY LIST (tenant_id)
    """

    # Create default partition for unknown/new tenants
    execute """
    CREATE TABLE http_exchanges_default
    PARTITION OF http_exchanges_partitioned
    DEFAULT
    """

    # No additional indexes needed - PK supports main query pattern via backward scan
  end

  def down do
    execute "DROP TABLE IF EXISTS http_exchanges_partitioned CASCADE"
  end
end

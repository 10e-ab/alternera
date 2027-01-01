defmodule Alternera.Mcp.SettingsTools do
  @moduledoc """
  MCP tools for reading and updating tenant settings.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  alias Alternera.Accounts.Tenant
  alias Alternera.Licensing.FeatureNotLicensed
  alias Alternera.Mcp.ToolFailure
  alias Alternera.Policies.SuperAdminCheck
  alias Ash.Resource.Info
  require Logger

  # Field groups are NOT hand-copied here. They are derived from
  # `Tenant.settings_field_groups/0` — the single source of truth every
  # settings surface (export/import, these MCP tools, guard tests) reads
  # from, so this module can never drift from the Tenant resource's actual
  # field groups the way the old hand-copied lists did.

  json_api do
    type "settings-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/settings", :get_tenant_settings
      route :patch, "/tree-views", :update_tenant_tree_views
      route :patch, "/triggers", :update_tenant_triggers
      route :patch, "/async", :update_tenant_async
      route :patch, "/store", :update_tenant_store
    end
  end

  actions do
    action :get_tenant_settings, :map do
      description """
      Read all settings for the current tenant, grouped by category.

      Returns settings organized into: basic, masking, recording, protocol,
      retention, rate_limits, pool, storage, monitor, connection_quota, store,
      testing, tree_views, reverse_proxy.
      """

      run fn _input, context ->
        try do
          {tenant, _opts} = load_tenant(context)

          groups =
            Map.new(Tenant.settings_field_groups(), fn {group, _action, fields} ->
              {group, format_fields(tenant, fields)}
            end)

          {:ok,
           Map.merge(groups, %{
             id: tenant.id,
             updated_at: tenant.updated_at
           })}
        rescue
          error ->
            Logger.error("Error in get_tenant_settings: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        end
      end
    end

    action :update_tenant_basic, :map do
      description "Update basic tenant settings: name, disabled."

      argument :name, :string do
        description "Tenant name"
      end

      argument :disabled, :boolean do
        description "Whether tenant is disabled"
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_basic)
      end
    end

    action :update_tenant_masking, :map do
      description """
      Update data masking and redaction settings.

      Fields: mask_headers (array), mask_query_params (array), mask_body_patterns (array),
      allow_filter_on_masked_data (boolean), redaction_enabled (boolean),
      redact_headers (array), redact_query_params (array), redact_body_patterns (array),
      assistant_data_access ("config_only", "masked" or "unmasked").
      """

      argument :mask_headers, {:array, :string} do
        description "Header names to mask in UI"
      end

      argument :mask_query_params, {:array, :string} do
        description "Query param names to mask in UI"
      end

      argument :mask_body_patterns, {:array, :string} do
        description "Regex patterns for masking body data"
      end

      argument :allow_filter_on_masked_data, :boolean do
        description "Whether searches may match masked header, query-param and body values (default false: they are skipped)"
      end

      argument :redaction_enabled, :boolean do
        description "Enable permanent redaction before storage"
      end

      argument :redact_headers, {:array, :string} do
        description "Headers to permanently redact"
      end

      argument :redact_query_params, {:array, :string} do
        description "Query params to permanently redact"
      end

      argument :redact_body_patterns, {:array, :string} do
        description "Regex patterns for permanent body redaction"
      end

      argument :assistant_data_access, :atom do
        description "What the in-app assistant may read of this tenant's recorded traffic: config_only (no traffic tools), masked (traffic as a plain member sees it) or unmasked (what the asking user may see)"
        constraints one_of: [:config_only, :masked, :unmasked]
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_masking)
      end
    end

    action :update_tenant_recording, :map do
      description """
      Update recording mode and host settings.

      Fields: recording_mode ("record_all" or "record_selected"),
      database_outage_policy, spool_full_policy, recorded_hosts (array),
      ignored_hosts (array), save_large_payload_to_file_domains (array),
      websocket_close_on_recording_stop (boolean), pipeline_calls_send_traceparent (boolean),
      correlation_header (string, null for none).
      """

      argument :recording_mode, :atom do
        description "Recording mode: record_all or record_selected"
        constraints one_of: [:record_all, :record_selected]
      end

      argument :database_outage_policy, :atom do
        description "What traffic does while the recording database is unreachable and a recording buffer is above its high mark: hold (default; it waits), pass (it goes on unrecorded; a notification says how many), refuse (503 with Retry-After before any upstream is dialled; what is in flight goes as under pass) or spool (recordings go to disk and are stored later; hold while the installation's Database offline mode is off)."
        constraints one_of: [:hold, :pass, :refuse, :spool]
      end

      argument :spool_full_policy, :atom do
        description "With spool: what traffic does when the disk space for it is used up, as above; default hold."
        constraints one_of: [:hold, :pass, :refuse]
      end

      argument :recorded_hosts, {:array, :string} do
        description "Hosts to record (when recording_mode is record_selected). Each entry is a host (example.com: that host only) or *.example.com (every host below example.com at any depth, never example.com itself); a domain and its subdomains take both. Other wildcards are refused."
      end

      argument :ignored_hosts, {:array, :string} do
        description "Hosts to ignore (pass through without recording). Each entry is a host (example.com: that host only) or *.example.com (every host below example.com at any depth, never example.com itself); a domain and its subdomains take both. Other wildcards are refused."
      end

      argument :save_large_payload_to_file_domains, {:array, :string} do
        description "Domains whose large payloads save to files. Each entry is a host (example.com: that host only) or *.example.com (every host below example.com at any depth, never example.com itself); a domain and its subdomains take both. Other wildcards are refused."
      end

      argument :websocket_close_on_recording_stop, :boolean do
        description "When recording of a WebSocket session stops (a malformed frame, or compressed data that inflates past the recorder's ceiling), close the session instead of relaying the rest unrecorded. Off by default: the session continues and its session row carries the reason recording stopped."
      end

      argument :pipeline_calls_send_traceparent, :boolean do
        description "Pipeline calls carry a W3C traceparent naming the exchange's trace, so a backend can match its logs to the proxy's recordings. A Request step's trace_context setting overrides it. This setting leaves the client's forwarded request alone; a reverse site's own Send traceparent covers that. Off by default."
      end

      argument :correlation_header, :string do
        description "Request header whose value ties an inbound request to its backend calls, such as x-correlation-id; recorded as correlation_id. Null for none"
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_recording)
      end
    end

    action :update_tenant_protocol, :map do
      description """
      Update protocol preferences and SSL settings.

      Includes SSL skip-list management via ssl_skip_verification_hostnames (array of hostnames/wildcards).

      Fields: outbound_protocol_preference, inbound_protocol_preference, websocket_enabled,
      allowed_inbound_protocols, allowed_outbound_protocols, protocol_bridging,
      allowed_protocol_bridges, retry_policy, enable_response_decompression,
      ssl_verification_mode, ssl_skip_verification_hostnames, trusted_roots_dropped_policy,
      key_exchange_upstream, key_exchange_client (+ _report_only), minimum_tls_version,
      key_exchange_exceptions,
      body_inspect_max_bytes,
      body_matching_enabled, body_transformations_enabled, body_match_max_bytes,
      spool_threshold_bytes, script_cache_max_entries, pipeline_error_detail,
      streaming_bridge_h2_to_h1, streaming_bridge_h1_to_h2, bridge_refusal_action.
      """

      argument :outbound_protocol_preference, :atom do
        description "Outbound protocol: http1 or http2"
        constraints one_of: [:http1, :http2]
      end

      argument :inbound_protocol_preference, :atom do
        description "Inbound protocol: http1 or http2"
        constraints one_of: [:http1, :http2]
      end

      argument :websocket_enabled, :boolean do
        description "Enable WebSocket support"
      end

      # The three lists are the tenant's (`Tenant.valid_inbound_protocols/0`
      # and its siblings; `settings_tools_test.exs` holds them equal), so an
      # unknown word is refused with the values it may take.
      argument :allowed_inbound_protocols, {:array, :atom} do
        description "Allowed inbound protocols (http1, https1, h2c, h2, ws, wss)"
        constraints items: [one_of: [:http1, :https1, :h2c, :h2, :ws, :wss]]
      end

      argument :allowed_outbound_protocols, {:array, :atom} do
        description "Allowed outbound protocols (http1, https1, h2c, h2)"
        constraints items: [one_of: [:http1, :https1, :h2c, :h2]]
      end

      argument :protocol_bridging, :atom do
        description "Protocol bridging policy: any, same_only, upgrade_only, explicit"
        constraints one_of: [:any, :same_only, :upgrade_only, :explicit]
      end

      argument :allowed_protocol_bridges, {:array, :atom} do
        description "Explicit allowed protocol bridges (client side_upstream side): http1_http1, http1_h2c, h2c_http1, h2c_h2c, https1_https1, https1_h2, h2_https1, h2_h2"

        constraints items: [
                      one_of: [
                        :http1_http1,
                        :http1_h2c,
                        :h2c_http1,
                        :h2c_h2c,
                        :https1_https1,
                        :https1_h2,
                        :h2_https1,
                        :h2_h2
                      ]
                    ]
      end

      argument :retry_policy, :atom do
        description "Retry policy: disabled, safe, idempotent, all_methods"
        constraints one_of: [:disabled, :safe, :idempotent, :all_methods]
      end

      argument :enable_response_decompression, :boolean do
        description "Auto-decompress gzip/deflate/brotli responses"
      end

      argument :ssl_verification_mode, :atom do
        description "SSL verification: verify_peer, verify_peer_custom_ca, verify_none"
        constraints one_of: [:verify_peer, :verify_peer_custom_ca, :verify_none]
      end

      argument :ssl_skip_verification_hostnames, {:array, :string} do
        description "Hostnames to skip SSL verification. Each entry is a host (example.com: that host only) or *.example.com (every host below example.com at any depth, never example.com itself); a domain and its subdomains take both. Other wildcards are refused."
      end

      argument :trusted_roots_dropped_policy, :atom do
        description "What happens, for this tenant, to a root Mozilla removed from its root store: inherit (as the installation says) or disable (turned off for this tenant). Setting it here turns nothing off at once; set_tenant_trust_options also turns off the removed roots the tenant trusts now."
        constraints one_of: [:inherit, :disable]
      end

      argument :key_exchange_upstream, :atom do
        description "Post-quantum key exchange when dialing: prefer or require"
        constraints one_of: [:prefer, :require]
      end

      argument :key_exchange_upstream_report_only, :boolean do
        description "Require only marks, does not refuse"
      end

      argument :key_exchange_client, :atom do
        description "Same, for clients connecting to the proxy"
        constraints one_of: [:prefer, :require]
      end

      argument :key_exchange_client_report_only, :boolean

      argument :minimum_tls_version, :atom do
        constraints one_of: [:tls12, :tls13]
      end

      argument :key_exchange_exceptions, {:array, :map} do
        description "Whole list of {pattern, direction: upstream|client, setting: allow_classical|classical_only|require, reason}"
      end

      argument :body_inspect_max_bytes, :integer do
        description "Max request/response body bytes buffered for pipeline/mock inspection on the streaming path (recording, spy buffering, body assertions); a non-positive value falls back to the inline storage threshold. Maximum 2097152 (2 MiB), which bounds what one exchange makes the proxy hold in memory; a pipeline that needs a larger body sets its own body_max_bytes"
      end

      argument :body_matching_enabled, :boolean do
        description "Allow a pipeline or a test (mock or spy) to match on the request body. Performance cost: every request whose cheap conditions (method/host/path/headers/query) already satisfy a body-matching pipeline or test has its body held in memory until matching completes, and the upstream does not see the request until the client has finished sending it. Off by default."
      end

      argument :body_transformations_enabled, :boolean do
        description "Allow pipelines to run body steps: Transform (text replace/append/prepend/regex, JSON set/remove/merge), a Script that reads or writes a body, and Map. A side whose body steps all stream (Transform with only Replace/Append/Prepend, a Script with each, Map over the root array) is changed as it passes, not held. Otherwise the body is held (in memory up to spool_threshold_bytes, in a file past it) up to body_inspect_max_bytes, or a matched pipeline's larger body_max_bytes (0 = the instance's ceiling), then decoded (gzip, deflate, br, zstd), transformed, re-compressed with its original coding and sent with a new Content-Length: the upstream or client sees nothing until the whole body has arrived. A body over the tenant's cap or a pipeline's limit, a coding the proxy cannot decode, a 206, a text/event-stream response or a body past a held-body budget is not held: each pipeline's over_limit decides, refuse (default) failing its first body step (body_too_large for a size, body_unavailable otherwise) and bypass forwarding the body untouched, the execution recording why; a HEAD/204/304 response or a request without a body goes as it is. Off by default: no body step runs, so a refusing pipeline's body steps fail with body_unavailable and a bypassing one's are skipped while every body streams. Turning it off here is not confirmed first (the Tenant Settings page lists the affected pipelines before it saves): list the tenant's pipelines with body steps before you turn it off."
      end

      argument :body_match_max_bytes, :integer do
        description "Largest request body, in bytes, buffered before applying a pipeline or matching a test with a body condition (only relevant when body_matching_enabled is true). A larger body is forwarded without being matched on its content. Maximum 1048576 (1 MiB): the body is held in memory before the request is forwarded."
      end

      argument :spool_threshold_bytes, :integer do
        description "Above this many bytes a body a pipeline holds is written to the body storage directory while its steps run. Default 1048576 (1 MiB), minimum 65536, maximum 1073741824 (1 GiB)."
      end

      argument :script_cache_max_entries, :integer do
        description "How many compiled Script steps the tenant keeps ready to run, least recently used dropped first. Raise it when the tenant runs more distinct scripts than this. Default 256, minimum 1, maximum 2048."
      end

      argument :pipeline_error_detail, :atom do
        description "What the OData error answering a pipeline failure no try and no On error answered tells the client: none (the error's code, a fixed message, the request id and an upstream's own code; the default), pipeline (also the pipeline, the step and the error's own message) or full (also the call a Request step made, a secret as its reference, and the upstream's own message)."
        constraints one_of: [:none, :pipeline, :full]
      end

      argument :streaming_bridge_h2_to_h1, :atom do
        description "H2-to-H1 bridge control: auto, force_on, or disabled"
        constraints one_of: [:auto, :force_on, :disabled]
      end

      argument :streaming_bridge_h1_to_h2, :atom do
        description "H1-to-H2 bridge control: auto, force_on, or disabled"
        constraints one_of: [:auto, :force_on, :disabled]
      end

      argument :bridge_refusal_action, :atom do
        description "Action on bridge refusal: error (502) or retry_on_h1 (RST_STREAM HTTP_1_1_REQUIRED for HTTP/2 inbound)"
        constraints one_of: [:error, :retry_on_h1]
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_protocol)
      end
    end

    action :update_tenant_retention, :map do
      description """
      Update data retention settings, in periods: weeks unless the partitions are
      hourly, daily or monthly.

      Fields: http_exchanges_retention, websocket_sessions_retention,
      pipeline_executions_retention, test_executions_retention, passthrough_stats_retention,
      certificate_errors_retention, performance_metrics_retention,
      inbound_connections_retention, outbound_connections_retention, cleanup_interval_hours,
      compiled_versions_to_keep (compiled pipeline/mock/spy versions kept per kind by data
      cleanup; the active and client-pinned versions are always kept; 0 = keep all).
      """

      argument :http_exchanges_retention, :integer do
        description "HTTP exchanges, in periods"
      end

      argument :websocket_sessions_retention, :integer do
        description "WebSocket sessions, in periods"
      end

      argument :pipeline_executions_retention, :integer do
        description "Pipeline executions, in periods"
      end

      argument :test_executions_retention, :integer do
        description "Test executions, in periods"
      end

      argument :passthrough_stats_retention, :integer do
        description "Passthrough stats, in periods"
      end

      argument :certificate_errors_retention, :integer do
        description "Certificate errors, in periods"
      end

      argument :performance_metrics_retention, :integer do
        description "Performance metrics, in periods"
      end

      argument :inbound_connections_retention, :integer do
        description "Inbound connections, in periods"
      end

      argument :outbound_connections_retention, :integer do
        description "Outbound connections, in periods"
      end

      argument :cleanup_interval_hours, :integer do
        description "Cleanup interval in hours (1-168; null = global default)"
      end

      argument :compiled_versions_to_keep, :integer do
        description "Compiled pipeline/mock/spy versions to keep per kind (0 = keep every version)"
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_retention)
      end
    end

    action :update_tenant_rate_limits, :map do
      description """
      Update rate limiting configuration.

      Set rate_limit_enabled to true/false to toggle. Then set per-protocol limits
      (e.g. rate_limit_http_per_second, rate_limit_websocket_per_minute).
      Set a limit to null to remove it; a limit left out is not changed.
      """

      argument :rate_limit_enabled, :boolean do
        description "Enable/disable rate limiting"
      end

      argument :rate_limit_http_per_second, :integer, description: "HTTP requests per second"
      argument :rate_limit_http_per_minute, :integer, description: "HTTP requests per minute"
      argument :rate_limit_http_per_hour, :integer, description: "HTTP requests per hour"
      argument :rate_limit_http_per_day, :integer, description: "HTTP requests per day"
      argument :rate_limit_http_per_week, :integer, description: "HTTP requests per week"
      argument :rate_limit_http_per_month, :integer, description: "HTTP requests per month"
      argument :rate_limit_websocket_per_second, :integer, description: "WS messages per second"
      argument :rate_limit_websocket_per_minute, :integer, description: "WS messages per minute"
      argument :rate_limit_websocket_per_hour, :integer, description: "WS messages per hour"
      argument :rate_limit_websocket_per_day, :integer, description: "WS messages per day"
      argument :rate_limit_websocket_per_week, :integer, description: "WS messages per week"
      argument :rate_limit_websocket_per_month, :integer, description: "WS messages per month"
      argument :rate_limit_persist_second, :boolean, description: "Persist per-second counters"
      argument :rate_limit_persist_minute, :boolean, description: "Persist per-minute counters"
      argument :rate_limit_persist_hour, :boolean, description: "Persist per-hour counters"
      argument :rate_limit_persist_day, :boolean, description: "Persist per-day counters"
      argument :rate_limit_persist_week, :boolean, description: "Persist per-week counters"
      argument :rate_limit_persist_month, :boolean, description: "Persist per-month counters"

      run fn input, context ->
        do_update(context, input.arguments, :update_rate_limits)
      end
    end

    action :update_tenant_pool, :map do
      description """
      Update connection pool tuning settings.

      Fields: http1_pool_timeout_ms, http1_idle_timeout_ms,
      http2_max_connections_per_host, http2_busy_threshold,
      http2_fallback_to_http1, http2_idle_timeout_ms, read_timeout_ms,
      inbound_body_min_rate_bytes_per_sec, inbound_http2_max_concurrent_streams,
      streaming_h1_pool_size, upstream_connect_timeout_ms.
      Set to null to revert to global defaults. Saving starts a graceful
      pool recreation: new requests use the new values at once, existing
      pools close once idle (or after the drain timeout).
      """

      argument :http1_pool_timeout_ms, :integer,
        description: "HTTP/1.1 pool checkout timeout (ms)"

      argument :http1_idle_timeout_ms, :integer, description: "HTTP/1.1 idle timeout (ms)"

      argument :http2_max_connections_per_host, :integer,
        description: "Max upstream HTTP/2 connections per host (1-50)"

      argument :http2_busy_threshold, :float,
        description: "Share of a connection's stream limit at which another is opened (0.1-1.0)"

      argument :http2_fallback_to_http1, :boolean,
        description: "At the connection limit with every connection full, serve over HTTP/1.1"

      argument :http2_idle_timeout_ms, :integer,
        description: "Idle close for an upstream HTTP/2 connection with no open stream (ms)"

      argument :read_timeout_ms, :integer, description: "Read timeout between data chunks (ms)"

      argument :inbound_body_min_rate_bytes_per_sec, :integer,
        description:
          "Minimum inbound request-body rate (bytes/sec) while waiting on the client; 0 disables"

      argument :inbound_http2_max_concurrent_streams, :integer,
        description: "Max inbound HTTP/2 concurrent streams"

      argument :streaming_h1_pool_size, :integer,
        description:
          "Streaming HTTP/1.1 upstream pool size per host (1-32; null = global default)"

      argument :upstream_connect_timeout_ms, :integer,
        description: "Upstream TCP/TLS connect timeout (ms)"

      run fn input, context ->
        do_update(context, input.arguments, :update_pool_settings)
      end
    end

    action :update_tenant_storage, :map do
      description """
      Update body storage size limits.

      Fields: body_max_size_bytes (max HTTP body to store), websocket_max_body_size_bytes.
      Set to 0 for no limit, null for global default.
      """

      argument :body_max_size_bytes, :integer do
        description "Max HTTP body size to store in bytes"
      end

      argument :websocket_max_body_size_bytes, :integer do
        description "Max WebSocket message body size to store in bytes"
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_storage_settings)
      end
    end

    action :update_tenant_connection_quota, :map do
      description """
      Update connection quota settings.

      Set max_concurrent_connections to limit concurrent proxy connections.
      Set to null for unlimited; the minimum is 1.
      """

      argument :max_concurrent_connections, :integer do
        description "Max concurrent proxy connections (null = unlimited, minimum 1)"
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_connection_quota)
      end
    end

    action :update_tenant_monitor, :map do
      description """
      Update monitor scan-cap settings.

      Set monitor_max_scan_rows to cap how many rows the monitor scans per
      query before narrowing the date range. Set search_sort_row_threshold
      to the largest result set the Search page sorts by a column other than
      Timestamp. Set either to null for the global default.
      """

      argument :monitor_max_scan_rows, :integer do
        description "Max rows the monitor scans per query before capping the date range (1,000-10,000,000; null = global default)"
      end

      argument :search_sort_row_threshold, :integer do
        description "Largest result set the Search page sorts by a non-Timestamp column (1,000-10,000,000; null = global default 100,000)"
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_monitor)
      end
    end

    action :update_tenant_store, :map do
      description """
      Update the limits of the pipeline Store and the response cache.

      Entries live in memory on each proxy instance and are lost when the
      instance restarts; the limits apply per instance. Set any value to null
      for the default.
      """

      argument :store_default_ttl_seconds, :integer do
        description "Time to live of an entry in seconds when the write names none (0-31,536,000; 0 = never expires; null = 300)"
      end

      argument :store_max_entries, :integer do
        description "Most entries one named store holds (1-1,000,000; null = 10,000)"
      end

      argument :store_max_value_bytes, :integer do
        description "Largest single Store value in bytes (1,024-16,777,216; null = 1 MiB)"
      end

      argument :store_tenant_max_bytes, :integer do
        description "Most bytes all stores of the tenant hold together on one instance (1,048,576-4,294,967,296; null = 64 MiB)"
      end

      argument :store_tenant_max_entries, :integer do
        description "Most entries all stores of the tenant hold together (1-10,000,000; null = 100,000)"
      end

      argument :cache_max_body_bytes, :integer do
        description "Largest response body a cache keeps in bytes (0-2,147,483,648; 0 = no response caching; null = 50 MiB)"
      end

      argument :cache_spill_threshold_bytes, :integer do
        description "Cached response bodies above this size go to a file, in bytes (0-16,777,216; null = 256 KiB)"
      end

      argument :cache_wait_ms, :integer do
        description "Milliseconds a request waits for another one filling the same cache entry (0-60,000; 0 = do not wait; null = 5,000)"
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_store)
      end
    end

    action :update_tenant_triggers, :map do
      description """
      Update the pipeline triggers limit: max_trigger_runs (integer, 0 to
      1000, default 20), the most trigger runs the tenant may have in
      flight at once, the sum of max_parallel over its enabled triggers.
      It is checked when a trigger is saved or switched on, so lowering it
      leaves triggers that are on running.
      """

      argument :max_trigger_runs, :integer do
        description "Most trigger runs in flight at once over the tenant's enabled triggers (0-1000)"
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_triggers)
      end
    end

    action :update_tenant_async, :map do
      description """
      Update the async runs limit: max_async_runs (integer, 0 to 10000,
      default 50), the most runs the tenant's Async steps may have in
      flight at once on one node. An Async step that finds none free fails
      with async_full, or is skipped when its when_full is skip; 0 starts
      none. Each node counts its own runs.
      """

      argument :max_async_runs, :integer do
        description "Most Async step runs in flight at once on one node (0-10000)"
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_async)
      end
    end

    action :update_tenant_testing, :map do
      description """
      Update testing settings: test-list organization, auto-mock headers,
      mock header stripping, ignore rules, staleness checks and tuning.

      The staleness_* tuning fields are the licensed advanced_staleness
      feature: without it a non-default value is stripped.
      """

      argument :strip_mock_response_headers, {:array, :string} do
        description "Response header names never copied into a mock created from an exchange"
      end

      argument :default_test_organize_by, {:array, :string} do
        description "Default label keys for organizing the test list tree view"
      end

      argument :auto_mock_create_enabled, :boolean do
        description "Allow auto-mock CREATE by the ALTERNERA-TEST-CREATE header"
      end

      argument :auto_mock_update_enabled, :boolean do
        description "Allow auto-mock UPDATE by the ALTERNERA-TEST-UPDATE header"
      end

      argument :auto_mock_delete_enabled, :boolean do
        description "Allow auto-mock DELETE by the ALTERNERA-TEST-DELETE header"
      end

      argument :ignored_diff_patterns, :map do
        description "Tenant-wide staleness ignore rules, shaped as a test's ignored_diff_patterns"
      end

      argument :mock_staleness_enabled, :boolean do
        description "Check mocks for staleness"
      end

      argument :pipeline_test_staleness_enabled, :boolean do
        description "Check pipeline tests for staleness"
      end

      argument :assertion_ignored_field_patterns, {:array, :map} do
        description "JSON paths dropped from both sides of every body equals assertion: maps of path (e.g. $.created_date) and optional reason"
      end

      argument :staleness_sample_size, :integer do
        description "Max update candidates created per test per staleness check (random sample size)."
      end

      argument :staleness_similarity_threshold, :float do
        description "Minimum similarity score (0.0-1.0) for an exchange to count as a staleness match."
      end

      argument :staleness_window_hours, :integer do
        description "How far back (hours) the staleness check looks for similar exchanges."
      end

      argument :staleness_check_interval_hours, :integer do
        description "Minimum hours between automated staleness checks of the same test."
      end

      argument :staleness_max_pending_candidates, :integer do
        description "Pending update-candidate cap per test; checks are skipped above it."
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_testing)
      end
    end

    action :update_tenant_tree_views, :map do
      description """
      Update the default Organize by keys of the Pipelines and Search tree
      views. The Tests default is default_test_organize_by on
      update_tenant_testing.

      default_pipeline_organize_by lists pipeline label keys (or the
      synthetic host and name); keys no pipeline carries are skipped, and an
      empty list groups by host. default_search_organize_by applies to every
      search type: each keeps the keys it can group by, and an empty list or
      no usable key leaves that type's own default.
      """

      argument :default_pipeline_organize_by, {:array, :string} do
        description "Default label keys for organizing the pipeline list tree view (empty = host)"
      end

      argument :default_search_organize_by, {:array, :string} do
        description "Default keys for organizing the Search tree view (empty = each search type's own default)"
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_tree_views)
      end
    end

    action :update_tenant_reverse_proxy, :map do
      description """
      Update reverse-proxy enablement, per-tenant site limit and the token
      endpoint's token lifetime.

      Fields: reverse_proxy_enabled (boolean), max_reverse_sites (integer; enforced
      when new sites are created — lowering it below the current site count
      succeeds and existing sites keep serving, but no new sites can be
      added until the count is back under the limit),
      access_token_lifetime_s (integer, 60 to 3600; how long an access token
      from the tenant's token endpoint stays valid).
      """

      argument :reverse_proxy_enabled, :boolean do
        description "Enable/disable reverse-proxy serving for this tenant"
      end

      argument :max_reverse_sites, :integer do
        description "Max reverse sites for this tenant (enforced at site creation time)"
      end

      argument :access_token_lifetime_s, :integer do
        description "Seconds an access token from the tenant's token endpoint stays valid (60 to 3600)"
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_reverse_proxy)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([:get_tenant_settings]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([
             :update_tenant_basic,
             :update_tenant_masking,
             :update_tenant_recording,
             :update_tenant_protocol,
             :update_tenant_retention,
             :update_tenant_rate_limits,
             :update_tenant_pool,
             :update_tenant_storage,
             :update_tenant_monitor,
             :update_tenant_store,
             :update_tenant_triggers,
             :update_tenant_async,
             :update_tenant_connection_quota,
             :update_tenant_testing,
             :update_tenant_tree_views,
             :update_tenant_reverse_proxy
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end
  end

  # Load the current tenant from context
  defp load_tenant(context) do
    actor = Map.get(context, :actor)
    tenant_id = context.tenant

    unless tenant_id do
      raise "Tenant context required"
    end

    opts = [actor: actor, tenant: tenant_id, authorize?: false]

    case Ash.get(Tenant, tenant_id, opts) do
      {:ok, nil} ->
        raise "Tenant not found"

      {:ok, tenant} ->
        {tenant, opts}

      {:error, error} ->
        Logger.error("Failed to load tenant #{tenant_id}: #{inspect(error)}")
        raise "Failed to load tenant: #{inspect(error)}"
    end
  end

  # Generic update handler - loads tenant, applies update action, returns formatted result
  defp do_update(context, arguments, action_name) do
    {tenant, opts} = load_tenant(context)

    attrs = drop_meaningless_nils(arguments)

    with :ok <- gate_disabled_flag(attrs, context),
         {:ok, attrs} <- gate_licensed_fields(attrs, action_name) do
      apply_update(tenant, attrs, opts, action_name)
    end
  rescue
    error ->
      Logger.error("Error in #{action_name}: #{Exception.message(error)}")
      ToolFailure.rescued(error)
  end

  # Disabling a tenant suspends it: the flag is a super admin's
  # (`Tenant`'s policy), and this path runs with authorize?: false. The
  # check is the policy's own (`SuperAdminCheck.match?/3`): a super admin's
  # key of a tenant role acts with that role, so it may not either.
  defp gate_disabled_flag(%{disabled: _}, context) do
    actor = Map.get(context, :actor)

    if SuperAdminCheck.match?(actor, %{}, []) do
      :ok
    else
      Logger.warning(
        "MCP update_tenant_basic refused: #{inspect(actor && Map.get(actor, :id))} " <>
          "is not a super admin and may not change whether the tenant is disabled"
      )

      {:error, "Only a super admin can disable or re-enable a tenant"}
    end
  end

  defp gate_disabled_flag(_attrs, _context), do: :ok

  defp apply_update(tenant, attrs, _opts, _action_name) when map_size(attrs) == 0,
    do: {:ok, format_tenant_settings(tenant)}

  defp apply_update(tenant, attrs, opts, action_name) do
    case Ash.update(tenant, attrs, Keyword.put(opts, :action, action_name)) do
      {:ok, updated} ->
        {:ok, format_tenant_settings(updated)}

      {:error, error} ->
        Logger.error("Failed to update tenant (#{action_name}): #{inspect(error)}")
        {:error, "Failed to update: #{inspect(error)}"}
    end
  end

  # An argument the caller left out is absent from `arguments`; one sent as
  # JSON null is present with a nil value (`Ash.ActionInput.set_argument/3`
  # keeps it). That nil is a write only where nil is a state of its own: an
  # attribute that allows nil AND defaults to nil, where it reads as "no
  # limit" or "use the global default" (the rate limits, the pool and storage
  # tuning, the cleanup cadence, the scan cap, the connection quota). Everywhere
  # else a nil is dropped — `name: null` or `rate_limit_enabled: null` must
  # stay a no-op, not an error and not a write.
  defp drop_meaningless_nils(arguments) do
    Map.reject(arguments, fn {field, value} -> is_nil(value) and not clearable?(field) end)
  end

  defp clearable?(field) do
    case Info.attribute(Tenant, field) do
      %{allow_nil?: true, default: nil} -> true
      _ -> false
    end
  end

  # Several tenant-setting groups are licensed. do_update runs with
  # authorize?: false (see load_tenant), so the Tenant resource's data-layer
  # policies do NOT apply on this path — gate the licensed fields explicitly,
  # from the same table the policies read (`Tenant.strip_unlicensed_settings/1`
  # over `Tenant.licensed_settings_gates/0`). Rate limiting has a dedicated
  # action, so reject the whole call; the other licensed knobs (advanced
  # retention, the staleness tuning, masking access) share their action
  # with free-tier fields, so strip only the gated fields and let the rest
  # through. Either way only fields set to a NON-default value are gated —
  # reverting to the free-tier default (e.g. rate_limit_enabled: false)
  # must stay possible after a license lapse.
  defp gate_licensed_fields(attrs, action_name) do
    case Tenant.strip_unlicensed_settings(attrs) do
      {_kept, []} ->
        {:ok, attrs}

      {_kept, _stripped} when action_name == :update_rate_limits ->
        Logger.warning("MCP update_tenant_rate_limits blocked: :rate_limiting not enabled")

        {:error,
         FeatureNotLicensed.exception(
           feature: :rate_limiting,
           sentence: "Rate limiting requires a license"
         )}

      {kept, stripped} ->
        Enum.each(stripped, fn {feature, fields} ->
          Logger.warning(
            "MCP #{action_name}: stripping #{inspect(fields)}, #{inspect(feature)} not enabled"
          )
        end)

        {:ok, kept}
    end
  end

  defp format_tenant_settings(tenant) do
    %{
      id: tenant.id,
      name: tenant.name,
      disabled: tenant.disabled,
      updated_at: tenant.updated_at
    }
  end

  defp format_fields(tenant, fields) do
    Map.new(fields, fn field ->
      value = Map.get(tenant, field)

      value =
        if is_atom(value) and not is_nil(value) and not is_boolean(value) do
          to_string(value)
        else
          value
        end

      {field, value}
    end)
  end
end

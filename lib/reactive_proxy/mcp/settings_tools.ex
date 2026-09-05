defmodule ReactiveProxy.Mcp.SettingsTools do
  @moduledoc """
  MCP tools for reading and updating tenant settings.
  """

  use Ash.Resource, domain: ReactiveProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias ReactiveProxy.Accounts.Tenant
  require Logger

  # Field groups are NOT hand-copied here. They are derived from
  # `Tenant.settings_field_groups/0` — the single source of truth every
  # settings surface (export/import, these MCP tools, guard tests) reads
  # from, so this module can never drift from the Tenant resource's actual
  # field groups the way the old hand-copied lists did.

  actions do
    action :get_tenant_settings, :map do
      description """
      Read all settings for the current tenant, grouped by category.

      Returns settings organized into: basic, masking, recording, protocol,
      retention, rate_limits, pool, storage, monitor, connection_quota,
      testing, reverse_proxy.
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
            {:error, "Error processing request: #{Exception.message(error)}"}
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
      redact_headers (array), redact_query_params (array), redact_body_patterns (array).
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
        description "Allow filtering on masked data"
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

      run fn input, context ->
        do_update(context, input.arguments, :update_masking)
      end
    end

    action :update_tenant_recording, :map do
      description """
      Update recording mode and host settings.

      Fields: recording_mode ("record_all" or "record_selected"), recorded_hosts (array),
      ignored_hosts (array), save_large_payload_to_file_domains (array).
      """

      argument :recording_mode, :atom do
        description "Recording mode: record_all or record_selected"
        constraints one_of: [:record_all, :record_selected]
      end

      argument :recorded_hosts, {:array, :string} do
        description "Hosts to record (when recording_mode is record_selected)"
      end

      argument :ignored_hosts, {:array, :string} do
        description "Hosts to ignore (pass through without recording)"
      end

      argument :save_large_payload_to_file_domains, {:array, :string} do
        description "Domains whose large payloads save to files"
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
      ssl_verification_mode, ssl_skip_verification_hostnames, body_inspect_max_bytes,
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

      argument :allowed_inbound_protocols, {:array, :atom} do
        description "Allowed inbound protocols (http1, https1, h2c, h2, ws, wss)"
      end

      argument :allowed_outbound_protocols, {:array, :atom} do
        description "Allowed outbound protocols (http1, https1, h2c, h2)"
      end

      argument :protocol_bridging, :atom do
        description "Protocol bridging policy: any, same_only, upgrade_only, explicit"
        constraints one_of: [:any, :same_only, :upgrade_only, :explicit]
      end

      argument :allowed_protocol_bridges, {:array, :atom} do
        description "Explicit allowed protocol bridges"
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
        description "Hostnames to skip SSL verification (supports wildcards like *.example.com)"
      end

      argument :body_inspect_max_bytes, :integer do
        description "Max request/response body bytes buffered for rule/mock inspection on the streaming path; 0 disables inspection buffering"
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
      Update data retention settings (periods in weeks for partition-based cleanup).

      Fields: http_exchanges_retention, websocket_sessions_retention,
      rule_executions_retention, test_executions_retention, passthrough_stats_retention,
      certificate_errors_retention, performance_metrics_retention,
      inbound_connections_retention, outbound_connections_retention,
      max_http_exchanges_storage_mb, max_websocket_messages_storage_mb, cleanup_interval_hours,
      compiled_versions_to_keep (compiled rule/mock/spy versions kept per kind by data
      cleanup; the active and proxy-user-pinned versions are always kept; 0 = keep all).
      """

      argument :http_exchanges_retention, :integer do
        description "HTTP exchanges retention (weeks)"
      end

      argument :websocket_sessions_retention, :integer do
        description "WebSocket sessions retention (weeks)"
      end

      argument :rule_executions_retention, :integer do
        description "Rule executions retention (weeks)"
      end

      argument :test_executions_retention, :integer do
        description "Test executions retention (weeks)"
      end

      argument :passthrough_stats_retention, :integer do
        description "Passthrough stats retention (weeks)"
      end

      argument :certificate_errors_retention, :integer do
        description "Certificate errors retention (weeks)"
      end

      argument :performance_metrics_retention, :integer do
        description "Performance metrics retention (weeks)"
      end

      argument :inbound_connections_retention, :integer do
        description "Inbound connections retention (weeks)"
      end

      argument :outbound_connections_retention, :integer do
        description "Outbound connections retention (weeks)"
      end

      argument :max_http_exchanges_storage_mb, :integer do
        description "Max HTTP exchange storage in MB (0 = no limit)"
      end

      argument :max_websocket_messages_storage_mb, :integer do
        description "Max WebSocket message storage in MB (0 = no limit)"
      end

      argument :cleanup_interval_hours, :integer do
        description "Cleanup interval in hours (1-168)"
      end

      argument :compiled_versions_to_keep, :integer do
        description "Compiled rule/mock/spy versions to keep per kind (0 = keep every version)"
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
      Set to null to remove a limit.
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

      Fields: http1_pool_size, http1_pool_timeout_ms, http1_idle_timeout_ms,
      http2_max_connections_per_host, http2_busy_threshold, http2_call_timeout_ms,
      http2_queue_timeout_ms, http2_retry_max_attempts, http2_retry_wait_increment_ms,
      http2_fallback_to_http1, http2_idle_timeout_ms, read_timeout_ms,
      inbound_body_min_rate_bytes_per_sec, inbound_http2_max_concurrent_streams,
      streaming_h1_pool_size, upstream_connect_timeout_ms.
      Set to null to revert to global defaults.
      """

      argument :http1_pool_size, :integer, description: "HTTP/1.1 pool size per host"

      argument :http1_pool_timeout_ms, :integer,
        description: "HTTP/1.1 pool checkout timeout (ms)"

      argument :http1_idle_timeout_ms, :integer, description: "HTTP/1.1 idle timeout (ms)"

      argument :http2_max_connections_per_host, :integer,
        description: "Max HTTP/2 connections per host"

      argument :http2_busy_threshold, :float, description: "HTTP/2 stream utilization threshold"
      argument :http2_call_timeout_ms, :integer, description: "HTTP/2 pool call timeout (ms)"
      argument :http2_queue_timeout_ms, :integer, description: "HTTP/2 request queue timeout (ms)"
      argument :http2_retry_max_attempts, :integer, description: "Max retry attempts"
      argument :http2_retry_wait_increment_ms, :integer, description: "Retry wait increment (ms)"
      argument :http2_fallback_to_http1, :boolean, description: "Fallback to HTTP/1.1"
      argument :http2_idle_timeout_ms, :integer, description: "HTTP/2 idle timeout (ms)"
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
      Set to null or 0 for unlimited.
      """

      argument :max_concurrent_connections, :integer do
        description "Max concurrent proxy connections (null/0 = unlimited)"
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_connection_quota)
      end
    end

    action :update_tenant_monitor, :map do
      description """
      Update monitor scan-cap settings.

      Set monitor_max_scan_rows to cap how many rows the monitor scans per
      query before narrowing the date range. Set to null for the global
      default.
      """

      argument :monitor_max_scan_rows, :integer do
        description "Max rows the monitor scans per query before capping the date range (1,000-10,000,000; null = global default)"
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_monitor)
      end
    end

    action :update_tenant_testing, :map do
      description """
      Update testing and auto-mock settings: test-list organization, auto-mock
      create/update/delete toggles, mock header stripping, diff/assertion
      ignore patterns, and staleness-check tuning.

      The five staleness_* fields (staleness_sample_size,
      staleness_similarity_threshold, staleness_window_hours,
      staleness_check_interval_hours, staleness_max_pending_candidates) are
      the licensed advanced_staleness feature — setting any of them to a
      non-default value is stripped when that feature is not enabled.
      """

      argument :strip_mock_response_headers, {:array, :string} do
        description "Response header names never copied into a mock created from an exchange"
      end

      argument :default_test_organize_by, {:array, :string} do
        description "Default label keys for organizing the test list tree view"
      end

      argument :auto_mock_create_enabled, :boolean do
        description "Whether auto-mock CREATE via REACTIVE-PROXY-TEST-CREATE header is enabled"
      end

      argument :auto_mock_update_enabled, :boolean do
        description "Whether auto-mock UPDATE via REACTIVE-PROXY-TEST-UPDATE header is enabled"
      end

      argument :auto_mock_delete_enabled, :boolean do
        description "Whether auto-mock DELETE via REACTIVE-PROXY-TEST-DELETE header is enabled"
      end

      argument :ignored_diff_patterns, :map do
        description "Tenant-wide ignore rules for staleness diff checking. Same structure as test-level ignored_diff_patterns."
      end

      argument :assertion_ignored_field_patterns, {:array, :map} do
        description "Tenant-wide JSON paths dropped from BOTH sides of every request/response body equals assertion before comparing. Each entry is a map with a path key (e.g. $.created_date) and an optional reason."
      end

      argument :staleness_sample_size, :integer do
        description "Max update candidates created per test per staleness check (random sample size). Licensed: advanced_staleness."
      end

      argument :staleness_similarity_threshold, :float do
        description "Minimum similarity score (0.0-1.0) for an exchange to count as a staleness match. Licensed: advanced_staleness."
      end

      argument :staleness_window_hours, :integer do
        description "How far back (hours) the staleness check looks for similar exchanges. Licensed: advanced_staleness."
      end

      argument :staleness_check_interval_hours, :integer do
        description "Minimum hours between automated staleness checks of the same test. Licensed: advanced_staleness."
      end

      argument :staleness_max_pending_candidates, :integer do
        description "Pending update-candidate cap per test; checks are skipped above it. Licensed: advanced_staleness."
      end

      run fn input, context ->
        do_update(context, input.arguments, :update_testing)
      end
    end

    action :update_tenant_reverse_proxy, :map do
      description """
      Update reverse-proxy enablement and per-tenant site limit.

      Fields: reverse_proxy_enabled (boolean; turning it on requires the
      reverse_proxy licensed feature), max_reverse_sites (integer; enforced
      when new sites are created — lowering it below the current site count
      succeeds and existing sites keep serving, but no new sites can be
      added until the count is back under the limit).
      """

      argument :reverse_proxy_enabled, :boolean do
        description "Enable/disable reverse-proxy serving for this tenant"
      end

      argument :max_reverse_sites, :integer do
        description "Max reverse sites for this tenant (enforced at site creation time)"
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
      authorize_if {ReactiveProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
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
             :update_tenant_connection_quota,
             :update_tenant_testing,
             :update_tenant_reverse_proxy
           ]) do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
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

    attrs = Map.reject(arguments, fn {_k, v} -> is_nil(v) end)

    case gate_licensed_fields(attrs, action_name) do
      {:error, reason} ->
        {:error, reason}

      {:ok, attrs} ->
        if map_size(attrs) == 0 do
          {:ok, format_tenant_settings(tenant)}
        else
          case Ash.update(tenant, attrs, Keyword.put(opts, :action, action_name)) do
            {:ok, updated} ->
              {:ok, format_tenant_settings(updated)}

            {:error, error} ->
              Logger.error("Failed to update tenant (#{action_name}): #{inspect(error)}")
              {:error, "Failed to update: #{inspect(error)}"}
          end
        end
    end
  rescue
    error ->
      Logger.error("Error in #{action_name}: #{Exception.message(error)}")
      {:error, "Error processing request: #{Exception.message(error)}"}
  end

  # Several tenant-setting groups are licensed. do_update runs with
  # authorize?: false (see load_tenant), so the Tenant resource's data-layer
  # policies do NOT apply on this path — gate the licensed fields explicitly.
  # Rate limiting has a dedicated action, so reject the whole call; protocol
  # bridging shares its action with free-tier fields, so strip only the gated
  # fields and let the rest through. In both cases only fields set to a
  # NON-default value are gated — reverting to the free-tier default (e.g.
  # rate_limit_enabled: false, protocol_bridging: :any) must stay possible
  # after a license lapse. See Licensing.sets_non_default?/3.
  defp gate_licensed_fields(attrs, :update_rate_limits) do
    if non_default_fields(attrs, group_fields(:rate_limits)) != [] and
         not ReactiveProxy.Licensing.feature_enabled?(:rate_limiting) do
      Logger.warning("MCP update_tenant_rate_limits blocked: :rate_limiting not enabled")
      {:error, "Rate limiting requires a license"}
    else
      {:ok, attrs}
    end
  end

  defp gate_licensed_fields(attrs, :update_protocol) do
    bridging_fields = [:protocol_bridging, :allowed_protocol_bridges]
    gated = non_default_fields(attrs, bridging_fields)

    if gated != [] and not ReactiveProxy.Licensing.feature_enabled?(:protocol_bridging) do
      Logger.warning(
        "MCP update_tenant_protocol: stripping #{inspect(gated)}, :protocol_bridging not enabled"
      )

      {:ok, Map.drop(attrs, gated)}
    else
      {:ok, attrs}
    end
  end

  # Advanced retention (per-table values + cleanup cadence) is licensed and
  # shares its MCP action with the free `http_exchanges_retention` + storage-MB
  # caps, so strip only the gated fields (mirrors :update_protocol). Derived
  # from `Tenant.advanced_retention_fields/0` (the single source of truth) minus
  # `:partition_interval`, which this tool doesn't accept.
  defp gate_licensed_fields(attrs, :update_retention) do
    gated_fields = Tenant.advanced_retention_fields() -- [:partition_interval]

    gated = non_default_fields(attrs, gated_fields)

    if gated != [] and not ReactiveProxy.Licensing.feature_enabled?(:advanced_retention) do
      Logger.warning(
        "MCP update_tenant_retention: stripping #{inspect(gated)}, :advanced_retention not enabled"
      )

      {:ok, Map.drop(attrs, gated)}
    else
      {:ok, attrs}
    end
  end

  # The five staleness_* fields are the licensed `advanced_staleness` feature;
  # they share the `:update_testing` action with the free-tier auto-mock and
  # organization fields, so strip only the gated fields (mirrors
  # :update_protocol / :update_retention above).
  defp gate_licensed_fields(attrs, :update_testing) do
    gated_fields = [
      :staleness_sample_size,
      :staleness_similarity_threshold,
      :staleness_window_hours,
      :staleness_check_interval_hours,
      :staleness_max_pending_candidates
    ]

    gated = non_default_fields(attrs, gated_fields)

    if gated != [] and not ReactiveProxy.Licensing.feature_enabled?(:advanced_staleness) do
      Logger.warning(
        "MCP update_tenant_testing: stripping #{inspect(gated)}, :advanced_staleness not enabled"
      )

      {:ok, Map.drop(attrs, gated)}
    else
      {:ok, attrs}
    end
  end

  defp gate_licensed_fields(attrs, _action_name), do: {:ok, attrs}

  # Fields present in attrs whose value differs from the Tenant attribute
  # default (= the free-tier default).
  defp non_default_fields(attrs, fields) do
    Enum.filter(fields, fn field ->
      Map.has_key?(attrs, field) and
        ReactiveProxy.Licensing.sets_non_default?(Tenant, field, Map.get(attrs, field))
    end)
  end

  # Looks up a settings field group's fields by group name from the single
  # source of truth (`Tenant.settings_field_groups/0`).
  defp group_fields(group) do
    {^group, _action, fields} = List.keyfind(Tenant.settings_field_groups(), group, 0)
    fields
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

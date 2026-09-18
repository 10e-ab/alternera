defmodule ReactiveProxyWeb.SystemController do
  @moduledoc """
  Controller for system administration operations.
  Used by system tests and maintenance scripts to interact with the running server.

  Authentication: Requires tenant API key authentication.
  """

  use ReactiveProxyWeb, :controller

  require Logger

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.Proxy.ConnectionAdmission
  alias ReactiveProxy.Proxy.Streaming.{H1ConnectionPool, H2ConnectionHolder, PoolStats}
  alias ReactiveProxy.RateLimiting.RateLimitManager
  alias ReactiveProxy.Settings.TenantFlags
  alias ReactiveProxy.SettingsCache

  # The :tenant_api pipeline only proves the caller holds *some* valid user API
  # key — it says nothing about which tenant that key may act on. Without this
  # gate, every tenant-scoped action below took its tenant id straight from the
  # request and ran with `authorize?: false`, so any key could reconfigure any
  # tenant (including `ssl_verification_mode` and `redaction_enabled`, i.e.
  # disabling a victim tenant's upstream TLS verification and its redaction of
  # recorded credentials). Mirrors TestController's `verify_tenant_access`.
  plug :verify_tenant_access
       when action in [
              :update_tenant,
              :invalidate_settings_cache,
              :invalidate_routing_rules_cache,
              :invalidate_tests_cache,
              :invalidate_all_caches,
              :reset_rate_limits,
              :reset_connection_count,
              :tenant_connection_stats
            ]

  # ============================================================================
  # Security Plugs
  # ============================================================================

  defp verify_tenant_access(conn, _opts) do
    {key_tenant_id, role} = actor_tenant_and_role(conn)

    # EVERY tenant identifier in the request must match, not the first one
    # found: `update_tenant` takes the tenant as `id` while the cache and reset
    # actions take it as `tenant_id`, so checking `id || tenant_id` let a
    # request carry a decoy — `{"id": "<own>", "tenant_id": "<victim>"}` passed
    # the gate on `id` and then acted on `tenant_id`. Query params are merged
    # into `conn.params`, so the same trick worked on the path-param actions.
    requested_tenant_ids =
      [conn.params["id"], conn.params["tenant_id"]]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    cond do
      is_nil(role) ->
        forbid(conn, "Tenant-scoped API key required", "API key has no tenant role")

      # Writes are never a log_viewer's job. Reads (GET) stay allowed, subject
      # to the same-tenant check below.
      role == :log_viewer and conn.method != "GET" ->
        Logger.warning(
          "System API write denied: log_viewer key for tenant #{inspect(key_tenant_id)}"
        )

        forbid(conn, "Insufficient role", "log_viewer keys cannot perform write operations")

      # A super_admin key cannot be scoped to a tenant (enforced in
      # ApiKey.validate_role_and_tenant/3), so cross-tenant reach is its purpose.
      role == :super_admin ->
        conn

      # No tenant id in the request: let the action return its own
      # missing-parameter error rather than masking it as an access failure.
      requested_tenant_ids == [] ->
        conn

      is_nil(key_tenant_id) or Enum.any?(requested_tenant_ids, &(&1 != key_tenant_id)) ->
        Logger.warning(
          "System API tenant access denied: API key belongs to tenant " <>
            "#{inspect(key_tenant_id)}, but request targets " <>
            "#{Enum.join(requested_tenant_ids, ", ")}"
        )

        forbid(conn, "Tenant access denied", "API key does not have access to this tenant")

      true ->
        conn
    end
  end

  defp forbid(conn, error, message) do
    conn
    |> put_status(:forbidden)
    |> json(%{status: "error", error: error, message: message})
    |> halt()
  end

  defp actor_tenant_and_role(conn) do
    actor = Ash.PlugHelpers.get_actor(conn)

    cond do
      is_struct(actor, ReactiveProxy.Accounts.User) ->
        api_key = get_in(actor, [Access.key(:__metadata__, %{}), :api_key])
        {api_key && api_key.tenant_id, api_key && api_key.role}

      is_struct(actor, ReactiveProxy.Accounts.Tenant) ->
        {actor.id, :tenant_admin}

      true ->
        {nil, nil}
    end
  end

  @doc """
  Refresh the settings cache and authenticator cache.

  POST /api/system/refresh-settings
  """
  def refresh_settings(conn, _params) do
    # Refresh the settings cache
    SettingsCache.refresh()

    # Reinitialize the authenticator cache
    Authenticator.init_cache()

    Logger.info("[SystemController] Settings cache refreshed via API")

    json(conn, %{status: "ok", message: "Settings cache refreshed"})
  end

  @doc """
  Health check endpoint.

  GET /api/system/health
  """
  def health(conn, _params) do
    json(conn, %{status: "ok", timestamp: DateTime.utc_now() |> DateTime.to_iso8601()})
  end

  @doc """
  Get connection pool statistics.

  GET /api/system/pool-stats

  Returns information about the current state of connection pools,
  including per-tenant pool counts and HTTP/2 connection statistics.
  """
  def pool_stats(conn, _params) do
    pool_stats = PoolStats.get_stats()
    http2_stats = PoolStats.get_http2_connection_stats()

    streaming = %{
      h1_pools: Enum.map(H1ConnectionPool.list_pools(), &Map.delete(&1, :pid)),
      h2_holders: Enum.map(H2ConnectionHolder.list_holders(), &Map.delete(&1, :pid))
    }

    json(conn, %{
      pool_count: pool_stats.pool_count,
      pools: Enum.map(pool_stats.pools, &stringify_pool_name/1),
      http2: stringify_http2_pool_names(http2_stats),
      streaming: streaming
    })
  end

  # `PoolStats` reports each pool's live pid as `:pool_name` (consumed as a real
  # pid by PerformanceMetrics). Jason can't encode a pid, so render it as a
  # string at the JSON boundary only.
  defp stringify_pool_name(%{pool_name: pid} = pool) when is_pid(pid),
    do: %{pool | pool_name: inspect(pid)}

  defp stringify_pool_name(pool), do: pool

  defp stringify_http2_pool_names(%{hosts: hosts} = http2_stats) do
    %{http2_stats | hosts: Enum.map(hosts, &stringify_host_pools/1)}
  end

  defp stringify_host_pools(%{pools: pools} = host) do
    %{host | pools: Enum.map(pools, &stringify_pool_name/1)}
  end

  defp stringify_host_pools(host), do: host

  @doc """
  Update tenant settings via API.

  PATCH /api/system/tenants/:id
  """
  def update_tenant(conn, %{"id" => tenant_id} = params) do
    # Build update params from the request
    update_params =
      params
      |> Map.drop(["id"])
      |> convert_atom_params()
      |> strip_licensed_fields()

    case Tenant.get_by_id(%{id: tenant_id}, authorize?: false) do
      {:ok, tenant} ->
        case Tenant.update(tenant, update_params, authorize?: false) do
          {:ok, updated_tenant} ->
            # Synchronously update the settings cache for this tenant
            # Using sync version ensures cache is updated before we return
            SettingsCache.update_tenant_settings_sync(tenant_id, updated_tenant)
            Authenticator.init_cache()

            Logger.info(
              "[SystemController] Updated tenant #{tenant_id} via API: #{inspect(Map.keys(update_params))}"
            )

            json(conn, %{
              status: "ok",
              tenant: %{
                id: updated_tenant.id,
                name: updated_tenant.name,
                # Legacy fields (kept during transition)
                inbound_protocol_preference: updated_tenant.inbound_protocol_preference,
                outbound_protocol_preference: updated_tenant.outbound_protocol_preference,
                websocket_enabled: updated_tenant.websocket_enabled,
                # New protocol control fields
                allowed_inbound_protocols: updated_tenant.allowed_inbound_protocols,
                allowed_outbound_protocols: updated_tenant.allowed_outbound_protocols,
                protocol_bridging: updated_tenant.protocol_bridging,
                allowed_protocol_bridges: updated_tenant.allowed_protocol_bridges
              }
            })

          {:error, error} ->
            Logger.error(
              "[SystemController] Failed to update tenant #{tenant_id}: #{inspect(error)}"
            )

            conn
            |> put_status(:unprocessable_entity)
            |> json(%{status: "error", message: "Failed to update tenant", error: inspect(error)})
        end

      {:error, error} ->
        Logger.error("[SystemController] Tenant not found: #{tenant_id}")

        conn
        |> put_status(:not_found)
        |> json(%{status: "error", message: "Tenant not found", error: inspect(error)})
    end
  end

  @doc """
  Invalidate the routing rules cache for a tenant.

  POST /api/system/invalidate-routing-rules-cache
  Body: {"tenant_id": "uuid"}

  This endpoint is used by system tests to force cache invalidation
  across BEAM process boundaries.
  """
  def invalidate_routing_rules_cache(conn, %{"tenant_id" => tenant_id}) do
    alias ReactiveProxy.Proxy.RoutingRuleEngine
    alias ReactiveProxy.RoutingRules.RuleEvaluator
    alias ReactiveProxy.RoutingRules.Runtime

    # Clear all routing rules caches for this tenant
    RoutingRuleEngine.clear_cache(tenant_id)

    # Also clear the host rules cache and eval mode cache
    RuleEvaluator.invalidate_host_rules_cache(tenant_id)
    RuleEvaluator.invalidate_eval_mode_cache(tenant_id)

    # Unload compiled rules module to force use of interpreted rules
    # This is critical for system tests that create rules dynamically
    Runtime.unload_module(tenant_id)

    # Clear from ETS cache directly
    try do
      :ets.delete(:routing_rules_cache, {tenant_id, :rules})
      :ets.delete(:routing_rules_cache, tenant_id)

      # Clear host rules cache entries for this tenant
      match_spec = [
        {{{:"$1", :host_has_rules, :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
      ]

      :ets.select_delete(:routing_rules_cache, match_spec)
    rescue
      ArgumentError -> :ok
    end

    # Recompute derived `TenantFlags` (has_active_interception,
    # body_inspection_required) for this tenant. When system tests create
    # rules locally via Ash, the `ClearCacheAfterChange` hook refreshes
    # flags only in the test BEAM — the proxy's ETS stays stale, leaving
    # the H1 streaming pool fast-path engaged (which skips rule dispatch).
    # Without this refresh, newly-created rules wouldn't take effect on
    # the H1 path until the next periodic recompute.
    _ = TenantFlags.refresh_for_tenant(tenant_id)

    Logger.info("[SystemController] Invalidated routing rules cache for tenant #{tenant_id}")

    json(conn, %{status: "ok", message: "Routing rules cache invalidated", tenant_id: tenant_id})
  end

  def invalidate_routing_rules_cache(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", message: "Missing required parameter: tenant_id"})
  end

  @doc """
  Invalidate the tests (mocks/spies) cache for a tenant.

  POST /api/system/invalidate-tests-cache
  Body: {"tenant_id": "uuid"}

  This endpoint is used by system tests to force cache invalidation
  across BEAM process boundaries.
  """
  def invalidate_tests_cache(conn, %{"tenant_id" => tenant_id}) do
    alias ReactiveProxy.Testing.TestMatcher
    alias ReactiveProxy.Testing.TestsStorage

    # Invalidate the tests compilation status cache
    TestsStorage.invalidate_cache(tenant_id)

    # Clear the pattern cache used by TestMatcher
    TestMatcher.clear_cache()

    # Clear the host no-match cache - critical for newly created mocks
    TestMatcher.invalidate_host_no_match_cache(tenant_id)

    # Clear the test list cache
    TestMatcher.invalidate_test_list_cache(tenant_id)

    # Broadcast via PubSub to notify any subscribers
    Phoenix.PubSub.broadcast(
      ReactiveProxy.PubSub,
      "tests:changes",
      {:tests_changed, tenant_id}
    )

    # Recompute derived `TenantFlags` so the H1 streaming pool fast-path
    # falls back to the legacy interception-capable path when mocks/spies
    # exist. See sibling comment in `invalidate_routing_rules_cache/2`.
    _ = TenantFlags.refresh_for_tenant(tenant_id)

    Logger.info("[SystemController] Invalidated tests cache for tenant #{tenant_id}")

    json(conn, %{status: "ok", message: "Tests cache invalidated", tenant_id: tenant_id})
  end

  def invalidate_tests_cache(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", message: "Missing required parameter: tenant_id"})
  end

  @doc """
  Invalidate all caches for a tenant.

  POST /api/system/invalidate-all-caches
  Body: {"tenant_id": "uuid"}

  Convenience endpoint to invalidate routing rules, tests, and settings caches.
  """
  def invalidate_all_caches(conn, %{"tenant_id" => tenant_id}) do
    # Invalidate routing rules cache
    invalidate_routing_rules_cache_internal(tenant_id)

    # Invalidate tests cache
    invalidate_tests_cache_internal(tenant_id)

    # Refresh settings
    SettingsCache.refresh()
    Authenticator.init_cache()

    Logger.info("[SystemController] Invalidated all caches for tenant #{tenant_id}")

    json(conn, %{status: "ok", message: "All caches invalidated", tenant_id: tenant_id})
  end

  def invalidate_all_caches(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", message: "Missing required parameter: tenant_id"})
  end

  @doc """
  Invalidate the settings cache for a specific tenant.

  POST /api/system/invalidate-settings-cache
  Body: {"tenant_id": "uuid"}

  This removes the cached settings for a tenant, forcing a reload from the database
  on the next request.
  """
  def invalidate_settings_cache(conn, %{"tenant_id" => tenant_id}) do
    SettingsCache.invalidate_tenant_sync(tenant_id)

    Logger.info("[SystemController] Invalidated settings cache for tenant #{tenant_id}")

    json(conn, %{status: "ok", message: "Settings cache invalidated", tenant_id: tenant_id})
  end

  def invalidate_settings_cache(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", message: "Missing required parameter: tenant_id"})
  end

  @doc """
  Reset rate limit counters for a specific tenant.

  POST /api/system/reset-rate-limits
  Body: {"tenant_id": "uuid", "reset_mode": true|false}

  If reset_mode is true (default false), also resets the recording/passthrough mode
  back to recording state.
  """
  def reset_rate_limits(conn, %{"tenant_id" => tenant_id} = params) do
    reset_mode = Map.get(params, "reset_mode", false)

    if reset_mode do
      RateLimitManager.reset_tenant_all(tenant_id)
      # NOTE: this deliberately does NOT clear `AuthRateLimiter`. That table is
      # keyed on client IP, not tenant, so clearing it here was an
      # installation-wide wipe of every IP's failed-auth block reachable by any
      # tenant-scoped key — a direct assist to brute-forcing the proxy front
      # door. A per-IP block is not tenant state and does not belong to a
      # per-tenant reset; an operator who genuinely needs it cleared can
      # restart or add a super-admin-only route.
      Logger.info("[SystemController] Reset all rate limiting state for tenant #{tenant_id}")
    else
      RateLimitManager.reset_tenant_counters(tenant_id)
      Logger.info("[SystemController] Reset rate limit counters for tenant #{tenant_id}")
    end

    json(conn, %{
      status: "ok",
      message: if(reset_mode, do: "Rate limits fully reset", else: "Rate limit counters reset"),
      tenant_id: tenant_id,
      reset_mode: reset_mode
    })
  end

  def reset_rate_limits(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", message: "Missing required parameter: tenant_id"})
  end

  @doc """
  Reset connection count for a specific tenant.

  POST /api/system/reset-connection-count
  Body: {"tenant_id": "uuid"}

  This resets the tracked concurrent connection count for a tenant.
  Use for maintenance or after connection tracking gets out of sync.
  """
  def reset_connection_count(conn, %{"tenant_id" => tenant_id}) do
    ConnectionAdmission.reset_tenant_connection_count(tenant_id)

    Logger.info("[SystemController] Reset connection count for tenant #{tenant_id}")

    json(conn, %{status: "ok", message: "Connection count reset", tenant_id: tenant_id})
  end

  def reset_connection_count(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", message: "Missing required parameter: tenant_id"})
  end

  @doc """
  Get connection statistics for a specific tenant.

  GET /api/system/tenant-connection-stats/:tenant_id

  Returns current connection count, max connections limit, and quota status.
  """
  def tenant_connection_stats(conn, %{"tenant_id" => tenant_id}) do
    stats = ConnectionAdmission.tenant_connection_stats(tenant_id)

    json(conn, %{status: "ok", stats: stats})
  end

  # Internal helper for routing rules cache invalidation
  defp invalidate_routing_rules_cache_internal(tenant_id) do
    alias ReactiveProxy.Proxy.RoutingRuleEngine
    alias ReactiveProxy.RoutingRules.RuleEvaluator
    alias ReactiveProxy.RoutingRules.Runtime
    alias TenantFlags

    RoutingRuleEngine.clear_cache(tenant_id)
    RuleEvaluator.invalidate_host_rules_cache(tenant_id)
    RuleEvaluator.invalidate_eval_mode_cache(tenant_id)

    # `has_active_interception` is derived from rules + tests; without
    # this invalidate, the streaming dispatcher's per-tenant pin to the
    # legacy parse-reserialize path outlives the rule it was reacting
    # to. Same rationale as the matching line in
    # `TestMatcher.invalidate_test_list_cache/1`.
    TenantFlags.invalidate(tenant_id)

    # Unload compiled rules module to force use of interpreted rules
    # This is critical for system tests that create rules dynamically
    Runtime.unload_module(tenant_id)

    try do
      :ets.delete(:routing_rules_cache, {tenant_id, :rules})
      :ets.delete(:routing_rules_cache, tenant_id)

      match_spec = [
        {{{:"$1", :host_has_rules, :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
      ]

      :ets.select_delete(:routing_rules_cache, match_spec)
    rescue
      ArgumentError -> :ok
    end
  end

  # Internal helper for tests cache invalidation
  defp invalidate_tests_cache_internal(tenant_id) do
    alias ReactiveProxy.Testing.TestMatcher
    alias ReactiveProxy.Testing.TestsStorage

    TestsStorage.invalidate_cache(tenant_id)
    TestMatcher.clear_cache()
    # Also clear the host no-match cache - critical for newly created mocks
    TestMatcher.invalidate_host_no_match_cache(tenant_id)
    # Clear the test list cache
    TestMatcher.invalidate_test_list_cache(tenant_id)

    Phoenix.PubSub.broadcast(
      ReactiveProxy.PubSub,
      "tests:changes",
      {:tests_changed, tenant_id}
    )
  end

  # Licensed tenant-setting fields. This endpoint calls Tenant.update with
  # authorize?: false, so the Tenant resource's data-layer license policies do
  # NOT run here — strip these fields when the feature is disabled so a free-tier
  # tenant API key can't set them via this path. Note: the streaming-bridge
  # fields (streaming_bridge_*, bridge_refusal_action) are NOT licensed and pass
  # through; only the protocol-bridging *policy* fields are gated.
  @licensed_rate_limit_fields [
    :rate_limit_enabled,
    :rate_limit_persist_second,
    :rate_limit_persist_minute,
    :rate_limit_persist_hour,
    :rate_limit_persist_day,
    :rate_limit_persist_week,
    :rate_limit_persist_month,
    :rate_limit_http_per_second,
    :rate_limit_http_per_minute,
    :rate_limit_http_per_hour,
    :rate_limit_http_per_day,
    :rate_limit_http_per_week,
    :rate_limit_http_per_month,
    :rate_limit_websocket_per_second,
    :rate_limit_websocket_per_minute,
    :rate_limit_websocket_per_hour,
    :rate_limit_websocket_per_day,
    :rate_limit_websocket_per_week,
    :rate_limit_websocket_per_month
  ]
  @licensed_bridging_fields [:protocol_bridging, :allowed_protocol_bridges]

  defp strip_licensed_fields(params) do
    params
    |> maybe_drop_licensed_fields(@licensed_rate_limit_fields, :rate_limiting)
    |> maybe_drop_licensed_fields(@licensed_bridging_fields, :protocol_bridging)
  end

  # Only fields set to a NON-default value are dropped — reverting to the
  # free-tier default (rate_limit_enabled: false, protocol_bridging: :any, …)
  # must stay possible after a license lapse. See Licensing.sets_non_default?/3.
  defp maybe_drop_licensed_fields(params, fields, feature) do
    if ReactiveProxy.Licensing.feature_enabled?(feature) do
      params
    else
      gated =
        Enum.filter(fields, fn field ->
          Map.has_key?(params, field) and
            ReactiveProxy.Licensing.sets_non_default?(Tenant, field, Map.get(params, field))
        end)

      if gated != [] do
        Logger.warning(
          "[SystemController] Dropping licensed fields #{inspect(gated)}: #{feature} not enabled"
        )
      end

      Map.drop(params, gated)
    end
  end

  # Convert known string params to atoms for Ash
  # SECURITY: Only converts known parameter keys to atoms to prevent atom exhaustion DoS
  defp convert_atom_params(params) do
    atom_fields = [
      "inbound_protocol_preference",
      "outbound_protocol_preference",
      "recording_mode",
      "retry_policy",
      "ssl_verification_mode",
      "protocol_bridging",
      # T109: Bridge operator controls (FR-013). Without these in the
      # allowlist, the controller silently drops the params and the
      # tenant stays at the default value, which is why
      # operator_bridge_controls_test.exs initially failed 0/6.
      "streaming_bridge_h2_to_h1",
      "streaming_bridge_h1_to_h2",
      "bridge_refusal_action"
    ]

    # Array-of-atom fields: each element is converted from string to existing atom
    atom_list_fields = [
      "allowed_inbound_protocols",
      "allowed_outbound_protocols",
      "allowed_protocol_bridges"
    ]

    boolean_fields = [
      "websocket_enabled",
      "disabled",
      "redaction_enabled",
      "allow_filter_on_masked_data",
      "enable_response_decompression",
      "rate_limit_enabled",
      "rate_limit_persist_second",
      "rate_limit_persist_minute",
      "rate_limit_persist_hour",
      "rate_limit_persist_day",
      "rate_limit_persist_week",
      "rate_limit_persist_month",
      "http2_fallback_to_http1",
      "auto_mock_create_enabled",
      "auto_mock_update_enabled",
      "auto_mock_delete_enabled",
      # Streaming proxy (feature 023) tenant flag. Tests need to flip
      # it via API; allowlist it so the param-drop allowlist doesn't
      # silently swallow it.
      "body_inspection_required"
    ]

    # Integer/numeric fields that should be passed through as-is (already numbers from JSON)
    integer_fields = [
      "rate_limit_http_per_second",
      "rate_limit_http_per_minute",
      "rate_limit_http_per_hour",
      "rate_limit_http_per_day",
      "rate_limit_http_per_week",
      "rate_limit_http_per_month",
      "rate_limit_websocket_per_second",
      "rate_limit_websocket_per_minute",
      "rate_limit_websocket_per_hour",
      "rate_limit_websocket_per_day",
      "rate_limit_websocket_per_week",
      "rate_limit_websocket_per_month",
      "max_concurrent_connections",
      "body_storage_threshold_bytes",
      "retention_days",
      "read_timeout_ms",
      "inbound_body_min_rate_bytes_per_sec",
      "http_exchanges_retention",
      "websocket_sessions_retention",
      "rule_executions_retention",
      "max_http_exchanges_storage_mb",
      "max_websocket_messages_storage_mb",
      "compiled_versions_to_keep",
      "http1_pool_timeout_ms",
      "http1_idle_timeout_ms",
      "http2_max_connections_per_host",
      "http2_busy_threshold",
      "inbound_http2_max_concurrent_streams",
      # Streaming proxy tunables.
      "body_inspect_max_bytes",
      "streaming_h1_pool_size"
    ]

    # List fields that should be passed through as-is (already arrays)
    list_fields = [
      "ssl_skip_verification_hostnames",
      "mask_headers",
      "mask_query_params",
      "mask_body_patterns",
      "redact_headers",
      "redact_query_params",
      "redact_body_patterns",
      "ignored_hosts",
      "recorded_hosts",
      "save_large_payload_to_file_domains",
      "default_test_organize_by",
      "strip_mock_response_headers"
    ]

    # Map fields that should be passed through as-is (already maps from JSON)
    map_fields = [
      "ignored_diff_patterns"
    ]

    # Combine all allowed fields - only these can be converted to atoms
    allowed_fields =
      atom_fields ++
        atom_list_fields ++
        boolean_fields ++
        integer_fields ++
        list_fields ++
        map_fields

    params
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      # SECURITY FIX: Only convert key to atom if it's in the allowlist
      # This prevents atom exhaustion DoS attacks
      if key in allowed_fields do
        atom_key = String.to_existing_atom(key)

        converted_value =
          convert_param_value(key, value, atom_fields, atom_list_fields, boolean_fields)

        Map.put(acc, atom_key, converted_value)
      else
        # Unknown parameter - skip it to prevent atom creation
        require Logger
        Logger.warning("Skipping unknown parameter: #{key}")
        acc
      end
    end)
  end

  defp convert_param_value(key, value, atom_fields, atom_list_fields, boolean_fields) do
    cond do
      key in atom_fields and is_binary(value) ->
        safe_to_existing_atom(value)

      key in atom_list_fields and is_list(value) ->
        Enum.map(value, fn elem when is_binary(elem) -> safe_to_existing_atom(elem) end)

      key in boolean_fields and is_binary(value) ->
        value in ["true", "1"]

      # Maps, lists, integers, and other types pass through as-is
      true ->
        value
    end
  end

  # SECURITY: Use String.to_existing_atom/1 for predefined atom values
  # If the value isn't a known atom, keep as string and let Ash handle validation
  defp safe_to_existing_atom(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> value
  end
end

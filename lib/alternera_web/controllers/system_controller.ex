defmodule AlterneraWeb.SystemController do
  @moduledoc """
  Controller for system administration operations.
  Used by system tests and maintenance scripts to interact with the running server.

  The `:tenant_api` pipeline authenticates the API key; the plugs below decide
  what it may do, through `AlterneraWeb.OperationalApiAccess`. The actions
  themselves run with `authorize?: false`, so those plugs are the only check.

    * An action that names a tenant (the `:id` path segment of
      `PATCH /tenants/:id`, the `tenant_id` parameter everywhere else) is judged
      in that tenant. Changes need an effective `tenant_admin` role;
      `tenant-connection-stats` needs any role.
    * `refresh-settings` needs `tenant_admin` in the key's own tenant, and
      `pool-stats` any role there. Both then reach only as far as the caller
      does: `refresh-settings` reloads that tenant's settings and `pool-stats`
      lists that tenant's pools, unless the key is an installation super
      admin's, in which case both cover every tenant.
    * `health` needs only a valid key.
  """

  use AlterneraWeb, :controller

  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Policies.SuperAdminCheck
  alias Alternera.Proxy.Authenticator
  alias Alternera.Proxy.ConnectionAdmission
  alias Alternera.Proxy.Streaming.{H1ConnectionPool, H2ConnectionHolder, PoolStats}
  alias Alternera.RateLimiting.RateLimitManager
  alias Alternera.SettingsCache
  alias AlterneraWeb.Plugs.AuthorizeApiTenant

  @envelope :status

  plug AuthorizeApiTenant,
       [role: :tenant_admin, param: "id", envelope: @envelope]
       when action in [:update_tenant]

  plug AuthorizeApiTenant,
       [role: :tenant_admin, param: "tenant_id", envelope: @envelope]
       when action in [
              :invalidate_pipelines_cache,
              :invalidate_tests_cache,
              :invalidate_all_caches,
              :invalidate_settings_cache,
              :reset_rate_limits,
              :reset_connection_count
            ]

  plug AuthorizeApiTenant,
       [role: :log_viewer, param: "tenant_id", envelope: @envelope]
       when action in [:tenant_connection_stats]

  plug :authorize_installation, :tenant_admin when action in [:refresh_settings]
  plug :authorize_installation, :log_viewer when action in [:pool_stats]

  # Named no tenant, so there is nothing for `AuthorizeApiTenant` to read: the
  # key's own tenant is the scope.
  defp authorize_installation(conn, required_role),
    do: AuthorizeApiTenant.authorize_installation(conn, required_role, @envelope)

  @doc """
  Refresh the settings cache and authenticator cache.

  POST /api/system/refresh-settings

  The refresh reaches as far as the caller does, which the
  `:authorize_installation` plug has already worked out: an installation-wide
  key reloads every tenant, a tenant-bound one reloads its own. The route
  names no tenant, so it used to reload every tenant's settings for whoever
  called it — a read whose cost grows with the tenant count, set off by a
  `tenant_admin` key on any one tenant, however new.

  Reloading one tenant is also the stricter answer: `SettingsCache.refresh/0`
  is a cast, so it returns before the settings are in the cache, while the
  single-tenant path writes them before answering.
  """
  def refresh_settings(conn, _params) do
    scope = conn.assigns.visible_tenant_ids

    case refresh_scope(scope) do
      :ok ->
        # Reinitialize the authenticator cache
        Authenticator.init_cache()

        Logger.info("[SystemController] Settings cache refreshed via API for #{inspect(scope)}")

        json(conn, %{status: "ok", message: "Settings cache refreshed"})

      {:error, error} ->
        Logger.error(
          "[SystemController] Could not refresh settings for #{inspect(scope)}: #{inspect(error)}"
        )

        conn
        |> put_status(:not_found)
        |> json(%{status: "error", message: "Tenant not found", error: inspect(error)})
    end
  end

  defp refresh_scope(:all), do: SettingsCache.refresh()

  defp refresh_scope([tenant_id]) do
    case Tenant.get_by_id(%{id: tenant_id}, authorize?: false) do
      {:ok, tenant} -> SettingsCache.update_tenant_settings_sync(tenant_id, tenant)
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  Health check endpoint.

  GET /api/system/health
  """
  def health(conn, _params) do
    json(conn, %{
      status: "ok",
      timestamp: DateTime.utc_now() |> DateTime.to_iso8601(),
      # The command-line client compares it with its own and warns when
      # they differ: neither side keeps compatibility with another version.
      version: to_string(Application.spec(:alternera, :vsn))
    })
  end

  @doc """
  Get connection pool statistics.

  GET /api/system/pool-stats

  Returns information about the current state of connection pools,
  including per-tenant pool counts and HTTP/2 connection statistics.

  Every entry names its tenant and upstream host, so the lists are cut to the
  tenants the caller may see. The `:authorize_installation` plug assigns them:
  deciding who may call this and deciding what they see is one question, and
  answering it twice left two places to disagree.
  """
  def pool_stats(conn, _params) do
    visible = conn.assigns.visible_tenant_ids
    pools = visible_only(PoolStats.get_stats().pools, visible)
    http2_stats = PoolStats.get_http2_connection_stats()
    http2_hosts = visible_only(http2_stats.hosts, visible)

    http2_stats = %{
      http2_stats
      | hosts: http2_hosts,
        total_connections: http2_hosts |> Enum.map(& &1.connection_count) |> Enum.sum()
    }

    streaming = %{
      h1_pools:
        H1ConnectionPool.list_pools() |> visible_only(visible) |> Enum.map(&Map.delete(&1, :pid)),
      h2_holders:
        H2ConnectionHolder.list_holders()
        |> visible_only(visible)
        |> Enum.map(&Map.delete(&1, :pid))
    }

    json(conn, %{
      pool_count: length(pools),
      pools: Enum.map(pools, &stringify_pool_name/1),
      http2: stringify_http2_pool_names(http2_stats),
      streaming: streaming
    })
  end

  defp visible_only(entries, :all), do: entries
  defp visible_only(entries, tenant_ids), do: Enum.filter(entries, &(&1.tenant_id in tenant_ids))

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

    if Map.has_key?(update_params, :disabled) and not super_admin?(conn) do
      refuse_disabled_flag(conn, tenant_id)
    else
      do_update_tenant(conn, tenant_id, update_params)
    end
  end

  # Disabling a tenant suspends it, so the flag is a super admin's (`Tenant`'s
  # policy); this route updates with authorize?: false and has to ask itself.
  defp super_admin?(conn),
    do: SuperAdminCheck.user?(conn.assigns[:current_user])

  defp refuse_disabled_flag(conn, tenant_id) do
    user = conn.assigns[:current_user]

    Logger.warning(
      "[SystemController] Refused to change whether tenant #{tenant_id} is disabled: " <>
        "#{inspect(user && user.id)} is not a super admin"
    )

    conn
    |> put_status(:forbidden)
    |> json(%{status: "error", message: "Only a super admin can disable or re-enable a tenant"})
  end

  defp do_update_tenant(conn, tenant_id, update_params) do
    case Tenant.get_by_id(%{id: tenant_id}, authorize?: false) do
      {:ok, tenant} ->
        case Tenant.update(tenant, update_params, authorize?: false) do
          {:ok, updated_tenant} ->
            Authenticator.init_cache()

            Logger.info(
              "[SystemController] Updated tenant #{tenant_id} via API: #{inspect(Map.keys(update_params))}"
            )

            case refresh_cached_settings(tenant_id) do
              :ok -> tenant_updated(conn, updated_tenant)
              {:error, _reason} -> settings_not_refreshed(conn, tenant_id)
            end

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

  defp tenant_updated(conn, tenant) do
    json(conn, %{
      status: "ok",
      tenant: %{
        id: tenant.id,
        name: tenant.name,
        # Legacy fields (kept during transition)
        inbound_protocol_preference: tenant.inbound_protocol_preference,
        outbound_protocol_preference: tenant.outbound_protocol_preference,
        websocket_enabled: tenant.websocket_enabled,
        # New protocol control fields
        allowed_inbound_protocols: tenant.allowed_inbound_protocols,
        allowed_outbound_protocols: tenant.allowed_outbound_protocols,
        protocol_bridging: tenant.protocol_bridging,
        allowed_protocol_bridges: tenant.allowed_protocol_bridges
      }
    })
  end

  # 503 and not an ok: the row is saved, but the proxy still runs on the old
  # settings. Sending the same PATCH again is safe.
  defp settings_not_refreshed(conn, tenant_id) do
    conn
    |> put_status(:service_unavailable)
    |> json(%{
      status: "error",
      message: "The tenant was updated, but the proxy has not taken the new settings; try again",
      tenant_id: tenant_id
    })
  end

  # The update's own `RefreshSettingsCache` change writes the cache too, but
  # only logs a failure, and a caller sends traffic on this answer. The row is
  # read again: the update's struct may lack what someone else saved meanwhile.
  defp refresh_cached_settings(tenant_id) do
    case Tenant.get_by_id(%{id: tenant_id}, authorize?: false) do
      {:ok, tenant} ->
        SettingsCache.update_tenant_settings_sync(tenant_id, tenant)

      {:error, reason} ->
        log_refresh_failure(tenant_id, reason)
        {:error, reason}
    end
  catch
    :exit, reason ->
      log_refresh_failure(tenant_id, reason)
      {:error, reason}
  end

  defp log_refresh_failure(tenant_id, reason) do
    Logger.error(
      "[SystemController] Updated tenant #{tenant_id}, but its settings cache did not " <>
        "refresh: #{inspect(reason)}"
    )
  end

  @doc """
  Invalidate the pipelines cache for a tenant.

  POST /api/system/invalidate-pipelines-cache
  Body: {"tenant_id": "uuid"}

  This endpoint is used by system tests to force cache invalidation
  across BEAM process boundaries.
  """
  def invalidate_pipelines_cache(conn, %{"tenant_id" => tenant_id}) do
    alias Alternera.Pipelines
    alias Alternera.Pipelines.Runtime

    # Clear all pipelines caches for this tenant
    Pipelines.Engine.clear_cache(tenant_id)

    # Also clear the host pipelines cache and eval mode cache
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant_id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant_id)

    # Unload compiled pipelines module to force use of interpreted pipelines
    # This is critical for system tests that create pipelines dynamically
    Runtime.unload_module(tenant_id)

    # Clear from ETS cache directly
    try do
      :ets.delete(:pipelines_cache, {tenant_id, :pipelines})
      :ets.delete(:pipelines_cache, tenant_id)

      # Clear host pipelines cache entries for this tenant
      match_spec = [
        {{{:"$1", :host_has_pipelines, :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
      ]

      :ets.select_delete(:pipelines_cache, match_spec)
    rescue
      ArgumentError -> :ok
    end

    Logger.info("[SystemController] Invalidated pipelines cache for tenant #{tenant_id}")

    json(conn, %{status: "ok", message: "Pipelines cache invalidated", tenant_id: tenant_id})
  end

  @doc """
  Invalidate the tests (mocks/spies) cache for a tenant.

  POST /api/system/invalidate-tests-cache
  Body: {"tenant_id": "uuid"}

  This endpoint is used by system tests to force cache invalidation
  across BEAM process boundaries.
  """
  def invalidate_tests_cache(conn, %{"tenant_id" => tenant_id}) do
    alias Alternera.Testing.TestMatcher
    alias Alternera.Testing.TestsStorage

    # Invalidate the tests compilation status cache
    TestsStorage.invalidate_cache(tenant_id)

    # Clear the host no-match cache - critical for newly created mocks
    TestMatcher.invalidate_host_no_match_cache(tenant_id)

    # Clear the test list cache
    TestMatcher.invalidate_test_list_cache(tenant_id)

    # Broadcast via PubSub to notify any subscribers
    Phoenix.PubSub.broadcast(
      Alternera.PubSub,
      "tests:changes",
      {:tests_changed, tenant_id}
    )

    Logger.info("[SystemController] Invalidated tests cache for tenant #{tenant_id}")

    json(conn, %{status: "ok", message: "Tests cache invalidated", tenant_id: tenant_id})
  end

  @doc """
  Invalidate all caches for a tenant.

  POST /api/system/invalidate-all-caches
  Body: {"tenant_id": "uuid"}

  Convenience endpoint to invalidate pipelines, tests, and settings caches.

  Every step names the tenant. This used to end in `SettingsCache.refresh/0`,
  which reloads *every* tenant's settings from the database — an
  installation-wide read any tenant's `tenant_admin` key could set off, and one
  whose blast radius grows with the number of tenants. It reloads the named
  tenant the way `update_tenant/2` does instead: read the row, write that
  tenant's settings. That is also stricter than what it replaced, since
  `refresh/0` is a cast and this returns only once the cache holds the new
  settings.

  Deleting the cached entry is not an option here — `SettingsCache.get_settings/1`
  answers `%{}` for a missing tenant rather than loading one, so an
  invalidation without a reload leaves the tenant running on defaults (no
  ignored hosts, `:record_all`) until the periodic refresh.
  """
  def invalidate_all_caches(conn, %{"tenant_id" => tenant_id}) do
    # Invalidate pipelines cache
    invalidate_pipelines_cache_internal(tenant_id)

    # Invalidate tests cache
    invalidate_tests_cache_internal(tenant_id)

    case Tenant.get_by_id(%{id: tenant_id}, authorize?: false) do
      {:ok, tenant} ->
        SettingsCache.update_tenant_settings_sync(tenant_id, tenant)

        # Creates the auth tables if they are somehow missing; it clears
        # nothing. Kept for parity with `update_tenant/2`.
        Authenticator.init_cache()

        Logger.info("[SystemController] Invalidated all caches for tenant #{tenant_id}")

        json(conn, %{status: "ok", message: "All caches invalidated", tenant_id: tenant_id})

      {:error, error} ->
        Logger.error(
          "[SystemController] Could not reload settings for tenant #{tenant_id}: #{inspect(error)}"
        )

        conn
        |> put_status(:not_found)
        |> json(%{status: "error", message: "Tenant not found", error: inspect(error)})
    end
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

  @doc """
  Get connection statistics for a specific tenant.

  GET /api/system/tenant-connection-stats/:tenant_id

  Returns current connection count, max connections limit, and quota status.
  """
  def tenant_connection_stats(conn, %{"tenant_id" => tenant_id}) do
    stats = ConnectionAdmission.tenant_connection_stats(tenant_id)

    json(conn, %{status: "ok", stats: stats})
  end

  # Internal helper for pipelines cache invalidation
  defp invalidate_pipelines_cache_internal(tenant_id) do
    alias Alternera.Pipelines
    alias Alternera.Pipelines.Runtime

    Pipelines.Engine.clear_cache(tenant_id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant_id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant_id)

    # Unload compiled pipelines module to force use of interpreted pipelines
    # This is critical for system tests that create pipelines dynamically
    Runtime.unload_module(tenant_id)

    try do
      :ets.delete(:pipelines_cache, {tenant_id, :pipelines})
      :ets.delete(:pipelines_cache, tenant_id)

      match_spec = [
        {{{:"$1", :host_has_pipelines, :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
      ]

      :ets.select_delete(:pipelines_cache, match_spec)
    rescue
      ArgumentError -> :ok
    end
  end

  # Internal helper for tests cache invalidation
  defp invalidate_tests_cache_internal(tenant_id) do
    alias Alternera.Testing.TestMatcher
    alias Alternera.Testing.TestsStorage

    TestsStorage.invalidate_cache(tenant_id)
    # Also clear the host no-match cache - critical for newly created mocks
    TestMatcher.invalidate_host_no_match_cache(tenant_id)
    # Clear the test list cache
    TestMatcher.invalidate_test_list_cache(tenant_id)

    Phoenix.PubSub.broadcast(
      Alternera.PubSub,
      "tests:changes",
      {:tests_changed, tenant_id}
    )
  end

  # This endpoint calls Tenant.update with authorize?: false, so the Tenant
  # resource's licence policies do NOT run here. `Tenant.strip_unlicensed_settings/1`
  # applies the same table those policies read (`Tenant.licensed_settings_gates/0`),
  # so a field that becomes gated there is gated here without a second list to
  # keep in step — a hand-copied list once let the per-table retention fields
  # through. Only a NON-default value is dropped: reverting to the free-tier
  # default (rate_limit_enabled: false, …) must stay
  # possible after a licence lapse. The streaming-bridge fields
  # (streaming_bridge_*, bridge_refusal_action) are not licensed and pass through.
  defp strip_licensed_fields(params) do
    {kept, stripped} = Tenant.strip_unlicensed_settings(params)

    Enum.each(stripped, fn {feature, fields} ->
      Logger.warning(
        "[SystemController] Dropping licensed fields #{inspect(fields)}: #{feature} not enabled"
      )
    end)

    kept
  end

  # Convert known string params to atoms for Ash
  # SECURITY: Only converts known parameter keys to atoms to prevent atom exhaustion DoS
  defp convert_atom_params(params) do
    atom_fields = [
      "inbound_protocol_preference",
      "outbound_protocol_preference",
      "recording_mode",
      "database_outage_policy",
      "spool_full_policy",
      "retry_policy",
      "ssl_verification_mode",
      "protocol_bridging",
      # T109: Bridge operator controls (FR-013). Without these in the
      # allowlist, the controller silently drops the params and the
      # tenant stays at the default value, which is why
      # operator_bridge_controls_test.exs initially failed 0/6.
      "streaming_bridge_h2_to_h1",
      "streaming_bridge_h1_to_h2",
      "bridge_refusal_action",
      # Spec 065: without it the parameter is silently dropped.
      "pipeline_error_detail"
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
      # Streaming proxy (feature 023) operator setting. Tests need to flip
      # it via API; allowlist it so the param-drop allowlist doesn't
      # silently swallow it.
      "body_matching_enabled",
      "body_transformations_enabled"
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
      "pipeline_executions_retention",
      "compiled_versions_to_keep",
      "http1_pool_timeout_ms",
      "http1_idle_timeout_ms",
      "http2_max_connections_per_host",
      "http2_busy_threshold",
      "inbound_http2_max_concurrent_streams",
      # Streaming proxy tunables.
      "body_inspect_max_bytes",
      "body_match_max_bytes",
      "spool_threshold_bytes",
      "script_cache_max_entries",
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
      "default_pipeline_organize_by",
      "default_search_organize_by",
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

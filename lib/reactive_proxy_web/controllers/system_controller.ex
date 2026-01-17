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
  alias ReactiveProxy.Proxy.MintPoolHttpClient
  alias ReactiveProxy.SettingsCache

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
    # Get basic pool stats
    pool_stats = MintPoolHttpClient.get_stats()

    # Get detailed HTTP/2 connection stats
    http2_stats = MintPoolHttpClient.get_http2_connection_stats()

    json(conn, %{
      pool_count: pool_stats.pool_count,
      pools: pool_stats.pools,
      http2: http2_stats
    })
  end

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
                inbound_protocol_preference: updated_tenant.inbound_protocol_preference,
                outbound_protocol_preference: updated_tenant.outbound_protocol_preference,
                websocket_enabled: updated_tenant.websocket_enabled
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

  # Convert known string params to atoms for Ash
  defp convert_atom_params(params) do
    atom_fields = [
      "inbound_protocol_preference",
      "outbound_protocol_preference",
      "recording_mode",
      "retry_policy",
      "ssl_verification_mode"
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
      "rate_limit_persist_month"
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
      "save_large_payload_to_file_domains"
    ]

    params
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      atom_key = String.to_atom(key)

      converted_value =
        cond do
          key in atom_fields and is_binary(value) ->
            String.to_atom(value)

          key in boolean_fields and is_binary(value) ->
            value in ["true", "1"]

          key in list_fields ->
            # List fields are passed through as-is (already arrays from JSON)
            value

          true ->
            value
        end

      Map.put(acc, atom_key, converted_value)
    end)
  end
end

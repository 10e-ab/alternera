defmodule ReactiveProxyWeb.TestController do
  @moduledoc """
  API endpoints for remote system test configuration and data access.

  ## Security

  These endpoints are disabled by default and protected by two layers:

  1. **`test_mode_enabled` config flag** (default: `false`) — when false, ALL
     endpoints return 403 Forbidden immediately. The flag is off in production
     and off in development by default. Only enable it temporarily when running
     system tests against a remote server.

  2. **Tenant API key authentication** — authenticated via the `:tenant_api`
     pipeline which uses `AshAuthentication.Strategy.ApiKey.Plug` against the
     Tenant resource. The authenticated tenant is available as
     `conn.assigns.current_tenant`.

  All requests are audit-logged with IP and user-agent.

  **WARNING: These endpoints allow reconfiguring tenant settings (protocol
  preferences, passthrough hosts) and querying recorded HTTP exchanges.
  Never enable `test_mode_enabled` in production.**

  ## Endpoints

  ### Tenant Configuration
  - POST /api/test/tenants/:id/configure - Configure tenant for specific protocol
  - POST /api/test/tenants/:id/reset - Reset tenant to default settings
  - POST /api/test/tenants/:id/passthrough - Configure passthrough hosts
  - POST /api/test/tenants/:id/passthrough/clear - Clear passthrough hosts

  ### Performance Metrics (global, not tenant-scoped)
  - POST /api/test/metrics/enable - Enable metrics collection
  - POST /api/test/metrics/disable - Disable metrics collection
  - GET /api/test/metrics/report - Get current metrics report

  ### Exchange Queries
  - GET /api/test/exchanges - Query exchanges (scoped to API key's tenant)
  - GET /api/test/exchanges/:id - Get specific exchange (scoped to API key's tenant)
  """

  use ReactiveProxyWeb, :controller
  require Logger

  import Ecto.Query

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Telemetry.PerformanceMetrics
  alias ReactiveProxy.Testing.LoadTestSetup

  # Plugs run in order: test mode check, tenant access, audit logging
  # API key authentication is handled by the :tenant_api pipeline in the router
  plug :verify_test_mode_enabled

  plug :verify_tenant_access
       when action in [
              :configure_tenant,
              :reset_tenant,
              :configure_passthrough,
              :clear_passthrough
            ]

  plug :audit_log_request

  # ============================================================================
  # Security Plugs
  # ============================================================================

  defp verify_test_mode_enabled(conn, _opts) do
    if Application.get_env(:reactive_proxy, :test_mode_enabled, false) do
      conn
    else
      conn
      |> put_status(:forbidden)
      |> json(%{
        error: "Test mode not enabled",
        message: "Test API endpoints are only available when :test_mode_enabled is true in config"
      })
      |> halt()
    end
  end

  defp verify_tenant_access(conn, _opts) do
    tenant_id = conn.assigns.current_tenant.id
    requested_tenant_id = conn.params["id"]

    if tenant_id == requested_tenant_id do
      conn
    else
      Logger.warning(
        "Test API tenant access denied: API key belongs to tenant #{tenant_id}, " <>
          "but request targets tenant #{requested_tenant_id}"
      )

      conn
      |> put_status(:forbidden)
      |> json(%{
        error: "Tenant access denied",
        message: "API key does not have access to this tenant"
      })
      |> halt()
    end
  end

  defp audit_log_request(conn, _opts) do
    # Log all test API access for security audit trail
    Logger.info(
      "Test API access: #{conn.method} #{conn.request_path}",
      remote_ip: get_remote_ip(conn),
      user_agent: get_user_agent(conn)
    )

    conn
  end

  defp get_remote_ip(conn) do
    # Only use conn.remote_ip (set by the web server) - don't trust X-Forwarded-For
    # as it's user-controlled and can be spoofed for audit log pollution
    to_string(:inet_parse.ntoa(conn.remote_ip))
  end

  defp get_user_agent(conn) do
    case get_req_header(conn, "user-agent") do
      [ua | _] -> ua
      [] -> "unknown"
    end
  end

  # ============================================================================
  # Tenant Configuration Endpoints
  # ============================================================================

  @doc """
  POST /api/test/tenants/:id/configure

  Configure a tenant for a specific protocol (used by load tests).

  ## Request Body
  ```json
  {
    "protocol": "http" | "https" | "http2" | "websocket"
  }
  ```

  ## Response
  ```json
  {
    "success": true,
    "tenant": {...}
  }
  ```
  """
  def configure_tenant(conn, %{"id" => tenant_id} = params) do
    protocol_str = params["protocol"] || params[:protocol]

    protocol =
      case protocol_str do
        "http" -> :http
        "https" -> :https
        "http2" -> :http2
        "websocket" -> :websocket
        _ -> nil
      end

    if is_nil(protocol) do
      conn
      |> put_status(:bad_request)
      |> json(%{error: "Invalid protocol. Must be one of: http, https, http2, websocket"})
    else
      case LoadTestSetup.configure_for_protocol(protocol, tenant_id) do
        {:ok, tenant} ->
          conn
          |> put_status(:ok)
          |> json(%{
            success: true,
            tenant: %{
              id: tenant.id,
              name: tenant.name,
              websocket_enabled: tenant.websocket_enabled,
              inbound_protocol_preference: tenant.inbound_protocol_preference
            }
          })

        {:error, reason} ->
          Logger.error("Failed to configure tenant: #{inspect(reason)}")

          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "Failed to configure tenant"})
      end
    end
  end

  @doc """
  POST /api/test/tenants/:id/reset

  Reset tenant to default settings.

  ## Response
  ```json
  {
    "success": true,
    "tenant": {...}
  }
  ```
  """
  def reset_tenant(conn, %{"id" => tenant_id}) do
    case LoadTestSetup.reset_tenant_settings(tenant_id) do
      {:ok, tenant} ->
        conn
        |> put_status(:ok)
        |> json(%{
          success: true,
          tenant: %{
            id: tenant.id,
            name: tenant.name
          }
        })

      {:error, reason} ->
        Logger.error("Failed to reset tenant: #{inspect(reason)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Failed to reset tenant"})
    end
  end

  @doc """
  POST /api/test/tenants/:id/passthrough

  Configure passthrough hosts for a tenant.

  ## Request Body
  ```json
  {
    "hosts": ["example.com", "api.example.com"]
  }
  ```

  ## Response
  ```json
  {
    "success": true,
    "tenant": {...}
  }
  ```
  """
  def configure_passthrough(conn, %{"id" => tenant_id, "hosts" => hosts}) when is_list(hosts) do
    case LoadTestSetup.configure_passthrough_hosts(hosts, tenant_id) do
      {:ok, tenant} ->
        conn
        |> put_status(:ok)
        |> json(%{
          success: true,
          tenant: %{
            id: tenant.id,
            name: tenant.name,
            ignored_hosts: tenant.ignored_hosts
          }
        })

      {:error, reason} ->
        Logger.error("Failed to configure passthrough: #{inspect(reason)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Failed to configure passthrough"})
    end
  end

  def configure_passthrough(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "Missing or invalid 'hosts' parameter (must be an array)"})
  end

  @doc """
  POST /api/test/tenants/:id/passthrough/clear

  Clear all passthrough hosts for a tenant.

  ## Response
  ```json
  {
    "success": true,
    "tenant": {...}
  }
  ```
  """
  def clear_passthrough(conn, %{"id" => tenant_id}) do
    case LoadTestSetup.clear_passthrough_hosts(tenant_id) do
      {:ok, tenant} ->
        conn
        |> put_status(:ok)
        |> json(%{
          success: true,
          tenant: %{
            id: tenant.id,
            name: tenant.name,
            ignored_hosts: tenant.ignored_hosts
          }
        })

      {:error, reason} ->
        Logger.error("Failed to clear passthrough hosts: #{inspect(reason)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Failed to clear passthrough hosts"})
    end
  end

  # ============================================================================
  # Performance Metrics Endpoints
  # ============================================================================

  @doc """
  POST /api/test/metrics/enable

  Enable performance metrics collection.
  """
  def enable_metrics(conn, _params) do
    case PerformanceMetrics.enable() do
      :ok ->
        conn
        |> put_status(:ok)
        |> json(%{success: true, enabled: true})

      {:error, reason} ->
        Logger.error("Failed to enable metrics: #{inspect(reason)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Failed to enable metrics"})
    end
  end

  @doc """
  POST /api/test/metrics/disable

  Disable performance metrics collection.
  """
  def disable_metrics(conn, _params) do
    case PerformanceMetrics.disable() do
      :ok ->
        conn
        |> put_status(:ok)
        |> json(%{success: true, enabled: false})

      {:error, reason} ->
        Logger.error("Failed to disable metrics: #{inspect(reason)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Failed to disable metrics"})
    end
  end

  @doc """
  GET /api/test/metrics/report

  Get current performance metrics report.
  """
  def get_metrics(conn, _params) do
    case PerformanceMetrics.get_metrics() do
      {:ok, metrics} ->
        conn
        |> put_status(:ok)
        |> json(%{success: true, metrics: metrics})

      {:error, :not_enabled} ->
        conn
        |> put_status(:ok)
        |> json(%{success: true, enabled: false, metrics: nil})

      {:error, reason} ->
        Logger.error("Failed to get metrics: #{inspect(reason)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Failed to get metrics"})
    end
  end

  # ============================================================================
  # Exchange Query Endpoints
  # ============================================================================

  @doc """
  GET /api/test/exchanges

  Query exchanges with filters.

  ## Query Parameters
  - test_id: Filter by x-test-request-id header value
  - status: Filter by HTTP status code
  - limit: Max results (default: 100, max: 1000)
  - offset: Pagination offset (default: 0)

  ## Response
  ```json
  {
    "success": true,
    "exchanges": [...],
    "count": 10
  }
  ```
  """
  def list_exchanges(conn, params) do
    # Always scope to the authenticated tenant
    tenant_id = conn.assigns.current_tenant.id
    test_id = params["test_id"]
    status = params["status"]
    limit = min(parse_int(params["limit"], 100), 1000)
    offset = parse_int(params["offset"], 0)

    query = from(e in HttpExchange, where: e.tenant_id == ^tenant_id)

    query =
      if test_id do
        from e in query,
          where: fragment("?->>'x-test-request-id' = ?", e.request_headers, ^test_id)
      else
        query
      end

    query =
      if status do
        status_int = parse_int(status, nil)

        if status_int do
          from e in query, where: e.status_code == ^status_int
        else
          query
        end
      else
        query
      end

    query =
      from e in query,
        order_by: [desc: e.inserted_at],
        limit: ^limit,
        offset: ^offset

    exchanges = ReactiveProxy.TrafficRepo.all(query)

    # Convert to JSON-friendly format
    exchanges_json =
      Enum.map(exchanges, fn ex ->
        %{
          id: ex.id,
          tenant_id: ex.tenant_id,
          proxy_user_id: ex.proxy_user_id,
          method: ex.method,
          url: ex.url,
          # Use status_code from DB, return as 'status' for API
          status: ex.status_code,
          request_headers: ex.request_headers,
          response_headers: ex.response_headers,
          request_body_truncated: ex.request_is_truncated,
          response_body_truncated: ex.response_is_truncated,
          inserted_at: ex.inserted_at
        }
      end)

    conn
    |> put_status(:ok)
    |> json(%{
      success: true,
      exchanges: exchanges_json,
      count: length(exchanges_json)
    })
  end

  @doc """
  GET /api/test/exchanges/:id

  Get a specific exchange by ID.

  ## Response
  ```json
  {
    "success": true,
    "exchange": {...}
  }
  ```
  """
  def get_exchange(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id

    case ReactiveProxy.TrafficRepo.get(HttpExchange, id) do
      nil ->
        conn
        |> put_status(:not_found)
        |> json(%{error: "Exchange not found"})

      %{tenant_id: ^tenant_id} = exchange ->
        conn
        |> put_status(:ok)
        |> json(%{
          success: true,
          exchange: %{
            id: exchange.id,
            tenant_id: exchange.tenant_id,
            proxy_user_id: exchange.proxy_user_id,
            method: exchange.method,
            url: exchange.url,
            status: exchange.status_code,
            request_headers: exchange.request_headers,
            response_headers: exchange.response_headers,
            request_body: exchange.request_text_body || exchange.request_binary_body,
            response_body: exchange.response_text_body || exchange.response_binary_body,
            request_body_truncated: exchange.request_is_truncated,
            response_body_truncated: exchange.response_is_truncated,
            inserted_at: exchange.inserted_at
          }
        })

      _other_tenant ->
        # Exchange exists but belongs to a different tenant - return 404
        # to avoid leaking existence of other tenants' data
        conn
        |> put_status(:not_found)
        |> json(%{error: "Exchange not found"})
    end
  end

  # Safe integer parsing - returns default on invalid input instead of raising
  defp parse_int(nil, default), do: default

  defp parse_int(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> default
    end
  end

  defp parse_int(_, default), do: default
end

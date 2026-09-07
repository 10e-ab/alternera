defmodule ReactiveProxyWeb.AshJsonApiRouter do
  @moduledoc """
  JSON API router for Ash resources.
  """
  use AshJsonApi.Router,
    domains: [
      ReactiveProxy.RoutingRules,
      ReactiveProxy.Proxy,
      ReactiveProxy.Testing,
      ReactiveProxy.Accounts,
      ReactiveProxy.SSL,
      ReactiveProxy.Observatory
    ],
    open_api: "/open_api"

  require Logger

  alias ReactiveProxy.Accounts.TenantCache
  alias ReactiveProxyWeb.TenantAccess

  # This callback is called by AshJsonApi to get the tenant for the current request
  # It should extract the tenant from the conn and return it
  # This is called BEFORE actions run, so the tenant is available for all queries
  def init(opts) do
    # Add tenant extraction to the router init
    opts
  end

  # Override the call/2 to set tenant from path before processing
  def call(conn, opts) do
    # Extract tenant_id from the request path using regex
    # Handles paths like: /api/tenants/:tenant_id/routing-rules/:id
    # or: /api/json/tenants/:tenant_id/routing-rules/:id
    #
    # Note: We extract from request_path instead of path_params because
    # Phoenix's forward/2 strips the matched path, leaving path_params empty
    # when this router is called.
    tenant_id =
      case Regex.run(
             ~r/\/tenants\/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/,
             conn.request_path
           ) do
        [_full_match, id] -> id
        nil -> nil
      end

    # Validate tenant membership if tenant_id is present
    with {:ok, _} <- validate_tenant_access(conn, tenant_id),
         :ok <- validate_tenant_enabled(conn, tenant_id) do
      # Set tenant context and continue
      conn =
        if tenant_id && is_binary(tenant_id) && tenant_id != "" do
          Ash.PlugHelpers.set_tenant(conn, tenant_id)
        else
          conn
        end

      # Call the parent implementation
      super(conn, opts)
    else
      {:error, :forbidden} ->
        conn
        |> Plug.Conn.put_status(:forbidden)
        |> Phoenix.Controller.json(%{
          errors: [
            %{status: "403", title: "Forbidden", detail: "You do not have access to this tenant"}
          ]
        })
        |> Plug.Conn.halt()

      {:error, :tenant_disabled} ->
        conn
        |> Plug.Conn.put_status(:forbidden)
        |> Phoenix.Controller.json(%{
          errors: [
            %{status: "403", title: "Forbidden", detail: "This tenant is disabled"}
          ]
        })
        |> Plug.Conn.halt()

      {:error, :tenant_not_found} ->
        conn
        |> Plug.Conn.put_status(:not_found)
        |> Phoenix.Controller.json(%{
          errors: [
            %{status: "404", title: "Not Found", detail: "Tenant not found"}
          ]
        })
        |> Plug.Conn.halt()

      {:error, :tenant_unreadable} ->
        conn
        |> Plug.Conn.put_status(:forbidden)
        |> Phoenix.Controller.json(%{
          errors: [
            %{status: "403", title: "Forbidden", detail: "Tenant could not be verified"}
          ]
        })
        |> Plug.Conn.halt()
    end
  end

  # Route segments of the Tenant resource's OWN management routes (see the
  # `json_api` block in `ReactiveProxy.Accounts.Tenant` — keep in lockstep).
  # These must stay reachable on a disabled tenant: seeing the record and
  # PATCHing `/:id/basic` is how a tenant gets re-enabled over the API.
  @tenant_management_segments ~w(basic masking recording protocol retention
    rate-limits pool storage connection-quota testing reverse-proxy)

  # A disabled tenant refuses every tenant-scoped operation except managing
  # the tenant record itself. Membership was already validated above, so this
  # only decides enabled/disabled. Fails closed: an unreadable tenant refuses.
  defp validate_tenant_enabled(_conn, nil), do: :ok

  defp validate_tenant_enabled(conn, tenant_id) do
    if tenant_management_route?(conn.request_path, tenant_id) do
      :ok
    else
      case TenantCache.fetch(tenant_id) do
        {:ok, %{disabled: true}} ->
          Logger.warning(
            "[AshJsonApiRouter] Refused request to disabled tenant #{tenant_id} " <>
              "(#{conn.method} #{conn.request_path})"
          )

          {:error, :tenant_disabled}

        {:ok, _tenant} ->
          :ok

        {:error, error} ->
          refuse_unreadable_tenant(conn, tenant_id, error)
      end
    end
  end

  # A tenant that cannot be read still refuses (fail closed), but the two
  # reasons are not the same thing to whoever reads the log or the response.
  # A nonexistent id is reachable here without a typo in the database: a
  # super-admin-bypass actor skips the membership check in
  # `validate_tenant_access/2`, so a deleted or mistyped tenant id lands
  # straight on this branch. Answering "this tenant is disabled" sends that
  # operator looking for a tenant that was never there.
  defp refuse_unreadable_tenant(conn, tenant_id, error) do
    if tenant_not_found?(error) do
      Logger.warning(
        "[AshJsonApiRouter] Request for unknown tenant #{tenant_id} " <>
          "(#{conn.method} #{conn.request_path})"
      )

      {:error, :tenant_not_found}
    else
      Logger.error(
        "[AshJsonApiRouter] Could not check disabled state of tenant #{tenant_id}: " <>
          inspect(error)
      )

      {:error, :tenant_unreadable}
    end
  end

  defp tenant_not_found?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &tenant_not_found?/1)

  defp tenant_not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp tenant_not_found?(_error), do: false

  defp tenant_management_route?(request_path, tenant_id) do
    case String.split(request_path, "/tenants/#{tenant_id}", parts: 2) do
      [_prefix, remainder] ->
        case String.trim_leading(remainder, "/") |> String.trim_trailing("/") do
          "" -> true
          segment -> segment in @tenant_management_segments
        end

      _ ->
        false
    end
  end

  # Validates that the current user may act in the requested tenant. The rule
  # itself (API-key pinning, the licensed super-admin bypass, enabled
  # membership) lives in `ReactiveProxyWeb.TenantAccess`, shared with the
  # webhook controller so the two surfaces cannot drift apart on tenant
  # isolation.
  defp validate_tenant_access(conn, nil), do: {:ok, conn}

  defp validate_tenant_access(conn, tenant_id) do
    case Ash.PlugHelpers.get_actor(conn) do
      nil ->
        # No actor set - let the auth middleware handle this
        {:ok, conn}

      actor ->
        case TenantAccess.allows?(actor, tenant_id) do
          :ok -> {:ok, :authorized}
          {:error, :forbidden} -> {:error, :forbidden}
        end
    end
  end
end

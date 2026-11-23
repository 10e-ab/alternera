defmodule AlterneraProxyWeb.AshJsonApiRouter do
  @moduledoc """
  JSON API router for Ash resources.
  """
  use AshJsonApi.Router,
    domains:
      [
        AlterneraProxy.Pipelines,
        AlterneraProxy.Proxy,
        AlterneraProxy.Testing,
        AlterneraProxy.Accounts,
        AlterneraProxy.SSL,
        AlterneraProxy.Observatory
        # The resource packages' domains (spec 069): each resource that
        # exposes `api:` routes under /tenants/:tenant_id/resources/<package>/<id>.
      ] ++ AlterneraProxy.Resources.Registry.domains(),
    open_api: "/open_api"

  require Logger

  alias AlterneraProxyWeb.TenantAccess

  # This callback is called by AshJsonApi to get the tenant for the current request
  # It should extract the tenant from the conn and return it
  # This is called BEFORE actions run, so the tenant is available for all queries
  def init(opts) do
    # Add tenant extraction to the router init
    opts
  end

  # Override the call/2 to set tenant from path before processing
  def call(conn, opts) do
    # Every tenant-scoped route is `/tenants/:tenant_id/...` below the forward
    # point (`/api` or `/api/json`), so `path_info` starts with "tenants" and
    # the id. `forward/2` leaves path_params empty, which is why the segment
    # is read here rather than taken from the matched route.
    #
    # The id is cast and used in its canonical form. A regex that knew only
    # the lower-case spelling let an upper-case id through with no tenant at
    # all: every check below was skipped while Ash cast the same id and
    # served the route. A segment that is not a UUID is refused for the same
    # reason; nothing may reach a `:tenant_id` route without these checks.
    with {:ok, tenant_id} <- tenant_from_path(conn.path_info),
         {:ok, _} <- validate_tenant_access(conn, tenant_id),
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

      {:error, :invalid_tenant_id} ->
        conn
        |> Plug.Conn.put_status(:bad_request)
        |> Phoenix.Controller.json(%{
          errors: [
            %{status: "400", title: "Bad Request", detail: "Tenant id is not a UUID"}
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

  defp tenant_from_path(["tenants", segment | _rest]) do
    with 36 <- byte_size(segment),
         {:ok, tenant_id} <- Ecto.UUID.cast(segment) do
      {:ok, tenant_id}
    else
      _ ->
        Logger.warning("[AshJsonApiRouter] refused tenant path segment #{inspect(segment)}")
        {:error, :invalid_tenant_id}
    end
  end

  defp tenant_from_path(_path_info), do: {:ok, nil}

  # Route segments of the Tenant resource's OWN management routes (see the
  # `json_api` block in `AlterneraProxy.Accounts.Tenant` — keep in lockstep).
  # These must stay reachable on a disabled tenant: seeing the record and
  # PATCHing `/:id/basic` is how a super admin re-enables a tenant over the
  # API (`Tenant`'s policy keeps the flag theirs).
  @tenant_management_segments ~w(basic masking recording protocol retention
    rate-limits pool storage connection-quota testing reverse-proxy)

  # A disabled tenant refuses every tenant-scoped operation except managing
  # the tenant record itself. Membership was already validated above, so this
  # only decides enabled/disabled. Fails closed: an unreadable tenant refuses.
  defp validate_tenant_enabled(_conn, nil), do: :ok

  defp validate_tenant_enabled(conn, tenant_id) do
    if tenant_management_route?(conn.path_info) do
      :ok
    else
      TenantAccess.tenant_enabled(tenant_id, "#{conn.method} #{conn.request_path}")
    end
  end

  # `path_info` drops empty segments, so a trailing slash reads the same.
  defp tenant_management_route?(["tenants", _id]), do: true

  defp tenant_management_route?(["tenants", _id, segment]),
    do: segment in @tenant_management_segments

  defp tenant_management_route?(_path_info), do: false

  # Validates that the current user may act in the requested tenant. The rule
  # itself (API-key pinning, the licensed super-admin bypass, enabled
  # membership) lives in `AlterneraProxyWeb.TenantAccess`, shared with the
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

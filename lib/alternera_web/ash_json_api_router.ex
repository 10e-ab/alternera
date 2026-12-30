defmodule AlterneraWeb.AshJsonApiRouter do
  @moduledoc """
  JSON API router for Ash resources.
  """
  use AshJsonApi.Router,
    domains:
      [
        # The MCP tools' own actions, on the routes their modules list. First,
        # because the first match wins: `/pipelines/grep` is theirs, and
        # `/pipelines/:id` below would take "grep" for an id.
        Alternera.Mcp,
        Alternera.Pipelines,
        # Before `Proxy`, which lists `Testing.Test` too: its `/tests/:id`
        # would take "compilation-status" for an id.
        Alternera.Testing,
        Alternera.Proxy,
        Alternera.Accounts,
        Alternera.SSL,
        Alternera.Observatory,
        Alternera.Specs,
        Alternera.Intakes,
        Alternera.Work,
        Alternera.Conversations,
        Alternera.Landscape,
        Alternera.Alerts
        # The resource packages' domains (spec 069): each resource that
        # exposes `api:` routes under /tenants/:tenant_id/resources/<package>/<id>.
      ] ++ Alternera.Resources.Registry.domains(),
    open_api: "/open_api"

  require Logger

  alias Alternera.Testing.Changes.MaskApiResult
  alias AlterneraWeb.Plugs.McpNormalizeInput
  alias AlterneraWeb.TenantAccess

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
         :ok <- validate_tenant_enabled(conn, tenant_id),
         tool_route = tool_route(conn.method, conn.path_info),
         :ok <- validate_tool(tool_route),
         :ok <- validate_query(conn, tool_route) do
      # Set tenant context and continue
      conn =
        if tenant_id && is_binary(tenant_id) && tenant_id != "" do
          Ash.PlugHelpers.set_tenant(conn, tenant_id)
        else
          conn
        end

      # Marks the actions this request runs as the JSON:API's, so a write's
      # answer is masked as a read's is (`Testing.Changes.MaskApiResult`).
      conn = Ash.PlugHelpers.set_context(conn, MaskApiResult.context())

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

      {:error, {:tool_not_available, name}} ->
        Logger.warning(
          "[AshJsonApiRouter] refused #{conn.method} #{conn.request_path}: #{name} belongs to a " <>
            "feature or a plugin that is off"
        )

        conn
        |> Plug.Conn.put_status(:not_found)
        |> Phoenix.Controller.json(%{
          errors: [%{status: "404", title: "Not Found", detail: "Not found"}]
        })
        |> Plug.Conn.halt()

      {:error, {:unknown_parameters, names}} ->
        Logger.warning(
          "[AshJsonApiRouter] refused unknown query parameters #{inspect(names)} on #{conn.request_path}"
        )

        conn
        |> Plug.Conn.put_status(:bad_request)
        |> Phoenix.Controller.json(%{
          errors:
            for name <- names do
              %{
                status: "400",
                title: "Bad Request",
                detail: "The route has no query parameter #{inspect(name)}",
                source: %{parameter: name}
              }
            end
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

  # A tool whose feature or plugin is off is not offered over MCP; its route
  # reads as absent too. What a tenant turned off for the models that read the
  # tool list (`Assistant.ContextSwitch`) stays: a program reads no such list.
  defp validate_tool(nil), do: :ok

  defp validate_tool({resource, route}) do
    names =
      for tool <- AshAi.Info.tools(Alternera.Mcp),
          tool.resource == resource,
          action_name(tool.action) == route.action,
          do: tool.name

    case names -- McpNormalizeInput.available_tools(names) do
      [] -> :ok
      [name | _] -> {:error, {:tool_not_available, name}}
    end
  end

  defp action_name(%{name: name}), do: name
  defp action_name(name), do: name

  # AshJsonApi drops a query parameter a generic action has no argument for,
  # so a misspelled filter answered with the whole list. On the tools' routes
  # it is refused, as an unknown key of a body is.
  defp validate_query(_conn, nil), do: :ok

  defp validate_query(conn, {resource, route}) do
    conn = Plug.Conn.fetch_query_params(conn)

    case Map.keys(conn.query_params) -- query_names(resource, route) do
      [] -> :ok
      unknown -> {:error, {:unknown_parameters, Enum.sort(unknown)}}
    end
  end

  defp tool_route(method, path_info) do
    Alternera.Mcp
    |> Ash.Domain.Info.resources()
    |> Enum.filter(&(AshJsonApi.Resource in Spark.extensions(&1)))
    |> Enum.find_value(fn resource ->
      case resource.json_api_match_route(method, path_info) do
        {:ok, route, _params} -> {resource, route}
        :error -> nil
      end
    end)
  end

  defp query_names(resource, %{method: :get} = route) do
    in_path = for ":" <> name <- String.split(route.route, "/"), do: name

    arguments =
      for argument <- Ash.Resource.Info.action(resource, route.action).arguments,
          do: to_string(argument.name)

    arguments -- in_path
  end

  defp query_names(_resource, route), do: Enum.map(route.query_params || [], &to_string/1)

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
  # `json_api` block in `Alternera.Accounts.Tenant` — keep in lockstep).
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
  # membership) lives in `AlterneraWeb.TenantAccess`, shared with the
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

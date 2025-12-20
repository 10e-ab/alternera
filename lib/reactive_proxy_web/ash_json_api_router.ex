defmodule ReactiveProxyWeb.AshJsonApiRouter do
  @moduledoc """
  JSON API router for Ash resources.
  """
  use AshJsonApi.Router,
    domains: [ReactiveProxy.RoutingRules, ReactiveProxy.Proxy, ReactiveProxy.Testing],
    open_api: "/open_api"

  require Logger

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

    # Set tenant context if we found a tenant_id
    conn =
      if tenant_id && is_binary(tenant_id) && tenant_id != "" do
        Ash.PlugHelpers.set_tenant(conn, tenant_id)
      else
        conn
      end

    # Call the parent implementation
    super(conn, opts)
  end
end

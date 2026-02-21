defmodule ReactiveProxy.RoutingRules.Preparations.SetTenantFromRoute do
  @moduledoc """
  Preparation that extracts tenant_id from the route path parameters and sets it as the tenant context.

  This is used for AshJsonApi routes where the tenant is part of the URL path (e.g., /tenants/:tenant_id/routing-rules).
  """

  use Ash.Resource.Preparation

  def prepare(query, _opts, context) do
    # Extract tenant_id from various sources in the context
    # Also check the query's existing tenant (set by Ash.PlugHelpers.set_tenant in AshJsonApiRouter)
    from_context = extract_tenant_from_context(context)
    from_query = query.tenant
    from_actor = extract_tenant_from_actor(context)

    # Priority: context arguments > query tenant (from URL path) > actor's current tenant
    tenant_id = from_context || from_query || from_actor

    case tenant_id do
      nil ->
        query

      tenant_id when is_binary(tenant_id) and tenant_id != "" ->
        query
        |> Ash.Query.set_tenant(tenant_id)
        |> Ash.Query.set_argument(:tenant_id, tenant_id)

      _ ->
        query
    end
  end

  defp extract_tenant_from_context(context) do
    # Try to get from arguments first
    case context do
      %{arguments: %{tenant_id: tenant_id}} when not is_nil(tenant_id) ->
        tenant_id

      _ ->
        # Try to get from metadata/conn
        case context do
          %{metadata: %{conn: conn}} ->
            extract_from_conn(conn)

          %{conn: conn} ->
            extract_from_conn(conn)

          _ ->
            nil
        end
    end
  end

  defp extract_from_conn(conn) when is_map(conn) do
    # Try path_params
    case Map.get(conn, :path_params) || Map.get(conn, "path_params") do
      %{"tenant_id" => tenant_id} when not is_nil(tenant_id) ->
        tenant_id

      %{tenant_id: tenant_id} when not is_nil(tenant_id) ->
        to_string(tenant_id)

      _ ->
        # Try params
        case Map.get(conn, :params) || Map.get(conn, "params") do
          %{"tenant_id" => tenant_id} when not is_nil(tenant_id) ->
            tenant_id

          %{tenant_id: tenant_id} when not is_nil(tenant_id) ->
            to_string(tenant_id)

          _ ->
            nil
        end
    end
  end

  defp extract_from_conn(_), do: nil

  defp extract_tenant_from_actor(context) do
    case context do
      %{actor: %{current_tenant_id: tenant_id}} when not is_nil(tenant_id) ->
        tenant_id

      _ ->
        nil
    end
  end
end

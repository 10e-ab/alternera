defmodule ReactiveProxy.RoutingRules.Changes.SetTenantFromRoute do
  @moduledoc """
  Change that extracts tenant_id from the route path parameters and sets it as the tenant context.

  This is used for AshJsonApi routes where the tenant is part of the URL path (e.g., /tenants/:tenant_id/routing-rules).
  """

  use Ash.Resource.Change
  alias Ash.Resource.Info
  require Logger

  def change(changeset, _opts, context) do
    # Debug: log the full context structure
    Logger.debug("SetTenantFromRoute context keys: #{inspect(Map.keys(context))}")

    # Extract tenant_id from various sources in the context
    tenant_id =
      extract_tenant_from_context(context) ||
        extract_tenant_from_actor(context)

    Logger.debug("SetTenantFromRoute extracted tenant_id: #{inspect(tenant_id)}")

    case tenant_id do
      nil ->
        Logger.debug("SetTenantFromRoute (Change): No tenant_id found in context")
        changeset

      tenant_id when is_binary(tenant_id) and tenant_id != "" ->
        Logger.debug("SetTenantFromRoute (Change): Setting tenant to #{tenant_id}")

        # Set tenant on the changeset, in the context, AND as an attribute if applicable
        # Setting in context ensures all queries in this action (including the initial fetch) use the tenant
        changeset
        |> Ash.Changeset.set_tenant(tenant_id)
        |> Ash.Changeset.set_context(%{tenant: tenant_id})
        |> maybe_set_tenant_attribute(tenant_id)

      _ ->
        changeset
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

  # Set tenant_id attribute if the resource has one and it's not already set
  defp maybe_set_tenant_attribute(changeset, tenant_id) do
    resource = changeset.resource

    if has_tenant_id_attribute?(resource) &&
         is_nil(Ash.Changeset.get_attribute(changeset, :tenant_id)) do
      Ash.Changeset.force_change_attribute(changeset, :tenant_id, tenant_id)
    else
      changeset
    end
  end

  defp has_tenant_id_attribute?(resource) do
    case Info.attribute(resource, :tenant_id) do
      nil -> false
      _ -> true
    end
  end
end

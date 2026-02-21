defmodule ReactiveProxy.RoutingRules.Changes.SetTenantFromRoute do
  @moduledoc """
  Change that extracts tenant_id from the route path parameters and sets it as the tenant context.

  This is used for AshJsonApi routes where the tenant is part of the URL path (e.g., /tenants/:tenant_id/routing-rules).
  """

  use Ash.Resource.Change
  alias Ash.Resource.Info

  def change(changeset, _opts, context) do
    # Priority: 1) context/conn (URL path, validated by router), 2) changeset tenant (set by router plug),
    #           3) actor, 4) accepted input (body)
    # The URL path tenant is the authoritative source — the router validates access before we get here.
    # Body-supplied tenant_id is used as a last resort when no authoritative source is available,
    # but is always overwritten by force_change_attribute in maybe_set_tenant_attribute/2 below.
    tenant_id =
      extract_tenant_from_context(context) ||
        changeset.tenant ||
        extract_tenant_from_actor(context) ||
        Ash.Changeset.get_attribute(changeset, :tenant_id)

    case tenant_id do
      nil ->
        changeset

      tenant_id when is_binary(tenant_id) and tenant_id != "" ->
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

  # Always force-set tenant_id attribute to the authoritative tenant from the URL path.
  # This prevents a body-supplied tenant_id from surviving past this change,
  # which would cause the attribute to diverge from the changeset's tenant context.
  defp maybe_set_tenant_attribute(changeset, tenant_id) do
    if has_tenant_id_attribute?(changeset.resource) do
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

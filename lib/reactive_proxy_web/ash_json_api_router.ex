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
  alias ReactiveProxy.Accounts.UserTenantMembership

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
          Logger.error(
            "[AshJsonApiRouter] Could not check disabled state of tenant #{tenant_id}: " <>
              inspect(error)
          )

          {:error, :tenant_disabled}
      end
    end
  end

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

  # Validates that the current user has membership in the requested tenant
  defp validate_tenant_access(conn, nil), do: {:ok, conn}

  defp validate_tenant_access(conn, tenant_id) do
    case Ash.PlugHelpers.get_actor(conn) do
      nil ->
        # No actor set - let the auth middleware handle this
        {:ok, conn}

      actor ->
        # Check if actor was authenticated via API key
        # When using API key auth, restrict access to the API key's tenant
        # regardless of the user's other permissions (including super admin)
        case Map.get(actor.__metadata__ || %{}, :api_key) do
          %{tenant_id: api_key_tenant_id}
          when is_binary(api_key_tenant_id) and api_key_tenant_id == tenant_id ->
            {:ok, conn}

          %{tenant_id: api_key_tenant_id} when is_binary(api_key_tenant_id) ->
            Logger.warning(
              "[AshJsonApiRouter] API key for tenant #{api_key_tenant_id} attempted to access tenant #{tenant_id}"
            )

            {:error, :forbidden}

          _ ->
            # Personal user keys (nil tenant_id) or no API key - use normal user authorization
            validate_user_tenant_access(actor, tenant_id)
        end
    end
  end

  defp validate_user_tenant_access(%{is_super_admin: true} = actor, tenant_id) do
    if ReactiveProxy.Licensing.feature_enabled?(:super_admin_bypass) do
      {:ok, :authorized}
    else
      # On Free tier, super admin cross-tenant bypass is disabled.
      # Fall through to normal membership check.
      validate_user_tenant_membership(actor, tenant_id)
    end
  end

  defp validate_user_tenant_access(actor, tenant_id) do
    validate_user_tenant_membership(actor, tenant_id)
  end

  defp validate_user_tenant_membership(actor, tenant_id) do
    # Check for active membership in the tenant
    # User can read their own memberships per UserTenantMembership policies
    case UserTenantMembership.by_user_and_tenant(actor.id, tenant_id, actor: actor) do
      {:ok, [membership | _]} when not membership.disabled ->
        {:ok, :authorized}

      {:ok, _} ->
        Logger.warning(
          "[AshJsonApiRouter] User #{actor.id} attempted to access tenant #{tenant_id} without membership"
        )

        {:error, :forbidden}

      {:error, error} ->
        Logger.error("[AshJsonApiRouter] Error checking tenant membership: #{inspect(error)}")

        {:error, :forbidden}
    end
  end
end

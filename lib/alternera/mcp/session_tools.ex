defmodule Alternera.Mcp.SessionTools do
  @moduledoc """
  MCP tools for managing the active tenant session context.
  Allows MCP clients to list accessible tenants and switch the active tenant.
  """

  use Ash.Resource, domain: Alternera.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Accounts.ApiKey
  alias Alternera.Mcp.SessionStore

  require Ash.Query
  require Logger

  actions do
    action :list_my_tenants, :map do
      description """
      List the tenants accessible to the current API key.

      For API keys associated with a tenant, returns that tenant.
      For API keys associated with a user (future), returns all tenant memberships.
      """

      run fn _input, context ->
        actor = Map.get(context, :actor)

        cond do
          is_nil(actor) ->
            {:error, "Authentication required"}

          actor.__struct__ == Alternera.Accounts.User ->
            import Ash.Query

            api_key = ApiKey.from_actor(actor)

            cond do
              # Tenant-scoped key — return only its one tenant
              api_key && !is_nil(api_key.tenant_id) ->
                case Ash.get(Alternera.Accounts.Tenant, api_key.tenant_id,
                       actor: Alternera.SystemActor.new()
                     ) do
                  {:ok, %{disabled: true} = tenant} ->
                    # The key still identifies, but its tenant is not a usable
                    # context (McpSessionTenant refuses it) — say so instead of
                    # listing it as available.
                    {:ok,
                     %{
                       tenants: [],
                       count: 0,
                       message:
                         "This API key's tenant #{tenant.name} is disabled — " <>
                           "tenant-scoped tools are unavailable until it is re-enabled"
                     }}

                  {:ok, tenant} ->
                    {:ok,
                     %{
                       tenants: [
                         %{tenant_id: tenant.id, tenant_name: tenant.name, role: api_key.role}
                       ],
                       count: 1
                     }}

                  {:error, error} ->
                    Logger.error("Failed to load tenant for scoped key: #{inspect(error)}")
                    {:error, "Failed to list tenants"}
                end

              # Super admin key — return all tenants the user is a member of
              api_key && api_key.role == :super_admin ->
                # Disabled tenants are filtered like the web tenant
                # switcher: they are not selectable contexts.
                query =
                  Alternera.Accounts.UserTenantMembership
                  |> for_read(:enabled_in_enabled_tenants, %{user_id: actor.id})
                  |> load([:tenant])

                case Ash.read(query, actor: Alternera.SystemActor.new()) do
                  {:ok, memberships} ->
                    tenants =
                      Enum.map(memberships, fn m ->
                        %{
                          tenant_id: m.tenant_id,
                          tenant_name: m.tenant && m.tenant.name,
                          role: :super_admin
                        }
                      end)

                    {:ok, %{tenants: tenants, count: length(tenants)}}

                  {:error, error} ->
                    Logger.error(
                      "Failed to list memberships for super admin key: #{inspect(error)}"
                    )

                    {:error, "Failed to list tenants"}
                end

              true ->
                {:error, "Could not determine key scope"}
            end

          true ->
            {:error, "Unsupported actor type"}
        end
      end
    end

    action :get_current_tenant, :map do
      description """
      Get the active tenant for the current MCP session.

      Returns the tenant ID, name, and your role. For tenant-scoped keys the
      active tenant is always the key's own tenant. For super admin keys it
      reflects the tenant last set via switch_tenant, or the first membership
      if no switch has been made.
      """

      run fn _input, context ->
        actor = Map.get(context, :actor)

        if is_nil(actor) do
          {:error, "Authentication required"}
        else
          api_key = ApiKey.from_actor(actor)
          tenant_id = context.tenant

          if is_nil(tenant_id) do
            {:error, "No active tenant context — use switch_tenant to set one"}
          else
            case Ash.get(Alternera.Accounts.Tenant, tenant_id, actor: Alternera.SystemActor.new()) do
              {:ok, tenant} ->
                {:ok,
                 %{
                   tenant_id: tenant.id,
                   tenant_name: tenant.name,
                   role: api_key && api_key.role
                 }}

              {:error, error} ->
                Logger.error(
                  "Failed to load tenant #{tenant_id} for get_current_tenant: #{inspect(error)}"
                )

                {:error, "Could not determine current tenant"}
            end
          end
        end
      end
    end

    action :switch_tenant, :map do
      description """
      Switch the active tenant for the current MCP session.

      Call list_my_tenants first to discover available tenant IDs and your role in each.
      """

      argument :tenant_id, :string do
        description "UUID of the tenant to switch to"
        allow_nil? false
      end

      run fn input, context ->
        actor = Map.get(context, :actor)
        session_id = context.source_context[:session_id]
        tenant_id = input.arguments[:tenant_id]

        cond do
          # Authentication first so unauthenticated callers get the generic
          # denial, not a hint about the install's license state.
          is_nil(actor) ->
            {:error, "Authentication required"}

          # Tenant switching is a licensed feature; match the HTTP
          # tenant_switch_controller, which also gates on :multi_tenant.
          not Alternera.Licensing.feature_enabled?(:multi_tenant) ->
            Logger.warning("switch_tenant MCP blocked: :multi_tenant not enabled")
            {:error, "Tenant switching requires a license"}

          true ->
            handle_switch_body(session_id, tenant_id, actor)
        end
      end
    end
  end

  defp handle_switch_body(session_id, tenant_id, actor) do
    api_key = ApiKey.from_actor(actor)

    cond do
      api_key && !is_nil(api_key.tenant_id) ->
        {:error, "Tenant-scoped API keys cannot switch tenants"}

      api_key && api_key.role == :super_admin ->
        switch_tenant_super_admin(session_id, tenant_id, actor)

      true ->
        {:error, "Could not determine key scope"}
    end
  end

  defp switch_tenant_super_admin(session_id, tenant_id, actor) do
    with :ok <- verify_membership(actor, tenant_id),
         {:ok, tenant} <- load_enabled_tenant(tenant_id) do
      record_session_tenant(session_id, actor, tenant_id, tenant)
    end
  end

  defp verify_membership(actor, tenant_id) do
    import Ash.Query

    membership_query =
      Alternera.Accounts.UserTenantMembership
      |> filter(user_id == ^actor.id and tenant_id == ^tenant_id and not disabled)

    case Ash.read_one(membership_query, actor: Alternera.SystemActor.new()) do
      {:ok, nil} ->
        {:error, "You are not a member of tenant #{tenant_id}"}

      {:ok, _membership} ->
        :ok

      {:error, error} ->
        Logger.error("Failed to verify membership for switch_tenant: #{inspect(error)}")

        {:error, "Could not verify tenant membership"}
    end
  end

  defp load_enabled_tenant(tenant_id) do
    case Ash.get(Alternera.Accounts.Tenant, tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, %{disabled: true}} ->
        {:error, "Tenant #{tenant_id} is disabled"}

      {:ok, tenant} ->
        {:ok, tenant}

      {:error, error} ->
        Logger.error("Failed to load tenant #{tenant_id} for switch_tenant: #{inspect(error)}")

        {:error, "Tenant #{tenant_id} not found"}
    end
  end

  # A refusal is logged by the store; report it rather than claiming a switch
  # the next request would not see.
  defp record_session_tenant(session_id, actor, tenant_id, tenant) do
    case SessionStore.set_tenant(session_id, actor.id, tenant_id) do
      :ok ->
        {:ok,
         %{
           tenant_id: tenant_id,
           tenant_name: tenant.name,
           role: :super_admin,
           message: "Switched to tenant #{tenant.name}"
         }}

      {:error, :at_capacity} ->
        {:error,
         "Could not switch tenant: the MCP session store is full. " <>
           "Retry later, or end unused MCP sessions."}

      # Logged by the store.
      {:error, :not_owner} ->
        {:error,
         "Could not switch tenant: this MCP session id belongs to another user. " <>
           "Start a new MCP session."}
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([:list_my_tenants, :get_current_tenant]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    policy action(:switch_tenant) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:super_admin]}
    end
  end
end

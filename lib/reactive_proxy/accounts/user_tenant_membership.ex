defmodule ReactiveProxy.Accounts.UserTenantMembership do
  @moduledoc """
  Links users to tenants with specific roles.
  This is the core of the RBAC system, defining what a user can do within a tenant.
  """

  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  require Logger

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Accounts.User

  postgres do
    table "user_tenant_memberships"
    repo ReactiveProxy.Repo
  end

  code_interface do
    domain ReactiveProxy.Accounts
    define :create
    define :read
    define :update
    define :destroy
    define :by_user_and_tenant, args: [:user_id, :tenant_id]
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:user_id, :tenant_id, :role]
    end

    update :update do
      primary? true
      accept [:role, :disabled]
    end

    read :by_user_and_tenant do
      argument :user_id, :uuid, allow_nil?: false
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(user_id == ^arg(:user_id) and tenant_id == ^arg(:tenant_id))
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # Super admins can manage all memberships
    bypass actor_attribute_equals(:is_super_admin, true) do
      authorize_if always()
    end

    # For create actions, we need to check if the actor is a tenant admin
    # We'll validate tenant admin status in the LiveView before calling create
    policy action_type(:create) do
      authorize_if always()
      # The tenant admin check is done in the LiveView
    end

    # Tenant admins can update/destroy memberships for their tenant
    policy action_type([:update, :destroy]) do
      authorize_if expr(
                     exists(tenant.memberships, user_id == ^actor(:id) and role == :tenant_admin)
                   )
    end

    # Users can read their own memberships
    policy action_type(:read) do
      authorize_if expr(user_id == ^actor(:id))
      # Or if they're a tenant admin for the same tenant
      authorize_if expr(
                     exists(tenant.memberships, user_id == ^actor(:id) and role == :tenant_admin)
                   )
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :role, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:tenant_admin, :test_admin, :log_viewer, :proxy_user]
      description "The user's role within this tenant"
    end

    attribute :disabled, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether this membership is disabled"
    end

    create_timestamp :joined_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :user, ReactiveProxy.Accounts.User do
      allow_nil? false
      public? true
    end

    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end

  calculations do
    calculate :user_email, :string do
      calculation fn records, _opts ->
        user_ids = MapSet.new(records, & &1.user_id) |> MapSet.to_list()

        case User.read(filter: [id: user_ids], authorize?: false) do
          {:ok, users} ->
            user_map = Map.new(users, fn user -> {user.id, user.email} end)

            Enum.map(records, fn record ->
              Map.get(user_map, record.user_id)
            end)

          {:error, error} ->
            Logger.warning("Failed to load users for email calculation: #{inspect(error)}")
            Enum.map(records, fn _ -> nil end)
        end
      end
    end

    calculate :tenant_name, :string do
      calculation fn records, _opts ->
        tenant_ids = MapSet.new(records, & &1.tenant_id) |> MapSet.to_list()

        case Tenant.read(filter: [id: tenant_ids], authorize?: false) do
          {:ok, tenants} ->
            tenant_map = Map.new(tenants, fn tenant -> {tenant.id, tenant.name} end)

            Enum.map(records, fn record ->
              Map.get(tenant_map, record.tenant_id)
            end)

          {:error, error} ->
            Logger.warning("Failed to load tenants for name calculation: #{inspect(error)}")
            Enum.map(records, fn _ -> nil end)
        end
      end
    end
  end

  identities do
    identity :unique_user_tenant, [:user_id, :tenant_id]
  end
end

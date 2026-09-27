defmodule ReactiveProxy.Testing.Environment do
  @moduledoc """
  Environment resource for organizing variables into named containers.

  Each tenant can have multiple environments (e.g., Development, Staging, Production)
  with different variable values.

  A default environment is automatically created when the tenant first accesses variables.
  If only one environment exists, the environment selector is hidden in the UI.
  """

  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "environments"
    repo ReactiveProxy.Repo
  end

  json_api do
    type "environment"

    routes do
      base "/tenants/:tenant_id/environments"
      get :read
      post :create
      patch :update
      delete :destroy
      index :api_read
      route :post, "/:id/activate", :set_active
    end

    default_fields [
      :id,
      :name,
      :description,
      :is_active,
      :color,
      :tenant_id,
      :inserted_at,
      :updated_at
    ]
  end

  code_interface do
    domain ReactiveProxy.Testing
    define :create
    define :read
    define :update
    define :destroy
    define :by_tenant, args: [:tenant_id]
    define :get_active
    define :set_active, args: [:id]
  end

  actions do
    defaults [:read]

    destroy :destroy do
      primary? true
      require_atomic? false

      # The database cascades the environment's variables away; the cached
      # copies in the substitutor would otherwise keep resolving.
      change ReactiveProxy.Testing.Changes.InvalidateVariableCache
    end

    create :create do
      primary? true

      accept [
        :tenant_id,
        :name,
        :description,
        :color
      ]

      # Extract tenant_id from route params for API requests
      change ReactiveProxy.RoutingRules.Changes.SetTenantFromRoute

      # Set tenant_id from context if not provided
      change fn changeset, context ->
        if Ash.Changeset.get_attribute(changeset, :tenant_id) do
          changeset
        else
          tenant_id =
            context.tenant || (context.actor && Map.get(context.actor, :current_tenant_id))

          if tenant_id do
            Ash.Changeset.change_attribute(changeset, :tenant_id, tenant_id)
          else
            changeset
          end
        end
      end

      # Set is_active to true if this is the first environment for the tenant
      change fn changeset, context ->
        tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id) || context.tenant
        actor = context.actor || ReactiveProxy.SystemActor.new()

        case Ash.read(ReactiveProxy.Testing.Environment, tenant: tenant_id, actor: actor) do
          {:ok, []} ->
            # First environment - make it active
            Ash.Changeset.force_change_attribute(changeset, :is_active, true)

          {:ok, _environments} ->
            # Other environments exist - start inactive
            Ash.Changeset.force_change_attribute(changeset, :is_active, false)

          {:error, _} ->
            changeset
        end
      end
    end

    update :update do
      primary? true
      require_atomic? false

      accept [
        :name,
        :description,
        :color
      ]
    end

    action :set_active, :struct do
      description "Set this environment as the active one (deactivates others)"
      constraints instance_of: __MODULE__
      argument :id, :uuid, allow_nil?: false

      run fn input, context ->
        tenant_id = context.tenant
        env_id = input.arguments.id

        # First, fetch the environment to activate
        case Ash.get(__MODULE__, env_id,
               tenant: tenant_id,
               actor: ReactiveProxy.SystemActor.new()
             ) do
          {:ok, env} ->
            # Deactivate all OTHER active environments (exclude target to avoid stale data)
            require Ash.Query
            query = Ash.Query.for_read(__MODULE__, :read)
            query = Ash.Query.filter(query, expr(is_active == true and id != ^env_id))

            {:ok, active_envs} =
              Ash.read(query, tenant: tenant_id, actor: ReactiveProxy.SystemActor.new())

            Enum.each(active_envs, fn active_env ->
              active_env
              |> Ash.Changeset.for_update(:update, %{}, actor: ReactiveProxy.SystemActor.new())
              |> Ash.Changeset.force_change_attribute(:is_active, false)
              |> Ash.update!(tenant: tenant_id, actor: ReactiveProxy.SystemActor.new())
            end)

            # Activate this environment (idempotent - works even if already active)
            env
            |> Ash.Changeset.for_update(:update, %{}, actor: ReactiveProxy.SystemActor.new())
            |> Ash.Changeset.force_change_attribute(:is_active, true)
            |> Ash.update(tenant: tenant_id, actor: ReactiveProxy.SystemActor.new())

          {:error, error} ->
            {:error, error}
        end
      end
    end

    read :api_read do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [inserted_at: :asc])
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [inserted_at: :asc])
    end

    read :get_active do
      description "Get the currently active environment for a tenant"
      get? true
      filter expr(is_active == true)
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # System actors can access all resources (for background jobs, workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Environments exist for variables, so the writes follow the same
    # feature gate and membership roles as `Variable`; reads stay open to
    # every member so the scenario editor can list them.
    #
    # `:destroy` is deliberately EXCLUDED from the gate: deleting an
    # environment moves the tenant toward the free-tier default (no stored
    # environments) and must stay possible after a licence lapse, so a
    # tenant holding one is never permanently stuck on TenantDeletion's
    # `environments` blocker. The tenant_admin/test_admin role requirement
    # for destroy is unchanged — see the `[:update, :destroy]` policy below.
    policy action_type([:create, :update]) do
      forbid_unless {ReactiveProxy.Policies.FeatureEnabled, feature: :variables}
      authorize_if always()
    end

    policy action_type(:create) do
      # `ActorTenantMembership` below only ever looks at the real membership
      # row — see ReactiveProxy.Testing.Variable for the same fix/rationale.
      forbid_if {ReactiveProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if {ReactiveProxy.Checks.ActorTenantMembership,
                    roles: [:tenant_admin, :test_admin]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {ReactiveProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role in [:tenant_admin, :test_admin]
                     )
                   )
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id)))
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 100
      description "Name of the environment (e.g., Development, Staging, Production)"
    end

    attribute :description, :string do
      public? true
      constraints max_length: 500
      description "Optional description of the environment"
    end

    attribute :is_active, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether this is the active environment for the tenant"
    end

    attribute :color, :string do
      public? true
      constraints max_length: 7
      description "Optional color code for UI display (e.g., #22C55E)"
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    has_many :variables, ReactiveProxy.Testing.Variable do
      public? true
      description "Variables belonging to this environment"
      destination_attribute :environment_id
    end
  end

  identities do
    identity :unique_name_per_tenant, [:tenant_id, :name]
  end
end

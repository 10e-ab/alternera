defmodule ReactiveProxy.RoutingRules.RoutingRule do
  @moduledoc """
  A routing rule defines how incoming requests should be processed and transformed.

  Routing rules are tenant-scoped and can have conditions that determine when they apply,
  as well as transformations that modify requests and responses.
  """

  use Ash.Resource,
    domain: ReactiveProxy.RoutingRules,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource, AshPaperTrail.Resource],
    primary_read_warning?: false

  postgres do
    table "routing_rules"
    repo ReactiveProxy.Repo

    references do
      # `:restrict`, not `:delete`: routing rules are a DELETION BLOCKER
      # (ReactiveProxy.Accounts.TenantDeletion) — the operator removes them by
      # hand first. Until this constraint existed the blocker was a bare
      # `COUNT` in the destroy transaction, so a rule created between the count
      # and the tenant-row delete survived as an orphan with a dangling
      # tenant_id. Postgres now refuses that delete instead.
      reference :tenant, on_delete: :restrict, on_update: :update
    end
  end

  json_api do
    type "routing_rule"

    routes do
      base "/tenants/:tenant_id/routing-rules"
      get :read
      post :create
      patch :update
      delete :destroy
      index :api_read
    end
  end

  paper_trail do
    change_tracking_mode(:changes_only)
    store_action_name?(true)
    reference_source?(false)
    attributes_as_attributes([:tenant_id])
    public_timestamps?(true)

    version_extensions(
      extensions: [AshJsonApi.Resource],
      authorizers: [Ash.Policy.Authorizer]
    )

    mixin(
      {ReactiveProxy.PaperTrail.VersionJsonApi, :build,
       [[type: "rule-version", base: "/tenants/:tenant_id/rule-versions"]]}
    )

    belongs_to_actor(:user, ReactiveProxy.Accounts.User,
      domain: ReactiveProxy.Accounts,
      allow_nil?: true
    )

    ignore_attributes([:inserted_at, :updated_at])
  end

  actions do
    defaults []

    create :create do
      primary? true

      accept [
        :tenant_id,
        :name,
        :description,
        :host_pattern,
        :priority,
        :enabled,
        :continue,
        :conditions,
        :request_transformations,
        :response_transformations,
        :metadata,
        :labels
      ]

      # Extract and set tenant from route params for API requests
      change ReactiveProxy.RoutingRules.Changes.SetTenantFromRoute

      change fn changeset, context ->
        # Only set tenant_id from actor if not already set from accepted input or SetTenantFromRoute
        existing_tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

        if is_nil(existing_tenant_id) do
          # Use Map.get to safely access current_tenant_id (handles both User actors and Tenant actors)
          current_tenant_id = context.actor && Map.get(context.actor, :current_tenant_id)

          if current_tenant_id do
            Ash.Changeset.change_attribute(changeset, :tenant_id, current_tenant_id)
          else
            changeset
          end
        else
          changeset
        end
      end

      # Clear routing rule cache after creation
      change {ReactiveProxy.RoutingRules.Changes.ClearCacheAfterChange, []}

      # Validate conditions and transformations format (skip if prior validations failed)
      change {ReactiveProxy.RoutingRules.Changes.ValidateConditions, []} do
        only_when_valid? true
      end

      change {ReactiveProxy.RoutingRules.Changes.ValidateTransformations, []} do
        only_when_valid? true
      end

      # Configuration overrides in `metadata`: canonical vocabulary, refused
      # when unreadable, licence-gated on their way in.
      change {ReactiveProxy.RoutingRules.Changes.ValidateOverrides, []} do
        only_when_valid? true
      end
    end

    update :update_internal do
      accept [
        :name,
        :description,
        :host_pattern,
        :priority,
        :enabled,
        :continue,
        :conditions,
        :request_transformations,
        :response_transformations,
        :metadata,
        :labels
      ]

      # Disable atomic updates to avoid issues with JSONB fields
      require_atomic? false

      # Clear routing rule cache after update
      change {ReactiveProxy.RoutingRules.Changes.ClearCacheAfterChange, []}

      # Validate conditions and transformations format (skip if prior validations failed)
      change {ReactiveProxy.RoutingRules.Changes.ValidateConditions, []} do
        only_when_valid? true
      end

      change {ReactiveProxy.RoutingRules.Changes.ValidateTransformations, []} do
        only_when_valid? true
      end

      # Configuration overrides in `metadata`: canonical vocabulary, refused
      # when unreadable, licence-gated on their way in.
      change {ReactiveProxy.RoutingRules.Changes.ValidateOverrides, []} do
        only_when_valid? true
      end
    end

    destroy :destroy_internal do
      require_atomic? false
      # Clear routing rule cache after deletion
      change {ReactiveProxy.RoutingRules.Changes.ClearCacheAfterChange, []}
    end

    read :api_read do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [priority: :asc, name: :asc])
      prepare ReactiveProxy.RoutingRules.Preparations.SetTenantFromRoute
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [priority: :asc, name: :asc])
      # Extract and set tenant from route params for API requests
      prepare ReactiveProxy.RoutingRules.Preparations.SetTenantFromRoute
    end

    read :enabled_by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id) and enabled == true)
      prepare build(sort: [priority: :asc, name: :asc])
    end

    read :by_host_pattern do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :host, :string, allow_nil?: false

      filter expr(
               tenant_id == ^arg(:tenant_id) and
                 enabled == true and
                 fragment("? ~ ?", ^arg(:host), host_pattern)
             )

      prepare build(sort: [priority: :asc])
    end

    read :read do
      primary? true
      # Extract and set tenant from route params for API requests
      prepare ReactiveProxy.RoutingRules.Preparations.SetTenantFromRoute
    end

    update :update do
      primary? true

      accept [
        :name,
        :description,
        :host_pattern,
        :priority,
        :enabled,
        :continue,
        :conditions,
        :request_transformations,
        :response_transformations,
        :metadata,
        :labels
      ]

      require_atomic? false

      # Extract and set tenant from route params for API requests
      # Note: For AshJsonApi routes, tenant is set in AshJsonApiRouter before reaching here
      change ReactiveProxy.RoutingRules.Changes.SetTenantFromRoute

      # Clear routing rule cache after update
      change {ReactiveProxy.RoutingRules.Changes.ClearCacheAfterChange, []}

      # Configuration overrides in `metadata`: canonical vocabulary, refused
      # when unreadable, licence-gated on their way in.
      change {ReactiveProxy.RoutingRules.Changes.ValidateOverrides, []} do
        only_when_valid? true
      end
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      # Extract and set tenant from route params for API requests
      # Note: For AshJsonApi routes, tenant is set in AshJsonApiRouter before reaching here
      change ReactiveProxy.RoutingRules.Changes.SetTenantFromRoute

      # Clear routing rule cache after deletion
      change {ReactiveProxy.RoutingRules.Changes.ClearCacheAfterChange, []}
    end
  end

  policies do
    # System actor bypass for internal operations (proxy engine, compilation)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can do anything — but not when using a role-limited API key
    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      forbid_if {ReactiveProxy.Checks.ApiKeyInsufficientRole, roles: [:super_admin]}
      authorize_if always()
    end

    # Tenant actors: read access for any role
    bypass [
      actor_attribute_equals(:__struct__, ReactiveProxy.Accounts.Tenant),
      action_type(:read)
    ] do
      authorize_if expr(tenant_id == ^actor(:id))
    end

    # Tenant actors: write access only for tenant_admin role
    bypass [
      actor_attribute_equals(:__struct__, ReactiveProxy.Accounts.Tenant),
      action_type([:create, :update, :destroy])
    ] do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end

    # Users can only access rules in their tenants
    policy action_type(:read) do
      authorize_if relates_to_actor_via([:tenant, :memberships, :user])
    end

    # For create: API key actors are handled by the bypass above.
    # Session actors need membership in the target tenant.
    # (relates_to_actor_via doesn't work for create — record doesn't exist yet)
    policy action_type(:create) do
      forbid_if actor_attribute_equals(:__struct__, ReactiveProxy.Accounts.Tenant)
      forbid_if {ReactiveProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {ReactiveProxy.Checks.ActorTenantMembership, []}
    end

    # For update and destroy: API key actors need tenant_admin role; session actors need membership
    policy action_type([:update, :destroy]) do
      forbid_if {ReactiveProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if relates_to_actor_via([:tenant, :memberships, :user])
    end
  end

  validations do
    # Note: present validation for :name and :host_pattern is not needed
    # since both attributes have allow_nil? false which already enforces presence
    validate string_length(:name, min: 1, max: 255)
    validate string_length(:description, max: 1000)
    validate string_length(:host_pattern, min: 1, max: 255)
    validate numericality(:priority, greater_than: 0, less_than_or_equal_to: 1000)
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :tenant_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :name, :string do
      allow_nil? false
      public? true
    end

    attribute :description, :string do
      public? true
    end

    attribute :host_pattern, :string do
      allow_nil? false
      public? true
    end

    attribute :priority, :integer do
      allow_nil? false
      default 100
      public? true
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
    end

    attribute :continue, :boolean do
      allow_nil? false
      default false
      public? true
    end

    # JSONB fields for conditions and transformations
    attribute :conditions, {:array, :map} do
      default []
      public? true
    end

    attribute :request_transformations, {:array, :map} do
      default []
      public? true
    end

    attribute :response_transformations, {:array, :map} do
      default []
      public? true
    end

    # Metadata
    attribute :metadata, :map do
      default %{}
      public? true
    end

    # Key-value labels for organizing and filtering rules
    attribute :labels, :map do
      default %{}
      public? true
      description "Key-value labels for organizing and filtering rules"
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      attribute_writable? false
    end

    has_many :rule_executions, ReactiveProxy.RoutingRules.RuleExecution
  end

  calculations do
    calculate :conditions_count, :integer, expr(length(conditions))
    calculate :request_transformations_count, :integer, expr(length(request_transformations))
    calculate :response_transformations_count, :integer, expr(length(response_transformations))
  end

  identities do
    identity :unique_name_per_tenant, [:tenant_id, :name]
  end
end

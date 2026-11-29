defmodule Alternera.Testing.Environment do
  @moduledoc """
  A named environment of a tenant, such as Development or Staging, holding
  variables that override the tenant's global ones.

  Environments are kept in an order (`position`, 1 first): a new one goes
  last and `reorder` sets the whole order at once. The order is the one
  every list shows and the one promotion will follow
  (`docs/ENVIRONMENTS_DESIGN.md`).

  Creating, changing and reordering need the `environments` licence;
  deleting does not, so a tenant whose licence lapsed can always remove
  one (`Alternera.Accounts.TenantDeletion` counts them as a blocker).
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  alias Alternera.Proxy.RequestEnvironment

  postgres do
    table "environments"
    repo Alternera.Repo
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
      route :post, "/reorder", :reorder
    end

    default_fields [
      :id,
      :name,
      :description,
      :color,
      :position,
      :tenant_id,
      :inserted_at,
      :updated_at
    ]
  end

  code_interface do
    domain Alternera.Testing
    define :by_tenant, args: [:tenant_id]
    define :reorder, args: [:ids]
  end

  actions do
    defaults [:read]

    destroy :destroy do
      primary? true
      require_atomic? false

      # The database cascades the environment's variables away; the cached
      # copies in the substitutor would otherwise keep resolving.
      change Alternera.Testing.Changes.InvalidateVariableCache

      # The foreign keys clear `environment_id` on the proxy users and sites
      # that named it; their cached copies would otherwise keep stamping it.
      change fn changeset, _context ->
        Ash.Changeset.after_transaction(changeset, fn
          _changeset, {:ok, _} = result ->
            RequestEnvironment.clear()
            result

          _changeset, result ->
            result
        end)
      end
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
      change Alternera.Pipelines.Changes.SetTenantFromRoute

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

      # A new environment goes last.
      change Alternera.Testing.Changes.AppendEnvironmentPosition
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

    action :reorder, {:array, :uuid} do
      description """
      Sets the order of the tenant's environments: `ids` lists every one of
      them, first first. Answers the ids in their new order.
      """

      argument :ids, {:array, :uuid}, allow_nil?: false
      transaction? true

      run Alternera.Testing.Actions.ReorderEnvironments
    end

    read :api_read do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [position: :asc, name: :asc])
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [position: :asc, name: :asc])
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # System actors can access all resources (for background jobs, workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # The writes need the `environments` feature and the membership roles
    # `Variable` asks for; reads stay open to every member so the scenario
    # editor can list them.
    #
    # `:destroy` is deliberately EXCLUDED from the gate: deleting an
    # environment moves the tenant toward the free-tier default (no stored
    # environments) and must stay possible after a licence lapse, so a
    # tenant holding one is never permanently stuck on TenantDeletion's
    # `environments` blocker. The tenant_admin/test_admin role requirement
    # for destroy is unchanged — see the `[:update, :destroy]` policy below.
    policy action_type([:create, :update, :action]) do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :environments}
      authorize_if always()
    end

    # `reorder` writes every environment of the tenant: the roles that
    # create one may set their order.
    policy action(:reorder) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :test_admin]}
    end

    policy action_type(:create) do
      # `ActorTenantMembership` below only ever looks at the real membership
      # row — see Alternera.Testing.Variable for the same fix/rationale.
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :test_admin]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :test_admin]
                     )
                   )
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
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

    attribute :position, :integer do
      allow_nil? false
      default 1
      public? true
      constraints min: 1
      description "The environment's place in the tenant's order, 1 first"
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
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    has_many :variables, Alternera.Testing.Variable do
      public? true
      description "Variables belonging to this environment"
      destination_attribute :environment_id
    end
  end

  identities do
    identity :unique_name_per_tenant, [:tenant_id, :name]
  end
end

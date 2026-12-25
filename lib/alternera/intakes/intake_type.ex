defmodule Alternera.Intakes.IntakeType do
  @moduledoc """
  A form a tenant files intakes against (spec 071): name, key, description,
  active or archived, and its versions (`IntakeTypeVersion`).
  `current_version` is the number of the version new intakes use.

  Tenant admins write; every member of the tenant reads. A type is never
  deleted: removing one archives it (`archived_at`), so no new intake starts
  from it and the existing ones keep reading their version.

  `default_key` marks the tenant's copy of a shipped type
  (`Intakes.Defaults`): once a copy exists, nothing changes it but the
  tenant, and archiving it does not bring the shipped one back.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Intakes,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  alias Alternera.Intakes.Types

  @fields [:key, :name, :description]

  @doc "The attributes a create or an update takes."
  def fields, do: @fields

  postgres do
    table "intake_types"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  json_api do
    type "request_type"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/request-types"
      index :api_read
      get :read
    end
  end

  actions do
    defaults [:read]

    read :api_read do
      description "The tenant's request types, archived ones included."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [name: :asc, id: :asc])
      prepare {Alternera.Preparations.UpdatedSince, field: :updated_at}
      # The shipped types are copied to a tenant the first time they are
      # listed, here as on the pages and by the tools.
      prepare before_action(fn query, _context ->
                _ = Types.ensure_defaults(query.tenant)
                query
              end)

      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true
      accept [:key, :name, :description, :default_key]
    end

    update :update do
      primary? true
      accept @fields
      require_atomic? false
    end

    update :set_current_version do
      description "Point new intakes at a version just saved."
      accept [:current_version]
      require_atomic? false
    end

    update :archive do
      accept []
      require_atomic? false
      change set_attribute(:archived_at, &DateTime.utc_now/0)
    end

    update :restore do
      accept []
      require_atomic? false
      change set_attribute(:archived_at, nil)
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:super_admin]}
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )
    end
  end

  validations do
    validate string_length(:name, min: 1, max: 120)

    validate match(:key, ~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/) do
      message "is 1 to 64 lower-case letters, digits, - or _, starting with a letter or digit"
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :key, :string do
      allow_nil? false
      public? true
      constraints max_length: 64
      description "The type's short name, unique in the tenant (new-integration)."
    end

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 120
    end

    attribute :description, :string do
      allow_nil? true
      public? true
      constraints max_length: 2000
    end

    attribute :current_version, :integer do
      allow_nil? false
      default 0
      public? true
      description "The number of the version new intakes use; 0 before the first save."
    end

    attribute :default_key, :string do
      allow_nil? true
      public? true
      constraints max_length: 64

      description "Set on the tenant's copy of a shipped type: which one (new_integration, " <>
                    "new_api_consumer, flow_change)."
    end

    attribute :archived_at, :utc_datetime_usec do
      allow_nil? true
      public? true
      description "When the type was archived; nil while new intakes may use it."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    has_many :versions, Alternera.Intakes.IntakeTypeVersion do
      public? true
      sort number: :asc
    end
  end

  identities do
    identity :unique_key, [:tenant_id, :key] do
      message "another intake type of the tenant has this key"
    end

    identity :unique_default, [:tenant_id, :default_key] do
      message "the tenant already has its copy of this shipped type"
    end
  end
end

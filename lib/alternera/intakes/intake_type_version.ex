defmodule Alternera.Intakes.IntakeTypeVersion do
  @moduledoc """
  The fields of an intake type as they were at one save (spec 071, FR-005):
  `number` counts from 1 per type, `fields` is the list `Intakes.Form`
  describes, checked by `Intakes.Form.normalize/1` on create.

  A version is written once and never changed or deleted, so an intake
  pinned to it reads its questions exactly as they were asked. Tenant admins
  create; every member reads.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Intakes,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "intake_type_versions"
    repo Alternera.Repo

    migration_defaults decision_keys: ~s|["_systems", "_data_rows"]|

    references do
      reference :tenant, on_delete: :delete
      reference :intake_type, on_delete: :delete
    end
  end

  json_api do
    type "request_type_version"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/request-type-versions"
      index :api_read
      get :read
    end
  end

  actions do
    defaults [:read]

    read :api_read do
      description "The fields of the request types, as each save left them."
      prepare build(sort: [intake_type_id: :asc, version: :asc, id: :asc])
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true
      accept [:intake_type_id, :number, :fields, :note, :decision_keys]
      change Alternera.Intakes.Changes.NormalizeFields
      change {Alternera.Intakes.Changes.SetActorUser, attribute: :author_id}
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
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :number, :integer do
      allow_nil? false
      public? true
      constraints min: 1
    end

    attribute :fields, {:array, :map} do
      allow_nil? false
      default []
      public? true
      description "The form's fields in order, as `Alternera.Intakes.Form` describes them."
    end

    attribute :decision_keys, {:array, :string} do
      allow_nil? false
      default ["_systems", "_data_rows"]
      public? true

      description "What changes the deciders' decision: field keys, and `_systems` and `_data_rows` for the systems and the data that moves. A saved change that touches one asks the deciders for a fresh yes."
    end

    attribute :note, :string do
      allow_nil? true
      public? true
      constraints max_length: 500
      description "What changed in this version, when the admin said."
    end

    create_timestamp :inserted_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :intake_type, Alternera.Intakes.IntakeType do
      attribute_writable? true
      allow_nil? false
      public? true
    end

    belongs_to :author, Alternera.Accounts.User do
      allow_nil? true
      public? true
      attribute_writable? false
    end
  end

  identities do
    identity :unique_number, [:intake_type_id, :number]
  end
end
